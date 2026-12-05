package main

import (
	"context"
	"errors"
	"net"
	"strconv"
	"strings"
	"time"

	"github.com/aterm-project/atermius/tools/atermius-mcp-linux/remoteaccess"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

// selfDevice is the device id of the signed-in CLI session.
func (cloudRecords) selfDevice() string {
	session, err := storedCloudAccount()
	if err != nil || session.Access == nil || session.Access.Device == nil {
		return ""
	}
	return session.Access.Device["device_id"]
}

// hostSourceDevice returns the device a saved host connects through when
// its Connection Source is another device of the account, else "". It
// follows HostConnectionSource.ofHost (design §13.1): a legacy SSH value
// written later by an older client wins, and "cloud" there means Server.
func hostSourceDevice(host map[string]any, self string) string {
	manifest, _ := host["_manifest"].(map[string]any)
	stored, _ := manifest["connection_source"].(string)
	device, ok := strings.CutPrefix(stored, "device:")
	if !ok {
		return ""
	}
	device = strings.ToLower(strings.TrimSpace(device))
	if !remoteaccess.IsUUID(device) || device == strings.ToLower(self) {
		return ""
	}
	protocol := stringField(host, "protocol")
	if (protocol == "" || protocol == "ssh") && manifest["ssh_connection_mode"] == "cloud" {
		return ""
	}
	return device
}

// streamConn adapts an egress stream for golang.org/x/crypto/ssh.
type streamConn struct {
	*remoteaccess.EgressStream
}

type viaAddr string

func (a viaAddr) Network() string { return "atermius-egress" }
func (a viaAddr) String() string  { return string(a) }

func (c streamConn) LocalAddr() net.Addr              { return viaAddr("local") }
func (c streamConn) RemoteAddr() net.Addr             { return viaAddr(c.Address) }
func (c streamConn) SetDeadline(time.Time) error      { return nil }
func (c streamConn) SetReadDeadline(time.Time) error  { return nil }
func (c streamConn) SetWriteDeadline(time.Time) error { return nil }

var errKeyCaptured = errors.New("host key captured")

// scanHostKeysVia reads the host's public keys through the device, like
// ssh-keyscan: one SSH key exchange per key family, stopped before any
// authentication. It never prompts: without a grant or the allow list the
// device refuses and the error says what to run.
func scanHostKeysVia(ctx context.Context, device, host string, port int) ([]byte, error) {
	dialer, err := remoteAccessDialer(nil)
	if err != nil {
		return nil, err
	}
	link, err := dialer.Connect(ctx, device)
	if err != nil {
		return nil, explainDialError(err, device)
	}
	defer link.Close()
	hostPort := net.JoinHostPort(host, strconv.Itoa(port))
	var lines []string
	families := [][]string{
		{ssh.KeyAlgoED25519},
		{ssh.KeyAlgoECDSA256, ssh.KeyAlgoECDSA384, ssh.KeyAlgoECDSA521},
		{ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256, ssh.KeyAlgoRSA},
	}
	var firstErr error
	for _, algorithms := range families {
		if ctx.Err() != nil {
			break
		}
		stream, err := link.OpenEgress(ctx, host, port, "ssh")
		if err != nil {
			firstErr = err
			break
		}
		var captured ssh.PublicKey
		done := make(chan struct{})
		go func() {
			select {
			case <-ctx.Done():
				stream.Close()
			case <-done:
			}
		}()
		_, _, _, err = ssh.NewClientConn(streamConn{stream}, hostPort, &ssh.ClientConfig{
			User: "atermius-keyscan", HostKeyAlgorithms: algorithms, Timeout: 15 * time.Second,
			HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
				captured = key
				return errKeyCaptured
			},
		})
		close(done)
		stream.Close()
		if captured != nil {
			lines = append(lines, knownhosts.Line([]string{knownhosts.Normalize(hostPort)}, captured))
		} else if firstErr == nil && err != nil && !strings.Contains(err.Error(), "no common algorithm") {
			firstErr = err
		}
	}
	if len(lines) == 0 {
		if firstErr == nil {
			firstErr = errors.New("no host key")
		}
		return nil, firstErr
	}
	return []byte(strings.Join(lines, "\n") + "\n"), nil
}
