package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/aterm-project/atermius/tools/atermius-mcp-linux/remoteaccess"
	"golang.org/x/sys/unix"
)

const remoteAccessUsage = `atermius-mcp-linux remote-access run [--name NAME]   Serve this device to the account's other devices
atermius-mcp-linux remote-access status               Show settings, PIN, agent and links
atermius-mcp-linux remote-access enable|disable       Turn Remote Access on or off
atermius-mcp-linux remote-access session-sync on|off  Report this device's MCP SSH sessions
atermius-mcp-linux remote-access name NAME            Device name shown to other devices
atermius-mcp-linux remote-access approval-wait SECONDS
                                                      How long an unknown device waits for allow (0-60)
atermius-mcp-linux remote-access pin set|change|disable|reset|status
atermius-mcp-linux remote-access devices              List the account's devices and their state
atermius-mcp-linux remote-access requesters           List devices that asked or were decided on
atermius-mcp-linux remote-access allow|deny|forget DEVICE_ID
atermius-mcp-linux remote-access revoke-all           End every grant and deny every known device
atermius-mcp-linux remote-access pair DEVICE_ID       Connect once to another device (PIN at this terminal)
                                                      so connections through it resume without asking
atermius-mcp-linux remote-access proxy [--batch] DEVICE_ID HOST PORT
                                                      Pipe stdin/stdout to HOST:PORT through that device
                                                      (OpenSSH ProxyCommand)

Sign in first with account login. Other devices of the same account can
then pick this device as a Connection Source. A device must enter the PIN
of this device, or be on its allow list; nobody else is let in.`

// remoteAccessContext opens the stored account session and the
// device-scoped remote access state.
func remoteAccessContext() (*remoteaccess.Account, *remoteaccess.Store, error) {
	session, err := storedCloudAccount()
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil, errors.New("not signed in; run account login first")
	}
	if err != nil {
		return nil, nil, err
	}
	if session.Access == nil || session.Access.Device == nil {
		return nil, nil, errors.New("this account session has no device identity; run account logout and account login again")
	}
	account, err := remoteaccess.NewAccount(session.Server, session.AccessToken, session.Access.AccountID,
		session.Access.Device, nil)
	if err != nil {
		return nil, nil, err
	}
	if session.AccountID != "" && session.AccountID != account.AccountID {
		return nil, nil, errors.New("the saved account session is inconsistent; run account login again")
	}
	configDir, err := os.UserConfigDir()
	if err != nil {
		return nil, nil, err
	}
	store, err := remoteaccess.OpenStore(filepath.Join(configDir, name, "account", "remote-access"),
		account.AccountID, account.DeviceID)
	if err != nil {
		return nil, nil, err
	}
	return account, store, nil
}

func newSyncID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b[:])
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

// reportLocalSessions writes this process's MCP SSH sessions for the
// remote-access agent (Session Sync). Without a signed-in device it does
// nothing.
func reportLocalSessions(sessions []syncedSession) {
	_, store, err := remoteAccessContext()
	if err != nil {
		return
	}
	entries := make([]remoteaccess.SessionEntry, 0, len(sessions))
	for _, s := range sessions {
		kind := "quick"
		if remoteaccess.IsUUID(s.hostID) {
			kind = "host"
		}
		entries = append(entries, remoteaccess.SessionEntry{
			SessionID: s.id, Protocol: "ssh", Kind: kind, State: "connected", StartedAt: s.started,
			VaultID: s.vaultID, HostID: s.hostID,
		})
	}
	_ = store.WriteLocalSessions(os.Getpid(), entries)
}

func remoteAccessCommand(args []string, stdin io.Reader, stdout io.Writer) error {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		fmt.Fprintln(stdout, remoteAccessUsage)
		return nil
	}
	action, rest := args[0], args[1:]
	switch action {
	case "run":
		return remoteAccessRun(rest)
	case "proxy":
		return remoteAccessProxy(rest, stdin, stdout)
	case "pair":
		return remoteAccessPair(rest, stdout)
	}
	account, store, err := remoteAccessContext()
	if err != nil {
		return err
	}
	now := time.Now()
	switch action {
	case "status":
		return remoteAccessStatus(account, store, stdout)
	case "enable", "disable":
		if len(rest) != 0 {
			return errors.New("unexpected argument")
		}
		_, err := store.UpdateSettings(func(s *remoteaccess.Settings) error {
			s.RemoteAccess = action == "enable"
			return nil
		})
		if err == nil {
			fmt.Fprintf(stdout, "Remote Access is %s.\n", map[bool]string{true: "on", false: "off"}[action == "enable"])
		}
		return err
	case "session-sync":
		if len(rest) != 1 || (rest[0] != "on" && rest[0] != "off") {
			return errors.New("usage: remote-access session-sync on|off")
		}
		settings, err := store.UpdateSettings(func(s *remoteaccess.Settings) error {
			if rest[0] == "on" && !s.RemoteAccess {
				return errors.New("turn Remote Access on first (remote-access enable)")
			}
			s.SessionSync = rest[0] == "on"
			return nil
		})
		if err == nil {
			fmt.Fprintf(stdout, "Session Sync is %s.\n", onOff(settings.SessionSync))
		}
		return err
	case "name":
		if len(rest) != 1 {
			return errors.New("usage: remote-access name NAME")
		}
		clean := remoteaccess.SanitizeDeviceName(rest[0])
		if clean == "" {
			return errors.New("the device name must have 1-64 printable characters")
		}
		_, err := store.UpdateSettings(func(s *remoteaccess.Settings) error {
			s.DeviceName = clean
			return nil
		})
		if err == nil {
			fmt.Fprintf(stdout, "Device name: %s\n", strconv.QuoteToGraphic(clean))
		}
		return err
	case "approval-wait":
		if len(rest) != 1 {
			return errors.New("usage: remote-access approval-wait SECONDS")
		}
		seconds, err := strconv.Atoi(rest[0])
		if err != nil || seconds < 0 || seconds > 60 {
			return errors.New("the approval wait is 0-60 seconds")
		}
		_, err = store.UpdateSettings(func(s *remoteaccess.Settings) error {
			s.ApprovalWait = &seconds
			return nil
		})
		return err
	case "pin":
		return remoteAccessPin(store, rest, stdin, stdout)
	case "devices":
		return remoteAccessDevices(account, store, stdout)
	case "requesters":
		return remoteAccessRequesters(store, stdout)
	case "allow", "deny":
		if len(rest) != 1 || !remoteaccess.IsUUID(rest[0]) {
			return fmt.Errorf("usage: remote-access %s DEVICE_ID", action)
		}
		id := rest[0]
		if id == account.DeviceID {
			return errors.New("this is the device itself")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		devices, err := account.AccountDevices(ctx)
		if err != nil {
			return fmt.Errorf("could not check the account's devices: %w", err)
		}
		var device *remoteaccess.AccountDevice
		for i := range devices {
			if devices[i].DeviceID == id {
				device = &devices[i]
			}
		}
		if device == nil && action == "allow" {
			return errors.New("no device with this id in the account")
		}
		// The decision is made for the key pinned now (trust on first use,
		// never re-pinned): a different key served later is refused.
		name, platform, key, fingerprint := "", "", "", ""
		if device != nil {
			name, platform = device.Name, device.Platform
			pinned, err := store.PinPeerFromDirectory(id, device.SigningKey, device.Platform, now)
			if err != nil && action == "allow" {
				return fmt.Errorf("%w: the account lists another key for this device than the one pinned before; "+
					"it is not allowed", err)
			}
			if err == nil {
				key = pinned.Key
			} else if earlier, _ := store.Peer(id); earlier != nil {
				key = earlier.Key
			}
		} else if earlier, _ := store.Peer(id); earlier != nil {
			key = earlier.Key
		}
		if raw, ok := remoteaccess.DecodeB64u(key, 32); ok {
			fingerprint = remoteaccess.KeyFingerprint(raw)
		}
		if _, err := store.Decide(id, action == "allow", name, platform, key, now); err != nil {
			return err
		}
		if action == "allow" {
			fmt.Fprintf(stdout, "Allowed %s with key %s. Compare it with Settings › Remote access on that device.\n"+
				"It can connect without the PIN when the PIN is off; another key is refused.\n",
				strconv.QuoteToGraphic(name), fingerprint)
		} else {
			fmt.Fprintf(stdout, "Denied %s. Its links and grants end now.\n", id)
		}
		return nil
	case "forget":
		if len(rest) != 1 || !remoteaccess.IsUUID(rest[0]) {
			return errors.New("usage: remote-access forget DEVICE_ID")
		}
		found, err := store.Forget(rest[0])
		if err == nil && !found {
			return errors.New("no decision recorded for this device")
		}
		return err
	case "revoke-all":
		if len(rest) != 0 {
			return errors.New("unexpected argument")
		}
		if err := store.RevokeAll(now); err != nil {
			return err
		}
		fmt.Fprintln(stdout, "Every grant ended and every known device is denied.")
		return nil
	}
	return fmt.Errorf("unknown remote-access command %q\n%s", action, remoteAccessUsage)
}

func onOff(on bool) string {
	if on {
		return "on"
	}
	return "off"
}

func remoteAccessRun(args []string) error {
	fs := flag.NewFlagSet("remote-access run", flag.ContinueOnError)
	deviceName := fs.String("name", "", "device name shown to other devices (saved)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return errors.New("unexpected argument")
	}
	account, store, err := remoteAccessContext()
	if err != nil {
		// Not signed in or no device identity: restarting cannot help.
		return &remoteaccess.StopError{Err: err}
	}
	if *deviceName != "" {
		clean := remoteaccess.SanitizeDeviceName(*deviceName)
		if clean == "" {
			return errors.New("the device name must have 1-64 printable characters")
		}
		if _, err := store.UpdateSettings(func(s *remoteaccess.Settings) error {
			s.DeviceName = clean
			return nil
		}); err != nil {
			return err
		}
	}
	hostname, _ := os.Hostname()
	logger := log.New(os.Stderr, "remote-access: ", log.LstdFlags)
	agent := &remoteaccess.Agent{
		Account: account, Store: store, AppVersion: version, DefaultName: hostname,
		Logf: logger.Printf, Sessions: store.LocalSessions,
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	logger.Printf("device %s of account %s; state in %s", account.DeviceID, account.AccountID, store.Dir)
	return agent.Run(ctx)
}

func remoteAccessStatus(account *remoteaccess.Account, store *remoteaccess.Store, stdout io.Writer) error {
	settings, err := store.ReadSettings()
	if err != nil {
		return err
	}
	pin, err := store.PinStatus(time.Now())
	if err != nil {
		return err
	}
	fmt.Fprintf(stdout, "Server:        %s\n", account.Server)
	fmt.Fprintf(stdout, "Device:        %s\n", account.DeviceID)
	if settings.DeviceName != "" {
		fmt.Fprintf(stdout, "Name:          %s\n", strconv.QuoteToGraphic(settings.DeviceName))
	}
	fmt.Fprintf(stdout, "Remote Access: %s\n", onOff(settings.RemoteAccess))
	fmt.Fprintf(stdout, "Session Sync:  %s\n", onOff(settings.SessionSync))
	fmt.Fprintf(stdout, "PIN:           %s\n", describePin(pin))
	fmt.Fprintf(stdout, "Approval wait: %s\n", settings.ApprovalWaitDuration())
	allowed, denied := 0, 0
	for _, record := range settings.Requesters {
		switch record.State {
		case remoteaccess.RequesterAllowed:
			allowed++
		case remoteaccess.RequesterDenied:
			denied++
		}
	}
	fmt.Fprintf(stdout, "Requesters:    %d allowed, %d denied\n", allowed, denied)
	status, err := store.ReadStatus()
	if err == nil && status != nil && status.PID > 0 && syscall.Kill(status.PID, 0) == nil && status.State != "stopped" {
		fmt.Fprintf(stdout, "Agent:         %s (pid %d, since %s)\n", status.State, status.PID, status.Since)
		for _, link := range status.Links {
			fmt.Fprintf(stdout, "  link %s\n", link.Describe())
		}
	} else {
		fmt.Fprintln(stdout, "Agent:         not running (remote-access run)")
		if status != nil && status.Error != "" {
			fmt.Fprintf(stdout, "Last error:    %s\n", status.Error)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if devices, err := account.RemoteDevices(ctx); err == nil {
		for _, device := range devices {
			if device.DeviceID == account.DeviceID {
				fmt.Fprintf(stdout, "Server view:   online=%t accepting=%t\n", device.Online, device.Accepting)
			}
		}
	}
	return nil
}

func describePin(pin remoteaccess.PinStatus) string {
	switch pin.State {
	case remoteaccess.PinOff:
		return "off"
	case remoteaccess.PinLockedTemp:
		return fmt.Sprintf("on, locked until %s after %d wrong attempts", pin.LockedUntil.Local().Format(time.DateTime), pin.Failures)
	case remoteaccess.PinHardLock:
		return "on, hard-locked (pin reset, then pin set)"
	}
	if pin.Failures > 0 {
		return fmt.Sprintf("on (%d wrong attempts)", pin.Failures)
	}
	return "on"
}

func remoteAccessDevices(account *remoteaccess.Account, store *remoteaccess.Store, stdout io.Writer) error {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	devices, err := account.AccountDevices(ctx)
	if err != nil {
		return err
	}
	remote, _ := account.RemoteDevices(ctx)
	online := map[string]remoteaccess.RemoteDevice{}
	for _, device := range remote {
		online[device.DeviceID] = device
	}
	settings, err := store.ReadSettings()
	if err != nil {
		return err
	}
	for _, device := range devices {
		if !device.Active {
			continue
		}
		state := "unknown"
		if device.DeviceID == account.DeviceID {
			state = "this device"
		} else if record := settings.Requesters[device.DeviceID]; record != nil {
			state = record.State
		}
		presence := "offline"
		if view, ok := online[device.DeviceID]; ok && view.Online {
			presence = "online"
			if view.Accepting {
				presence = "online, accepting"
			}
		}
		fmt.Fprintf(stdout, "%s  %-8s %-18s %-12s %s\n", device.DeviceID, device.Platform, presence, state,
			strconv.QuoteToGraphic(device.Name))
	}
	return nil
}

func remoteAccessRequesters(store *remoteaccess.Store, stdout io.Writer) error {
	settings, err := store.ReadSettings()
	if err != nil {
		return err
	}
	if len(settings.Requesters) == 0 {
		fmt.Fprintln(stdout, "No device has asked yet.")
		return nil
	}
	now := time.Now()
	for _, id := range settings.SortedRequesters() {
		record := settings.Requesters[id]
		state := record.State
		if until, ok := remoteaccess.ParseTimestamp(record.WaitingUntil); ok && until.After(now) {
			state += " (waiting for allow)"
		}
		seen := record.SeenAt
		if seen == "" {
			seen = "-"
		}
		fmt.Fprintf(stdout, "%s  %-28s %-8s %-25s seen %s  %s\n", id, state, record.Platform, record.Fingerprint, seen,
			strconv.QuoteToGraphic(record.Name))
	}
	return nil
}

func remoteAccessPin(store *remoteaccess.Store, args []string, stdin io.Reader, stdout io.Writer) error {
	if len(args) != 1 {
		return errors.New("usage: remote-access pin set|change|disable|reset|status")
	}
	reader := newSecretReader(stdin, stdout)
	now := time.Now()
	status, err := store.PinStatus(now)
	if err != nil {
		return err
	}
	switch args[0] {
	case "status":
		fmt.Fprintf(stdout, "PIN: %s\n", describePin(status))
		return nil
	case "set", "change":
		if status.Enabled() {
			if args[0] == "set" {
				return errors.New("a PIN is already set; use pin change, or pin reset if it is forgotten")
			}
			if err := verifyCurrentPin(store, reader, now); err != nil {
				return err
			}
		} else if args[0] == "change" {
			return errors.New("no PIN is set; use pin set")
		}
		pin, err := reader.read("New PIN (6-32 characters): ")
		if err != nil {
			return err
		}
		if _, err := remoteaccess.ValidateTargetPIN(pin); err != nil {
			return err
		}
		if reader.tty {
			again, err := reader.read("Repeat the new PIN: ")
			if err != nil {
				return err
			}
			if again != pin {
				return errors.New("the PINs differ")
			}
		}
		if err := store.SetPin(pin); err != nil {
			return err
		}
		fmt.Fprintln(stdout, "PIN set. Every earlier grant is revoked.")
		return nil
	case "disable":
		if !status.Enabled() {
			return errors.New("no PIN is set")
		}
		if err := verifyCurrentPin(store, reader, now); err != nil {
			return err
		}
		if err := store.DisablePin(); err != nil {
			return err
		}
		fmt.Fprintln(stdout, "PIN off. Only devices on the allow list (or allowed while they wait) can connect.")
		return nil
	case "reset":
		if err := store.DisablePin(); err != nil {
			return err
		}
		fmt.Fprintln(stdout, "PIN removed and every grant revoked. Set a new one with pin set.")
		return nil
	}
	return errors.New("usage: remote-access pin set|change|disable|reset|status")
}

func verifyCurrentPin(store *remoteaccess.Store, reader *secretReader, now time.Time) error {
	current, err := reader.read("Current PIN: ")
	if err != nil {
		return err
	}
	ok, err := store.VerifyPin(current, now)
	if err != nil {
		return err
	}
	if !ok {
		return errors.New("wrong PIN (counted towards the lockout)")
	}
	return nil
}

// secretReader reads PINs without echo from a terminal, or one per line
// from a pipe.
type secretReader struct {
	in     io.Reader
	lines  *bufio.Reader
	out    io.Writer
	tty    bool
	fd     int
	prompt io.Writer
}

func newSecretReader(in io.Reader, out io.Writer) *secretReader {
	r := &secretReader{in: in, out: out, lines: bufio.NewReader(in)}
	if file, ok := in.(*os.File); ok {
		if _, err := unix.IoctlGetTermios(int(file.Fd()), unix.TCGETS); err == nil {
			r.tty = true
			r.fd = int(file.Fd())
		}
	}
	return r
}

func (r *secretReader) read(prompt string) (string, error) {
	if r.tty {
		fmt.Fprint(os.Stderr, prompt)
		restore, err := hideInput(r.fd, os.Stderr)
		if err != nil {
			return "", err
		}
		defer restore()
	}
	line, err := r.lines.ReadString('\n')
	if err != nil && !(errors.Is(err, io.EOF) && line != "") {
		return "", errors.New("no PIN entered")
	}
	return strings.TrimRight(line, "\r\n"), nil
}

// hideInput turns echo off on the terminal fd until restore. A signal
// that arrives meanwhile (Ctrl-C) restores the terminal before the
// process ends, so the shell is never left without echo.
func hideInput(fd int, out io.Writer) (restore func(), err error) {
	original, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	if err != nil {
		return nil, err
	}
	silent := *original
	silent.Lflag &^= unix.ECHO
	silent.Lflag |= unix.ICANON | unix.ISIG
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT)
	if err := unix.IoctlSetTermios(fd, unix.TCSETS, &silent); err != nil {
		signal.Stop(signals)
		return nil, err
	}
	done := make(chan struct{})
	var once sync.Once
	put := func() {
		once.Do(func() {
			_ = unix.IoctlSetTermios(fd, unix.TCSETS, original)
			fmt.Fprintln(out)
		})
	}
	go func() {
		select {
		case sig := <-signals:
			put()
			code := 130
			if s, ok := sig.(syscall.Signal); ok {
				code = 128 + int(s)
			}
			os.Exit(code)
		case <-done:
		}
	}()
	return func() {
		close(done)
		signal.Stop(signals)
		put()
	}, nil
}
