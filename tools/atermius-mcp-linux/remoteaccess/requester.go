package remoteaccess

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"strings"
	"sync"
	"time"
)

// The requester side (protocol §4.3, §10, §13, §14.1): this headless
// device asks another device of the account to open a TCP connection
// from its network (egress.tcp), as apps/client/lib/remote_access does
// for MCP-started connections (design I29). PINs are typed by a person
// for each attempt and never stored; what is kept is the target's pinned
// key and verified advert (peers.json), and the resumable grant the target
// hands out after a full handshake (resume.json), so a later connection
// within the grant's lifetime needs no PIN.

const (
	requesterPinFailures = 5
	requesterPinWindow   = 15 * time.Minute
	requesterWindow      = 1 << 20
	requesterOpenTimeout = 30 * time.Second
	requesterPlatform    = "linux"
)

// TargetInfo describes the device a requester dials, for prompts.
type TargetInfo struct {
	DeviceID    string
	Name        string
	Platform    string
	Fingerprint string
}

// RequesterPrompt asks a person; a headless caller without a terminal
// answers no to everything, so nothing is decided on its behalf.
type RequesterPrompt interface {
	// PIN returns the target's PIN typed now, or ok=false to cancel.
	PIN(target TargetInfo, lastError string, attemptsLeft *int) (pin string, ok bool)
	// Confirm asks about a first contact without a PIN ("unverified") or
	// a target whose PIN was turned off ("pin_off").
	Confirm(kind string, target TargetInfo) bool
	// Waiting says the target must allow this device now.
	Waiting(target TargetInfo)
}

// Dialer dials other devices of the account as a requester.
type Dialer struct {
	Account *Account
	Store   *Store
	Prompt  RequesterPrompt
	Logf    func(string, ...any)

	now     func() time.Time
	entropy entropy
}

func (r *Dialer) clock() time.Time {
	if r.now != nil {
		return r.now()
	}
	return time.Now()
}

func (r *Dialer) random() entropy {
	if r.entropy != nil {
		return r.entropy
	}
	return osEntropy{}
}

func (r *Dialer) logf(format string, args ...any) {
	if r.Logf != nil {
		r.Logf(format, args...)
	}
}

// resume.json: grants this device received as a requester. The GUI apps
// keep them in memory; here every SSH connection is its own process, so
// they are kept on disk (0600, removed by `account logout`), bounded by
// the grant's absolute expiry and idle time as the target announced them.
type resumeFile struct {
	V        int                       `json:"v"`
	DeviceID string                    `json:"device_id"`
	Grants   map[string]*resumeGrant   `json:"grants"`
	Failures map[string][]proofAttempt `json:"pin_failures,omitempty"`
}

type resumeGrant struct {
	InstanceID string `json:"instance_id"`
	GrantID    string `json:"grant_id"`
	Secret     string `json:"secret"`
	ExpiresAt  string `json:"expires_at"`
	IdleTTL    int64  `json:"idle_ttl"`
	LastUsed   string `json:"last_used"`
}

// proofAttempt is a PIN proof sent to a target; it is recorded before the
// proof leaves and removed only once the target proved the PIN (M2).
type proofAttempt struct {
	At string `json:"at"`
	ID string `json:"id"`
}

// grantIdleMargin keeps the local idle check ahead of the target's.
const grantIdleMargin = 10 * time.Second

func (g *resumeGrant) usable(now time.Time) bool {
	expires, okExpires := ParseTimestamp(g.ExpiresAt)
	last, okLast := ParseTimestamp(g.LastUsed)
	_, okSecret := DecodeB64u(g.Secret, 32)
	idle := time.Duration(g.IdleTTL) * time.Second
	return okExpires && okLast && okSecret && g.GrantID != "" && idle > 0 &&
		now.Before(expires) && now.Before(last.Add(idle-grantIdleMargin))
}

func (s *Store) updateResume(fn func(*resumeFile) error) error {
	return s.Locked(func() error {
		file := &resumeFile{}
		found, err := s.readJSON("resume.json", file)
		if err != nil {
			return err
		}
		if !found || file.V != 1 || file.DeviceID != s.DeviceID {
			file = &resumeFile{V: 1, DeviceID: s.DeviceID}
		}
		if file.Grants == nil {
			file.Grants = map[string]*resumeGrant{}
		}
		if file.Failures == nil {
			file.Failures = map[string][]proofAttempt{}
		}
		if err := fn(file); err != nil {
			return err
		}
		return s.writeJSON("resume.json", file)
	})
}

// liveGrant returns the stored grant for the target instance while it is
// within its expiry and idle time; anything else is dropped.
func (s *Store) liveGrant(deviceID, instanceID string, now time.Time) (*resumeGrant, []byte) {
	var grant *resumeGrant
	var secret []byte
	_ = s.updateResume(func(file *resumeFile) error {
		g := file.Grants[deviceID]
		if g == nil {
			return nil
		}
		if !g.usable(now) {
			delete(file.Grants, deviceID)
			return nil
		}
		if g.InstanceID != instanceID {
			return nil
		}
		key, _ := DecodeB64u(g.Secret, 32)
		grant, secret = g, key
		return nil
	})
	return grant, secret
}

// touchGrant marks the grant as used now (a link on it opened, is open
// or closed), as the target counts its idle time from the last link.
func (s *Store) touchGrant(deviceID, grantID string, now time.Time) {
	_ = s.updateResume(func(file *resumeFile) error {
		if g := file.Grants[deviceID]; g != nil && g.GrantID == grantID {
			g.LastUsed = Timestamp(now)
		}
		return nil
	})
}

// ForgetGrant drops the stored grant for a target.
func (s *Store) ForgetGrant(deviceID string) error {
	return s.updateResume(func(file *resumeFile) error {
		delete(file.Grants, deviceID)
		return nil
	})
}

// StoredGrant reports when the stored grant for a target ends at the
// latest (its expiry, or its idle limit if no link uses it).
func (s *Store) StoredGrant(deviceID string) (expires, idleUntil time.Time, ok bool) {
	_ = s.Locked(func() error {
		file := &resumeFile{}
		if found, err := s.readJSON("resume.json", file); err != nil || !found || file.DeviceID != s.DeviceID {
			return nil
		}
		g := file.Grants[deviceID]
		if g == nil || !g.usable(time.Now()) {
			return nil
		}
		expires, _ = ParseTimestamp(g.ExpiresAt)
		last, _ := ParseTimestamp(g.LastUsed)
		idleUntil, ok = last.Add(time.Duration(g.IdleTTL)*time.Second), true
		return nil
	})
	return expires, idleUntil, ok
}

func recentAttempts(attempts []proofAttempt, now time.Time) []proofAttempt {
	var kept []proofAttempt
	for _, attempt := range attempts {
		if at, ok := ParseTimestamp(attempt.At); ok && now.Sub(at) < requesterPinWindow {
			kept = append(kept, attempt)
		}
	}
	return kept
}

// pinAttemptsExhausted reports whether 5 proofs failed within 15 minutes;
// a store that cannot be read counts as exhausted.
func (s *Store) pinAttemptsExhausted(deviceID string, now time.Time) bool {
	exhausted := true
	_ = s.updateResume(func(file *resumeFile) error {
		kept := recentAttempts(file.Failures[deviceID], now)
		if len(kept) == 0 {
			delete(file.Failures, deviceID)
		} else {
			file.Failures[deviceID] = kept
		}
		exhausted = len(kept) >= requesterPinFailures
		return nil
	})
	return exhausted
}

// beginPinProof records the proof as failed before it is sent, so a
// crash or a target that never answers still counts it.
func (s *Store) beginPinProof(deviceID string, now time.Time) (string, error) {
	id := B64u(randomBytes(9))
	exhausted := true
	err := s.updateResume(func(file *resumeFile) error {
		kept := recentAttempts(file.Failures[deviceID], now)
		exhausted = len(kept) >= requesterPinFailures
		if !exhausted {
			kept = append(kept, proofAttempt{At: Timestamp(now), ID: id})
		}
		file.Failures[deviceID] = kept
		return nil
	})
	if err != nil || exhausted {
		return "", codeError(CodePinAttemptsExhausted)
	}
	return id, nil
}

// clearPinProof removes a proof the target answered with a verified M2.
func (s *Store) clearPinProof(deviceID, id string) {
	_ = s.updateResume(func(file *resumeFile) error {
		attempts := file.Failures[deviceID]
		for i, attempt := range attempts {
			if attempt.ID == id {
				file.Failures[deviceID] = append(attempts[:i:i], attempts[i+1:]...)
				break
			}
		}
		if len(file.Failures[deviceID]) == 0 {
			delete(file.Failures, deviceID)
		}
		return nil
	})
}

// targetView is what the requester knows about a target before dialing.
type targetView struct {
	info        TargetInfo
	pinned      *PeerPin
	key         ed25519.PublicKey
	pinRequired bool
	online      bool
	accepting   bool
	egress      bool
}

// lookup pins the target's key (TOFU from the account device list) and
// takes pin_required and features from its advert only when the advert
// verifies against that pinned key and is not older than the last one.
func (r *Dialer) lookup(ctx context.Context, deviceID string) (*targetView, error) {
	devices, err := r.Account.AccountDevices(ctx)
	if err != nil {
		return nil, err
	}
	var entry *AccountDevice
	for i := range devices {
		if devices[i].DeviceID == deviceID {
			entry = &devices[i]
		}
	}
	if entry == nil || !entry.Active {
		return nil, &Error{Code: CodePeerUnknown, Detail: "not an active device of this account"}
	}
	pinned, err := r.Store.PinPeerFromDirectory(deviceID, entry.SigningKey, entry.Platform, r.clock())
	if err != nil {
		return nil, err
	}
	key, _ := DecodeB64u(pinned.Key, 32)
	view := &targetView{
		info: TargetInfo{
			DeviceID: deviceID, Name: entry.Name, Platform: pinned.Platform, Fingerprint: KeyFingerprint(key),
		},
		pinned: pinned, key: ed25519.PublicKey(key),
	}
	remote, err := r.Account.RemoteDevices(ctx)
	if err != nil {
		return nil, err
	}
	for _, device := range remote {
		if device.DeviceID != deviceID || device.Advert == nil {
			continue
		}
		view.online, view.accepting = device.Online, device.Accepting
		if advert, ok := r.verifiedAdvert(deviceID, key, device.Advert, device.AdvertSignature); ok {
			_ = r.Store.UpdatePeer(deviceID, func(p *PeerPin) {
				seq, _ := intField(advert["seq"], 1, 1<<53-1)
				if seq >= p.AdvertSeq {
					p.Advert, p.AdvertSignature, p.AdvertSeq = advert, device.AdvertSignature, seq
				}
			})
		}
	}
	if pin, err := r.Store.Peer(deviceID); err == nil && pin != nil {
		view.pinned = pin
	}
	if advert := view.pinned.Advert; advert != nil {
		view.pinRequired = advert["pin_required"] == true
		if name, ok := advert["device_name"].(string); ok && name != "" {
			view.info.Name = cleanName(name, view.info.Name)
		}
		if platform, ok := advert["platform"].(string); ok && platforms[platform] {
			view.info.Platform = platform
		}
		features, _ := advert["features"].([]any)
		for _, feature := range features {
			view.egress = view.egress || feature == "egress"
		}
	}
	return view, nil
}

func (r *Dialer) verifiedAdvert(deviceID string, key []byte, advert map[string]any, signature string) (map[string]any, bool) {
	sig, ok := DecodeB64u(signature, 64)
	if !ok {
		return nil, false
	}
	// Re-decode through JSON numbers so JCS matches the signer's bytes.
	raw, err := json.Marshal(advert)
	if err != nil {
		return nil, false
	}
	parsed, err := decodeJSONObject(raw)
	if err != nil {
		return nil, false
	}
	body, err := JCS(parsed)
	if err != nil || len(body) > 4096 {
		return nil, false
	}
	if !verifySignature(key, append([]byte(advertFormat+"\x00"), body...), sig) {
		return nil, false
	}
	if parsed["format"] != advertFormat || parsed["account_id"] != r.Account.AccountID || parsed["device_id"] != deviceID {
		return nil, false
	}
	return parsed, true
}

// RequesterLink is a secured link to a target.
type RequesterLink struct {
	Target TargetInfo
	Auth   string

	socket  *linkSocket
	mux     *targetMux
	done    chan struct{}
	mu      sync.Mutex
	code    string
	grantID string
}

// Close ends the link.
func (l *RequesterLink) Close() {
	l.mux.closeAll(CodeLinkClosed)
	l.socket.close(CodeLinkClosed)
}

// Code is why the link ended (after Done).
func (l *RequesterLink) Code() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.code
}

// Done is closed when the link ends.
func (l *RequesterLink) Done() <-chan struct{} { return l.done }

// Connect opens a secured link to the target device.
func (r *Dialer) Connect(ctx context.Context, deviceID string) (*RequesterLink, error) {
	if !IsUUID(deviceID) {
		return nil, errors.New("the device id must be a UUID")
	}
	deviceID = strings.ToLower(deviceID)
	if deviceID == r.Account.DeviceID {
		return nil, errors.New("this is the device itself")
	}
	view, err := r.lookup(ctx, deviceID)
	if err != nil {
		return nil, err
	}
	if !view.online {
		return nil, &Error{Code: "REMOTE_TARGET_OFFLINE", Detail: view.info.Name + " is offline"}
	}
	var created struct {
		LinkID string `json:"link_id"`
		Ticket string `json:"ticket"`
		Target struct {
			DeviceID   string `json:"device_id"`
			InstanceID string `json:"instance_id"`
		} `json:"target"`
	}
	request := map[string]any{
		"target_device_id": deviceID, "target_instance_id": nil, "requester_instance_id": nil,
		"request_id": NewUUID(),
	}
	if err := r.Account.Call(ctx, http.MethodPost, "/api/v1/remote/links", request, &created); err != nil {
		return nil, err
	}
	if !IsUUID(created.LinkID) || !ticketChars.MatchString(created.Ticket) || created.Target.DeviceID != deviceID {
		return nil, errProtocol
	}
	socket, err := dialLink(ctx, r.Account.Server, created.Ticket)
	if err != nil {
		return nil, err
	}
	info := socket.info
	if info.Role != "requester" || info.Terminator != "device" || info.LinkID != created.LinkID ||
		info.PeerDeviceID != deviceID {
		socket.close(CodeProtocolError)
		return nil, errProtocol
	}
	instance := info.PeerInstance
	if instance == "" {
		instance = created.Target.InstanceID
	}
	io := &helloIO{socket: socket}
	// A signal or timeout ends the handshake at once (an approval or a
	// PIN can otherwise wait up to its own deadline).
	stopAbort := context.AfterFunc(ctx, socket.abort)
	secured, err := r.handshake(ctx, io, info.LinkID, instance, view)
	if !stopAbort() {
		wipeSecured(secured)
		return nil, fmt.Errorf("connecting to %s: %w", view.info.Name, ctx.Err())
	}
	if err != nil {
		code := CodeLinkClosed
		var remote *Error
		if errors.As(err, &remote) {
			code = remote.Code
		}
		if remote == nil || remote.Detail != "peer closed the link" {
			socket.close(handshakeCloseCode(code))
		} else {
			socket.abort()
		}
		return nil, err
	}
	socket.secure(secured.cipher)
	link := &RequesterLink{
		Target: view.info, Auth: secured.auth, socket: socket, mux: newRequesterMux(socket), done: make(chan struct{}),
		grantID: secured.resumedGrant,
	}
	go r.frameLoop(link, deviceID, instance, secured)
	go r.keepGrantFresh(link, deviceID)
	return link, nil
}

func wipeSecured(secured *requesterSecured) {
	if secured != nil {
		wipe(secured.grantSecret)
	}
}

// keepGrantFresh marks the link's grant as used while the link is up and
// when it ends: the target does not count idle time while a link is open.
func (r *Dialer) keepGrantFresh(link *RequesterLink, deviceID string) {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	touch := func() {
		link.mu.Lock()
		id := link.grantID
		link.mu.Unlock()
		if id != "" {
			r.Store.touchGrant(deviceID, id, r.clock())
		}
	}
	touch()
	for {
		select {
		case <-link.done:
			touch()
			return
		case <-ticker.C:
			touch()
		}
	}
}

func handshakeCloseCode(code string) string {
	switch code {
	case CodePinCancelled, CodeUnverifiedDeclined, CodePinRequired, CodeTargetUnverified,
		CodePinAttemptsExhausted, CodeBadSignature, CodePeerKeyChanged:
		return code
	}
	return CodeLinkClosed
}

type requesterSecured struct {
	cipher       *frameCipher
	auth         string
	grantSecret  []byte
	grantTTL     int64
	resumedGrant string
}

func (r *Dialer) handshake(ctx context.Context, io helloTransport, linkID, instance string, view *targetView) (*requesterSecured, error) {
	deadline := r.clock().Add(handshakeTimeout)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	target := view.info
	linkSalt, _ := uuidBytes(linkID)
	grant, resumeSecret := r.Store.liveGrant(target.DeviceID, instance, r.clock())
	defer func() { wipe(resumeSecret) }()
	autoRetryUsed := false
	lastError := ""
	var attemptsLeft *int
	for hellos := 0; ; hellos++ {
		if hellos >= maxHellos {
			code := lastError
			if code == "" {
				code = CodeProtocolError
			}
			return nil, &Error{Code: code, AttemptsLeft: attemptsLeft}
		}
		resume := grant != nil
		ephSecret := r.random().ephemeralSecret()
		secured, retry, err := func() (*requesterSecured, bool, error) {
			defer wipe(ephSecret)
			hello := &clientHello{
				version: 1, suite: handshakeSuite, resume: resume, linkID: linkID, accountID: r.Account.AccountID,
				requesterDeviceID: r.Account.DeviceID, requesterPlatform: requesterPlatform,
				targetDeviceID: target.DeviceID, eph: x25519Public(ephSecret), nonce: r.random().nonce(),
				pinMethods: []string{pinMethod}, time: r.clock(),
			}
			if resume {
				hello.grantID = grant.GrantID
			}
			input, err := hello.signingInput()
			if err != nil {
				return nil, false, err
			}
			helloBody, err := hello.encode(ed25519.Sign(r.Account.Signer, input))
			if err != nil {
				return nil, false, err
			}
			tr := &transcript{}
			tr.add(helloBody)
			if err := io.sendHello(helloBody); err != nil {
				return nil, false, err
			}
			replyBody, reply, err := receiveHandshake(io, deadline)
			if err != nil {
				return nil, false, err
			}
			if reply["msg"] == "reject" {
				rejection, err := parseReject(reply)
				if err != nil {
					return nil, false, codeError(CodeProtocolError)
				}
				if rejection.Code == CodeGrantUnknown && resume && !autoRetryUsed {
					// The one automatic full retry (protocol §10.3).
					_ = r.Store.ForgetGrant(target.DeviceID)
					wipe(resumeSecret)
					grant, resumeSecret = nil, nil
					autoRetryUsed = true
					return nil, true, nil
				}
				if rejection.Code == CodeGrantUnknown || rejection.Code == CodeGrantRevoked {
					_ = r.Store.ForgetGrant(target.DeviceID)
				}
				return nil, false, rejection
			}
			th, err := parseTargetHello(reply)
			if err != nil || th.version != 1 || th.linkID != linkID || !constantTimeEqual(th.ch, sha256Sum(helloBody)) {
				return nil, false, codeError(CodeProtocolError)
			}
			signed, err := th.signingInput()
			if err != nil {
				return nil, false, err
			}
			if !verifySignature(view.key, signed, th.sig) {
				return nil, false, codeError(CodeBadSignature)
			}
			if resume != (th.auth == "resume") {
				return nil, false, codeError(CodeProtocolError)
			}
			tr.add(replyBody)
			shared, err := x25519Shared(ephSecret, th.eph)
			if err != nil {
				return nil, false, codeError(CodeProtocolError)
			}
			defer wipe(shared)
			var ikm []byte
			confirm, clearPinSeen, pinVerified := false, false, false
			switch th.auth {
			case "resume":
				ikm = append(append([]byte(nil), shared...), resumeSecret...)
			case "none", "approval":
				// Downgrade and first-contact rules (protocol §10.2).
				if view.pinRequired {
					return nil, false, &Error{Code: CodePinRequired, Detail: "the target's signed advert requires a PIN"}
				}
				if view.pinned.PinSeen {
					if r.Prompt == nil || !r.Prompt.Confirm("pin_off", target) {
						return nil, false, &Error{Code: CodePinRequired, Detail: "the target had a PIN before"}
					}
					clearPinSeen = true
				}
				if !view.pinned.Confirmed {
					if r.Prompt == nil || !r.Prompt.Confirm("unverified", target) {
						return nil, false, &Error{Code: CodeUnverifiedDeclined}
					}
					confirm = true
				}
				if th.auth == "approval" {
					if r.Prompt != nil {
						r.Prompt.Waiting(target)
					}
					approvalBody, approval, err := receiveHandshake(io, deadline)
					if err != nil {
						return nil, false, err
					}
					if approval["msg"] == "reject" {
						rejection, err := parseReject(approval)
						if err != nil {
							return nil, false, codeError(CodeProtocolError)
						}
						return nil, false, rejection
					}
					if parseApprovalOK(approval) != nil {
						return nil, false, codeError(CodeProtocolError)
					}
					tr.add(approvalBody)
				}
				ikm = append([]byte(nil), shared...)
			case "pin":
				params := th.pin
				if params.method != pinMethod || !argonAllowed(params.argonOps, params.argonMem) {
					return nil, false, codeError(CodeUnsupportedSuite)
				}
				publicB := new(big.Int).SetBytes(params.b)
				if !srpValidPublic(publicB) {
					return nil, false, codeError(CodeProtocolError)
				}
				if r.Store.pinAttemptsExhausted(target.DeviceID, r.clock()) {
					return nil, false, codeError(CodePinAttemptsExhausted)
				}
				if r.Prompt == nil {
					return nil, false, codeError(CodePinCancelled)
				}
				typed, ok := r.Prompt.PIN(target, lastError, attemptsLeft)
				if !ok {
					return nil, false, codeError(CodePinCancelled)
				}
				proof, err := srpProof(typed, params, publicB, srpIdentity(r.Account.AccountID, target.DeviceID), r.random())
				if err != nil {
					return nil, false, err
				}
				defer proof.wipe()
				// Counted as failed until the target proves the PIN.
				attempt, err := r.Store.beginPinProof(target.DeviceID, r.clock())
				if err != nil {
					return nil, false, err
				}
				proofBody := encodePinProof(proof.publicA, proof.m1)
				tr.add(proofBody)
				if err := io.sendHello(proofBody); err != nil {
					return nil, false, err
				}
				answerBody, answer, err := receiveHandshake(io, deadline)
				if err != nil {
					return nil, false, err
				}
				if answer["msg"] == "reject" {
					// Every proof without a verified pin_ok stays counted.
					rejection, err := parseReject(answer)
					if err != nil {
						return nil, false, codeError(CodeProtocolError)
					}
					if rejection.Code == CodePinInvalid {
						lastError, attemptsLeft = rejection.Code, rejection.AttemptsLeft
						return nil, true, nil
					}
					if rejection.Code == CodePinChanged && !autoRetryUsed {
						autoRetryUsed = true
						lastError, attemptsLeft = rejection.Code, nil
						return nil, true, nil
					}
					return nil, false, rejection
				}
				m2, err := parsePinOK(answer)
				if err != nil || !constantTimeEqual(m2, proof.m2) {
					return nil, false, codeError(CodeTargetUnverified)
				}
				r.Store.clearPinProof(target.DeviceID, attempt)
				tr.add(answerBody)
				ikm = append(append([]byte(nil), shared...), proof.sessionKey...)
				pinVerified = true
			default:
				return nil, false, codeError(CodeProtocolError)
			}
			thH := tr.hash()
			keys := deriveLinkKeys(ikm, thH, linkSalt)
			wipe(ikm)
			defer keys.wipe()
			finished := encodeFinished(hmacSHA256(keys.fkR, thH))
			tr.add(finished)
			if err := io.sendHello(finished); err != nil {
				return nil, false, err
			}
			_, final, err := receiveHandshake(io, deadline)
			if err != nil {
				return nil, false, err
			}
			if final["msg"] == "reject" {
				rejection, err := parseReject(final)
				if err != nil {
					return nil, false, codeError(CodeProtocolError)
				}
				return nil, false, rejection
			}
			macT, err := parseFinished(final)
			if err != nil {
				return nil, false, codeError(CodeProtocolError)
			}
			if !constantTimeEqual(macT, hmacSHA256(keys.fkT, tr.hash())) {
				return nil, false, codeError(CodeBadSignature)
			}
			// Authenticated: keep what a person confirmed or SRP proved.
			_ = r.Store.UpdatePeer(target.DeviceID, func(p *PeerPin) {
				switch {
				case pinVerified:
					p.PinSeen, p.Confirmed = true, true
				default:
					if clearPinSeen {
						p.PinSeen = false
					}
					if confirm {
						p.Confirmed = true
					}
				}
			})
			sent, received := io.helloCounts()
			result := &requesterSecured{
				cipher: newFrameCipher(linkSalt, keys.kR2T, keys.ivR2T, keys.kT2R, keys.ivT2R, sent, received),
				auth:   th.auth,
			}
			if th.auth == "resume" {
				result.resumedGrant = grant.GrantID
			}
			if th.auth != "resume" && th.grantTTL > 0 {
				result.grantSecret = append([]byte(nil), keys.grantSecret...)
				result.grantTTL = th.grantTTL
			}
			return result, false, nil
		}()
		if err != nil {
			return nil, err
		}
		if retry {
			continue
		}
		return secured, nil
	}
}

func receiveHandshake(io helloTransport, deadline time.Time) ([]byte, map[string]any, error) {
	body, err := io.receiveHello(deadline)
	if errors.Is(err, errHelloTimeout) {
		return nil, nil, codeError(CodeHandshakeTimeout)
	}
	if err != nil {
		return nil, nil, err
	}
	message, err := decodeCanonical(body)
	if err != nil {
		return nil, nil, codeError(CodeProtocolError)
	}
	return body, message, nil
}

type pinProof struct {
	publicA, m1, m2, sessionKey []byte
}

func (p *pinProof) wipe() { wipe(p.sessionKey) }

func srpProof(pin string, params *targetPin, publicB *big.Int, identity []byte, random entropy) (*pinProof, error) {
	password, err := stretchPIN(pin, params.argonSalt, params.argonOps, params.argonMem)
	if err != nil {
		return nil, codeError(CodeUnsupportedSuite)
	}
	x := srpX(params.srpSalt, identity, password)
	wipe(password)
	randomA := random.srpPrivate()
	a := srpPrivateValue(randomA)
	wipe(randomA)
	publicA := srpPublicA(a)
	u := srpU(publicA, publicB)
	if u.Sign() == 0 {
		return nil, codeError(CodeProtocolError)
	}
	s := srpRequesterS(publicB, x, a, u)
	m1 := srpM1(publicA, publicB, s)
	return &pinProof{
		publicA: srpPad(publicA, srpPadLength), m1: m1, m2: srpM2(publicA, m1, s), sessionKey: srpSessionKey(s),
	}, nil
}

// frameLoop reads the secured link: channel frames go to the mux; on
// channel 0 the grant is kept, PING answered and LINK_CLOSE ends the link.
func (r *Dialer) frameLoop(link *RequesterLink, deviceID, instance string, secured *requesterSecured) {
	socket := link.socket
	grantSecret := secured.grantSecret
	defer func() { wipe(grantSecret) }()
	end := func(code string) {
		link.mu.Lock()
		if link.code == "" {
			link.code = code
		}
		link.mu.Unlock()
		link.mux.closeAll(code)
		close(link.done)
	}
	for {
		frame, err := socket.next(time.Time{})
		if err != nil {
			code := socket.remoteCode()
			var remote *Error
			if errors.As(err, &remote) && remote.Code != CodeProtocolError {
				code = remote.Code
				socket.abort()
			} else if errors.Is(err, errProtocol) {
				socket.close(CodeProtocolError)
				code = CodeProtocolError
			}
			end(code)
			return
		}
		if frame.channel != 0 {
			if err := link.mux.handle(frame); err != nil {
				socket.close(CodeProtocolError)
				end(CodeProtocolError)
				return
			}
			continue
		}
		switch frame.typ {
		case frameLinkClose:
			code := CodeLinkClosed
			if payload, err := decodeJSONObject(frame.body); err == nil {
				if c, ok := payload["code"].(string); ok && codePattern.MatchString(c) {
					code = c
				}
			}
			socket.abort()
			end(code)
			return
		case framePing:
			if len(frame.body) != 8 {
				socket.close(CodeProtocolError)
				end(CodeProtocolError)
				return
			}
			_ = socket.writeFrame(framePong, 0, frame.body)
		case framePong:
		case frameCtrl:
			message, err := decodeJSONObject(frame.body)
			if err != nil {
				continue
			}
			switch message["t"] {
			case "grant":
				if grantSecret != nil {
					r.keepGrant(link, deviceID, instance, message, grantSecret, secured.grantTTL)
					wipe(grantSecret)
					grantSecret = nil
				}
			case "revoked":
				_ = r.Store.ForgetGrant(deviceID)
			}
		default:
			socket.close(CodeProtocolError)
			end(CodeProtocolError)
			return
		}
	}
}

func (r *Dialer) keepGrant(link *RequesterLink, deviceID, instance string, message map[string]any, secret []byte, maxTTL int64) {
	now := r.clock()
	id, _ := message["grant_id"].(string)
	expires, ok := ParseTimestamp(stringField(message, "expires_at"))
	idle, okIdle := intField(message["idle_ttl"], 1, 7*24*3600)
	if !fieldsExactly(message, []string{"t", "grant_id", "expires_at", "idle_ttl"}) || !okIdle || !ok ||
		len(id) == 0 || !expires.After(now) || expires.After(now.Add(time.Duration(maxTTL+300)*time.Second)) {
		return
	}
	if _, valid := DecodeB64u(id, 16); !valid {
		return
	}
	if r.Store.updateResume(func(file *resumeFile) error {
		file.Grants[deviceID] = &resumeGrant{
			InstanceID: instance, GrantID: id, Secret: B64u(secret), ExpiresAt: Timestamp(expires),
			IdleTTL: idle, LastUsed: Timestamp(now),
		}
		return nil
	}) == nil {
		link.mu.Lock()
		link.grantID = id
		link.mu.Unlock()
	}
}

// EgressStream is one egress.tcp channel as a byte stream.
type EgressStream struct {
	Address string
	ch      *muxChannel
	pending []byte
	eof     bool
}

// OpenEgress asks the target to connect to host:port (protocol §14.1).
func (l *RequesterLink) OpenEgress(ctx context.Context, host string, port int, protocol string) (*EgressStream, error) {
	if !validEgressHost(host) || port < 1 || port > 65535 || !egressProtocols[protocol] {
		return nil, errors.New("invalid egress target")
	}
	params := map[string]any{"kind": egressKind, "host": host, "port": port, "protocol": protocol}
	ch, accepted, err := l.mux.open(ctx, params, requesterWindow, time.Now().Add(requesterOpenTimeout))
	if err != nil {
		return nil, err
	}
	address, _ := accepted["address"].(string)
	return &EgressStream{Address: address, ch: ch}, nil
}

func (s *EgressStream) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if len(s.pending) == 0 {
		if s.eof {
			return 0, io.EOF
		}
		chunk, eof, err := s.ch.read()
		if err != nil {
			s.ch.mu.Lock()
			code := s.ch.closeCode
			s.ch.mu.Unlock()
			if code == "eof" || code == closeNormal {
				return 0, io.EOF
			}
			return 0, &Error{Code: code}
		}
		if eof {
			s.eof = true
			return 0, io.EOF
		}
		s.pending = chunk
	}
	n := copy(p, s.pending)
	s.pending = s.pending[n:]
	s.ch.consumedBytes(n)
	return n, nil
}

func (s *EgressStream) Write(p []byte) (int, error) {
	if err := s.ch.write(p); err != nil {
		return 0, err
	}
	return len(p), nil
}

// CloseWrite half-closes this side (CTRL eof).
func (s *EgressStream) CloseWrite() error { return s.ch.sendEOF() }

// Close ends the channel.
func (s *EgressStream) Close() error {
	code := closeNormal
	if s.eof {
		code = "eof"
	}
	s.ch.close(code)
	return nil
}
