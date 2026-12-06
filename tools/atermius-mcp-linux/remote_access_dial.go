package main

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/aterm-project/atermius/tools/atermius-mcp-linux/remoteaccess"
	"golang.org/x/sys/unix"
)

// The requester side: reach a host through another device of the account
// (its Connection Source), as the apps do for MCP-started connections.

// ttyPrompt asks the person at the controlling terminal. Without one, or
// in batch mode, every question is answered no: a PIN is never taken from
// a file, an environment variable or an MCP client.
type ttyPrompt struct {
	tty   *os.File
	lines *bufio.Reader
	log   io.Writer
}

func newTTYPrompt(batch bool, log io.Writer) *ttyPrompt {
	p := &ttyPrompt{log: log}
	if batch {
		return p
	}
	tty, err := os.OpenFile("/dev/tty", os.O_RDWR, 0)
	if err != nil {
		return p
	}
	if _, err := unix.IoctlGetTermios(int(tty.Fd()), unix.TCGETS); err != nil {
		tty.Close()
		return p
	}
	p.tty, p.lines = tty, bufio.NewReader(tty)
	return p
}

func (p *ttyPrompt) close() {
	if p.tty != nil {
		p.tty.Close()
	}
}

func (p *ttyPrompt) readLine(prompt string, secret bool) (string, bool) {
	if p.tty == nil {
		return "", false
	}
	fmt.Fprint(p.tty, prompt)
	if secret {
		restore, err := hideInput(int(p.tty.Fd()), p.tty)
		if err != nil {
			return "", false
		}
		defer restore()
	}
	line, err := p.lines.ReadString('\n')
	if err != nil && line == "" {
		return "", false
	}
	return strings.TrimRight(line, "\r\n"), true
}

func describeTarget(target remoteaccess.TargetInfo) string {
	return fmt.Sprintf("%s (%s, %s)", strconv.QuoteToGraphic(target.Name), target.Platform, target.Fingerprint)
}

func (p *ttyPrompt) PIN(target remoteaccess.TargetInfo, lastError string, attemptsLeft *int) (string, bool) {
	if p.tty == nil {
		return "", false
	}
	if lastError == remoteaccess.CodePinInvalid {
		if attemptsLeft != nil {
			fmt.Fprintf(p.tty, "Wrong PIN; %d attempts left before %s locks.\n", *attemptsLeft,
				strconv.QuoteToGraphic(target.Name))
		} else {
			fmt.Fprintln(p.tty, "Wrong PIN.")
		}
	} else if lastError == remoteaccess.CodePinChanged {
		fmt.Fprintln(p.tty, "The PIN changed while connecting; enter it again.")
	}
	pin, ok := p.readLine(fmt.Sprintf("PIN of %s: ", describeTarget(target)), true)
	return pin, ok && pin != ""
}

func (p *ttyPrompt) Confirm(kind string, target remoteaccess.TargetInfo) bool {
	if p.tty == nil {
		return false
	}
	switch kind {
	case "pin_off":
		fmt.Fprintf(p.tty, "%s had a PIN before and now connects without one.\n", describeTarget(target))
	default:
		fmt.Fprintf(p.tty, "%s is not verified yet: compare the fingerprint with Settings on that device.\n",
			describeTarget(target))
	}
	answer, ok := p.readLine("Continue? [y/N] ", false)
	answer = strings.ToLower(strings.TrimSpace(answer))
	return ok && (answer == "y" || answer == "yes")
}

func (p *ttyPrompt) Waiting(target remoteaccess.TargetInfo) {
	out := p.log
	if p.tty != nil {
		out = p.tty
	}
	fmt.Fprintf(out, "Waiting for %s to allow this device...\n", strconv.QuoteToGraphic(target.Name))
}

// explainDialError turns refusals a person can fix into instructions.
func explainDialError(err error, deviceID string) error {
	var remote *remoteaccess.Error
	if !errors.As(err, &remote) {
		return err
	}
	pair := "run `atermius-mcp-linux remote-access pair " + deviceID + "` in a terminal first"
	switch remote.Code {
	case remoteaccess.CodePinCancelled:
		return fmt.Errorf("%w: the device asks for its PIN; %s (the grant it gives lasts up to 8 hours, 30 minutes idle)", err, pair)
	case remoteaccess.CodeUnverifiedDeclined:
		return fmt.Errorf("%w: the device is not verified yet; %s", err, pair)
	case remoteaccess.CodePinRequired:
		return fmt.Errorf("%w: the device requires a PIN; %s", err, pair)
	case remoteaccess.CodePeerNotAllowed:
		return fmt.Errorf("%w: the device did not allow this one in time; allow it there or add it to its allow list", err)
	}
	return err
}

func remoteAccessDialer(prompt remoteaccess.RequesterPrompt) (*remoteaccess.Dialer, error) {
	account, store, err := remoteAccessContext()
	if err != nil {
		return nil, err
	}
	return &remoteaccess.Dialer{Account: account, Store: store, Prompt: prompt}, nil
}

// remoteAccessProxy pipes stdin/stdout through the device's egress, for
// OpenSSH's ProxyCommand.
func remoteAccessProxy(args []string, stdin io.Reader, stdout io.Writer) error {
	fs := flag.NewFlagSet("remote-access proxy", flag.ContinueOnError)
	batch := fs.Bool("batch", false, "never ask at the terminal (MCP-started connections)")
	protocol := fs.String("protocol", "ssh", "ssh, telnet, rdp, vnc or tcp (shown on the device)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 3 {
		return errors.New("usage: remote-access proxy [--batch] [--protocol P] DEVICE_ID HOST PORT")
	}
	deviceID, host := strings.ToLower(fs.Arg(0)), strings.Trim(fs.Arg(1), "[]")
	port, err := strconv.Atoi(fs.Arg(2))
	if err != nil || port < 1 || port > 65535 {
		return errors.New("invalid port")
	}
	prompt := newTTYPrompt(*batch, os.Stderr)
	defer prompt.close()
	dialer, err := remoteAccessDialer(prompt)
	if err != nil {
		return err
	}
	// SIGHUP/SIGTERM/SIGINT end the attempt at once, while connecting
	// too: an OpenSSH that gave up must not leave links pending.
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	connectCtx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	link, err := dialer.Connect(connectCtx, deviceID)
	if err != nil {
		return explainDialError(err, deviceID)
	}
	defer link.Close()
	stopClose := context.AfterFunc(ctx, link.Close)
	defer stopClose()
	stream, err := link.OpenEgress(connectCtx, host, port, *protocol)
	if err != nil {
		return fmt.Errorf("through %s: %w", strconv.QuoteToGraphic(link.Target.Name), err)
	}
	defer stream.Close()
	return pipeStream(ctx, stream, stdin, stdout, link.Done())
}

type egressStream interface {
	io.ReadWriter
	CloseWrite() error
}

// pipeStream copies both ways until the remote side ends; local EOF only
// half-closes.
func pipeStream(ctx context.Context, stream egressStream, stdin io.Reader, stdout io.Writer, linkDone <-chan struct{}) error {
	remoteDone := make(chan error, 1)
	go func() {
		_, err := io.Copy(stdout, stream)
		remoteDone <- err
	}()
	go func() {
		if _, err := io.Copy(stream, stdin); err == nil {
			_ = stream.CloseWrite()
		}
	}()
	select {
	case err := <-remoteDone:
		return err
	case <-linkDone:
		select {
		case err := <-remoteDone:
			return err
		case <-time.After(time.Second):
			return errors.New("the link to the device ended")
		}
	case <-ctx.Done():
		return nil
	}
}

// remoteAccessPair runs one interactive handshake so that MCP-started
// connections can resume the grant without asking.
func remoteAccessPair(args []string, stdout io.Writer) error {
	if len(args) != 1 || !remoteaccess.IsUUID(args[0]) {
		return errors.New("usage: remote-access pair DEVICE_ID")
	}
	deviceID := strings.ToLower(args[0])
	prompt := newTTYPrompt(false, os.Stderr)
	defer prompt.close()
	if prompt.tty == nil {
		return errors.New("pair needs a terminal to ask for the PIN")
	}
	dialer, err := remoteAccessDialer(prompt)
	if err != nil {
		return err
	}
	// A fresh handshake: drop any grant kept before.
	if err := dialer.Store.ForgetGrant(deviceID); err != nil {
		return err
	}
	signals, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer stop()
	ctx, cancel := context.WithTimeout(signals, 3*time.Minute)
	defer cancel()
	link, err := dialer.Connect(ctx, deviceID)
	if err != nil {
		return explainDialError(err, deviceID)
	}
	defer link.Close()
	until := time.Now().Add(5 * time.Second)
	for time.Now().Before(until) {
		if expires, idleUntil, ok := dialer.Store.StoredGrant(deviceID); ok {
			fmt.Fprintf(stdout, "Connected to %s (%s). Connections through it resume without asking until %s, "+
				"as long as one starts within %s of the last.\n",
				strconv.QuoteToGraphic(link.Target.Name), link.Auth, expires.Local().Format(time.DateTime),
				idleUntil.Sub(time.Now()).Round(time.Minute))
			return nil
		}
		select {
		case <-link.Done():
			return fmt.Errorf("the link ended: %s", link.Code())
		case <-signals.Done():
			return signals.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
	fmt.Fprintf(stdout, "Connected to %s (%s); it gave no grant to resume.\n", strconv.QuoteToGraphic(link.Target.Name), link.Auth)
	return nil
}
