package remoteaccess

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"time"
)

// egress.tcp on the target (protocol §14.1): validate the destination,
// resolve it, refuse the floor, dial each allowed address within one
// connect budget and pump bytes with credit and EOF half-close (the same
// behaviour as apps/client/lib/remote_access/egress/).

const (
	egressKind           = "egress.tcp"
	egressWindow         = 1024 * 1024
	egressDNSTimeout     = 5 * time.Second
	egressConnectTimeout = 15 * time.Second
)

// Known channel kinds this target does not serve: FEATURE_OFF instead of
// UNSUPPORTED_KIND, like a GUI target with the feature turned off.
var featureKinds = map[string]bool{
	"attach.terminal": true, "attach.desktop": true, "spawn.console": true, "spawn.session": true,
	"list.serial_ports": true, "session.end": true,
}

type egressDialer struct {
	resolve        func(ctx context.Context, host string) ([]netip.Addr, error)
	dial           func(ctx context.Context, address string) (net.Conn, error)
	dnsTimeout     time.Duration
	connectTimeout time.Duration
}

func newEgressDialer() *egressDialer {
	var dialer net.Dialer
	return &egressDialer{
		resolve: func(ctx context.Context, host string) ([]netip.Addr, error) {
			return net.DefaultResolver.LookupNetIP(ctx, "ip", host)
		},
		dial: func(ctx context.Context, address string) (net.Conn, error) {
			return dialer.DialContext(ctx, "tcp", address)
		},
		dnsTimeout:     egressDNSTimeout,
		connectTimeout: egressConnectTimeout,
	}
}

type egressTarget struct {
	host     string
	port     int
	protocol string
}

func parseEgressTarget(params map[string]any) (*egressTarget, *Error) {
	if params["kind"] != egressKind {
		return nil, codeError(CodeUnsupportedKind)
	}
	host, okHost := params["host"].(string)
	protocol, okProtocol := params["protocol"].(string)
	port, okPort := intField(params["port"], -1<<31, 1<<31)
	if !okHost || !okProtocol || !okPort {
		return nil, codeError(CodeProtocolError)
	}
	if !validEgressHost(host) || !egressProtocols[protocol] || port < 0 || port > 65535 {
		return nil, codeError(CodeProtocolError)
	}
	if port == 0 || egressLiteralForbidden(host) {
		return nil, codeError(CodeTargetForbidden)
	}
	return &egressTarget{host: host, port: int(port), protocol: protocol}, nil
}

func (d *egressDialer) addresses(ctx context.Context, host string) ([]netip.Addr, *Error) {
	var addresses []netip.Addr
	if literal, ok := egressIPLiteral(host); ok {
		addresses = []netip.Addr{literal}
	} else {
		resolveCtx, cancel := context.WithTimeout(ctx, d.dnsTimeout)
		found, err := d.resolve(resolveCtx, host)
		cancel()
		if err != nil || len(found) == 0 {
			return nil, codeError(CodeDNSFailed)
		}
		addresses = found
	}
	var allowed []netip.Addr
	for _, address := range addresses {
		if !EgressAddressForbidden(address) {
			allowed = append(allowed, address)
		}
	}
	if len(allowed) == 0 {
		return nil, codeError(CodeTargetForbidden)
	}
	return allowed, nil
}

func (d *egressDialer) connect(ctx context.Context, target *egressTarget) (net.Conn, netip.Addr, *Error) {
	addresses, rejection := d.addresses(ctx, target.host)
	if rejection != nil {
		return nil, netip.Addr{}, rejection
	}
	deadline := time.Now().Add(d.connectTimeout)
	timedOut := false
	for _, address := range addresses {
		left := time.Until(deadline)
		if left <= 0 {
			timedOut = true
			break
		}
		dialCtx, cancel := context.WithTimeout(ctx, left)
		conn, err := d.dial(dialCtx, net.JoinHostPort(address.String(), strconv.Itoa(target.port)))
		cancel()
		if err == nil {
			if tcp, ok := conn.(*net.TCPConn); ok {
				_ = tcp.SetNoDelay(true)
			}
			return conn, address, nil
		}
		var netErr net.Error
		timedOut = errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout())
	}
	if timedOut {
		return nil, netip.Addr{}, codeError(CodeTargetTimeout)
	}
	return nil, netip.Addr{}, codeError(CodeTargetUnreachable)
}

func addressFamily(address netip.Addr) (string, string) {
	plain := address.Unmap()
	if plain.Is4() {
		return plain.String(), "ipv4"
	}
	return address.String(), "ipv6"
}

// egressDecision dials and returns the channel decision.
func (d *egressDialer) open(ctx context.Context, params map[string]any) (*openDecision, *Error) {
	target, rejection := parseEgressTarget(params)
	if rejection != nil {
		return nil, rejection
	}
	conn, address, rejection := d.connect(ctx, target)
	if rejection != nil {
		return nil, rejection
	}
	text, family := addressFamily(address)
	return &openDecision{
		info:   map[string]any{"address": text, "family": family},
		window: egressWindow,
		run:    func(ch *muxChannel) { pumpChannel(conn, ch) },
		cancel: func() { conn.Close() },
	}, nil
}

type halfCloser interface{ CloseWrite() error }

// pumpChannel bridges conn and ch until both directions ended (CLOSE
// `eof`), either side failed or the channel closed.
func pumpChannel(conn net.Conn, ch *muxChannel) {
	var (
		mu           sync.Mutex
		finished     bool
		socketEOF    bool
		outputClosed bool
	)
	done := make(chan struct{})
	finish := func(code string) {
		mu.Lock()
		if finished {
			mu.Unlock()
			return
		}
		finished = true
		mu.Unlock()
		conn.Close()
		ch.close(code)
		close(done)
	}
	bothEnded := func() bool {
		mu.Lock()
		defer mu.Unlock()
		return socketEOF && outputClosed
	}
	go func() {
		buf := make([]byte, maxPayload)
		for {
			n, err := conn.Read(buf)
			if n > 0 {
				if ch.write(buf[:n]) != nil {
					finish("closed")
					return
				}
			}
			if errors.Is(err, io.EOF) {
				if ch.sendEOF() != nil {
					finish("closed")
					return
				}
				mu.Lock()
				socketEOF = true
				mu.Unlock()
				if bothEnded() {
					finish("eof")
				}
				return
			}
			if err != nil {
				finish("closed")
				return
			}
		}
	}()
	go func() {
		for {
			chunk, eof, err := ch.read()
			if err != nil {
				finish("closed")
				return
			}
			if eof {
				if closer, ok := conn.(halfCloser); ok {
					if closer.CloseWrite() != nil {
						finish("closed")
						return
					}
				}
				mu.Lock()
				outputClosed = true
				mu.Unlock()
				if bothEnded() {
					finish("eof")
				}
				return
			}
			conn.SetWriteDeadline(time.Now().Add(2 * time.Minute))
			if _, err := conn.Write(chunk); err != nil {
				finish("closed")
				return
			}
			ch.consumedBytes(len(chunk))
		}
	}()
	select {
	case <-done:
	case <-ch.done:
		finish("closed")
	}
}
