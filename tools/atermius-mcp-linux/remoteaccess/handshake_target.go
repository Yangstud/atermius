package remoteaccess

import (
	"context"
	"crypto/ed25519"
	"errors"
	"math/big"
	"time"
)

const (
	maxHellos        = 3
	helloTimeSkew    = 300 * time.Second
	handshakeTimeout = 120 * time.Second
	rejectGrace      = 30 * time.Second
	directoryTimeout = 10 * time.Second
)

// entropy supplies the handshake's random values; tests inject fixed ones.
type entropy interface {
	ephemeralSecret() []byte
	nonce() []byte
	srpPrivate() []byte
}

type osEntropy struct{}

func (osEntropy) ephemeralSecret() []byte { return randomBytes(32) }
func (osEntropy) nonce() []byte           { return randomBytes(32) }
func (osEntropy) srpPrivate() []byte      { return randomBytes(32) }

// helloTransport carries HELLO bodies of one link and counts them, so the
// frame cipher starts at the right seq (protocol §9.2).
type helloTransport interface {
	sendHello(body []byte) error
	receiveHello(deadline time.Time) ([]byte, error)
	helloCounts() (sent, received uint64)
}

// AccountDevice is one row of GET /api/v1/devices as the handshake needs it.
type AccountDevice struct {
	DeviceID   string
	SigningKey string
	Platform   string
	Name       string
	Active     bool
}

// requesterGate is the target's local authorization (design §7.13).
type requesterGate interface {
	// decision is "allowed", "denied" or "known" (also for new devices)
	// for a requester presenting key (b64u), or decisionKeyChanged when it
	// was allowed for another key.
	decision(deviceID, key string) string
	// remember records a requester that reached the handshake.
	remember(device AccountDevice, platform, key string)
	// approve waits for a local decision: true (allowed), false (denied)
	// or an error when nobody decided in time.
	approve(ctx context.Context, device AccountDevice, key string) (bool, error)
}

type securedLink struct {
	cipher       *frameCipher
	auth         string
	tier         string
	peerPlatform string
	grantID      string
	grantExpires time.Time
	pinVerified  bool
	web          bool
}

type targetHandshake struct {
	store      *Store
	signer     ed25519.PrivateKey
	accountID  string
	deviceID   string
	instanceID string
	grants     *grantBook
	now        func() time.Time
	entropy    entropy
	directory  func(context.Context) ([]AccountDevice, error)
	gate       requesterGate
	epoch      func() int64
	logf       func(string, ...any)
	// deadline ends the handshake (zero: handshakeTimeout from run).
	deadline time.Time
}

// targetLinkState tracks one link across its client_hello attempts.
type targetLinkState struct {
	linkRecorded bool
	admitted     bool
	lastReject   string
}

func (t *targetHandshake) directoryEntry(ctx context.Context, deviceID string) *AccountDevice {
	ctx, cancel := context.WithTimeout(ctx, directoryTimeout)
	defer cancel()
	devices, err := t.directory(ctx)
	if err != nil {
		return nil
	}
	for i := range devices {
		if devices[i].DeviceID == deviceID {
			return &devices[i]
		}
	}
	return nil
}

var terminalRejects = map[string]bool{
	CodePeerDenied: true, CodePeerNotAllowed: true, CodeHelloReplayed: true, CodeBadSignature: true,
	CodeAccountMismatch: true, CodePeerUnknown: true, CodePeerKeyChanged: true, CodeProtocolError: true,
}

type attemptOutcome struct {
	link      *securedLink
	rejection *Error
	terminal  bool
}

func rejectOutcome(e *Error) attemptOutcome {
	return attemptOutcome{rejection: e, terminal: terminalRejects[e.Code]}
}

// run performs the target side of protocol §10 for one link whose peer
// the server named peerDeviceID. It returns the secured link or the
// refusal; the caller closes the link on error.
func (t *targetHandshake) run(ctx context.Context, io helloTransport, linkID, peerDeviceID string) (*securedLink, error) {
	// The whole handshake, the wait for the first hello included, ends
	// handshakeTimeout after the link paired.
	deadline := t.deadline
	if deadline.IsZero() {
		deadline = t.now().Add(handshakeTimeout)
	}
	state := &targetLinkState{}
	defer func() {
		if state.admitted {
			_ = t.store.releaseHello(t.now(), t.instanceID, linkID)
		}
	}()
	wait := handshakeTimeout
	for hellos := 0; ; hellos++ {
		remaining := deadline.Sub(t.now())
		if remaining <= 0 {
			return nil, codeError(CodeHandshakeTimeout)
		}
		body, err := io.receiveHello(t.now().Add(min(wait, remaining)))
		if errors.Is(err, errHelloTimeout) {
			code := CodeHandshakeTimeout
			if hellos > 0 && wait < remaining && state.lastReject != "" {
				code = state.lastReject
			}
			return nil, codeError(code)
		}
		if err != nil {
			return nil, err
		}
		message, err := decodeCanonical(body)
		if err != nil {
			_ = io.sendHello(encodeReject(codeError(CodeProtocolError)))
			return nil, errProtocol
		}
		if message["msg"] != "client_hello" || hellos >= maxHellos {
			_ = io.sendHello(encodeReject(codeError(CodeProtocolError)))
			return nil, errProtocol
		}
		outcome, err := t.attempt(ctx, io, body, message, linkID, peerDeviceID, state, deadline)
		if err != nil {
			return nil, err
		}
		if outcome.link != nil {
			return outcome.link, nil
		}
		rejection := outcome.rejection
		state.lastReject = rejection.Code
		_ = io.sendHello(encodeReject(rejection))
		if outcome.terminal || hellos+1 >= maxHellos {
			return nil, rejection
		}
		wait = rejectGrace
	}
}

func (t *targetHandshake) attempt(ctx context.Context, io helloTransport, helloBody []byte, message map[string]any,
	linkID, peerDeviceID string, state *targetLinkState, deadline time.Time) (attemptOutcome, error) {
	hello, err := parseClientHello(message)
	if err != nil {
		return rejectOutcome(codeError(CodeProtocolError)), nil
	}
	requester := hello.requesterDeviceID
	switch {
	case hello.version != 1 || hello.suite != handshakeSuite:
		return rejectOutcome(codeError(CodeUnsupportedSuite)), nil
	case hello.linkID != linkID:
		return rejectOutcome(codeError(CodeHelloReplayed)), nil
	case hello.accountID != t.accountID:
		return rejectOutcome(codeError(CodeAccountMismatch)), nil
	case hello.targetDeviceID != t.deviceID:
		return rejectOutcome(codeError(CodeHelloReplayed)), nil
	case requester != peerDeviceID || requester == t.deviceID:
		return rejectOutcome(codeError(CodePeerUnknown)), nil
	}
	entry := t.directoryEntry(ctx, requester)
	if entry == nil || !entry.Active {
		return rejectOutcome(codeError(CodePeerUnknown)), nil
	}
	pinned, err := t.store.PinPeerFromDirectory(requester, entry.SigningKey, entry.Platform, t.now())
	if err != nil {
		var remote *Error
		if errors.As(err, &remote) {
			return rejectOutcome(remote), nil
		}
		return attemptOutcome{}, err
	}
	key, _ := DecodeB64u(pinned.Key, 32)
	input, err := hello.signingInput()
	if err != nil || !verifySignature(key, input, hello.signature) {
		return rejectOutcome(codeError(CodeBadSignature)), nil
	}
	if d := hello.time.Sub(t.now()); d > helloTimeSkew || d < -helloTimeSkew {
		return rejectOutcome(codeError(CodeHelloReplayed)), nil
	}
	decision := t.gate.decision(requester, pinned.Key)
	if decision == decisionKeyChanged {
		// Allowed for another key than the one pinned now (design §7.13).
		t.logf("device %s presents another key than the one it was allowed with: refused", requester)
		return rejectOutcome(codeError(CodePeerKeyChanged)), nil
	}
	rejection, recorded, err := t.store.admitHello(t.now(), t.instanceID, requester, B64u(hello.nonce), linkID,
		state.linkRecorded, decision == RequesterDenied)
	if err != nil {
		return attemptOutcome{}, err
	}
	if recorded {
		state.linkRecorded = true
	}
	if rejection != nil {
		t.logf("refused a handshake from %s: %s", requester, rejection.Code)
		return rejectOutcome(rejection), nil
	}
	state.admitted = true

	web := hello.requesterPlatform == "web" || pinned.Platform == "web" || entry.Platform == "web"
	platform := hello.requesterPlatform
	if web {
		platform = "web"
	}
	fingerprint := KeyFingerprint(key)
	t.gate.remember(*entry, platform, pinned.Key)

	epoch := t.epoch()
	allowed := decision == RequesterAllowed
	var (
		auth        string
		tier        = tierStrong
		pinVerified bool
		challenge   *pinChallenge
		privateB    *big.Int
		resumed     *grant
		secret      []byte
		generation  int64
	)
	if hello.resume {
		status, err := t.store.PinStatus(t.now())
		if err != nil {
			return attemptOutcome{}, err
		}
		generation = status.Generation
		secret, resumed = t.grants.resume(hello.grantID, requester, epoch, generation)
		if resumed == nil {
			return rejectOutcome(codeError(CodeGrantUnknown)), nil
		}
		auth, tier, pinVerified = "resume", resumed.tier, resumed.pinVerified
	} else {
		challenge, err = t.store.pinChallenge(t.now(), func() *big.Int {
			random := t.entropy.srpPrivate()
			privateB = srpPrivateValue(random)
			wipe(random)
			return privateB
		})
		if err != nil {
			return attemptOutcome{}, err
		}
		generation = challenge.generation
		switch {
		case challenge.enabled:
			supported := false
			for _, method := range hello.pinMethods {
				supported = supported || method == pinMethod
			}
			if !supported {
				return rejectOutcome(codeError(CodeUnsupportedSuite)), nil
			}
			if challenge.rejection != nil {
				return rejectOutcome(challenge.rejection), nil
			}
			auth = "pin"
		case allowed:
			auth = "none"
		default:
			auth = "approval"
		}
	}

	ephSecret := t.entropy.ephemeralSecret()
	defer wipe(ephSecret)
	tr := &transcript{}
	tr.add(helloBody)
	reply := &targetHello{
		version: 1, linkID: linkID, ch: sha256Sum(helloBody), eph: x25519Public(ephSecret),
		nonce: t.entropy.nonce(), auth: auth, grantTTL: grantTTLSecs, idleTTL: idleTTLSecs,
	}
	if web {
		reply.grantTTL, reply.idleTTL = 0, webIdleTTLSec
	}
	if auth == "pin" {
		reply.pin = &targetPin{
			method: pinMethod, argonSalt: challenge.argonSalt, argonOps: challenge.ops, argonMem: challenge.mem,
			srpSalt: challenge.srpSalt, b: challenge.publicB,
		}
	}
	input, err = reply.signingInput()
	if err != nil {
		return attemptOutcome{}, err
	}
	replyBody, err := reply.encode(ed25519.Sign(t.signer, input))
	if err != nil {
		return attemptOutcome{}, err
	}
	tr.add(replyBody)
	if err := io.sendHello(replyBody); err != nil {
		return attemptOutcome{}, err
	}
	shared, err := x25519Shared(ephSecret, hello.eph)
	if err != nil {
		return rejectOutcome(codeError(CodeProtocolError)), nil
	}
	defer wipe(shared)

	var ikm []byte
	switch auth {
	case "resume":
		ikm = append(append([]byte(nil), shared...), secret...)
		wipe(secret)
	case "none":
		ikm = append([]byte(nil), shared...)
	case "approval":
		t.logf("device %s (%s, %s) asks to use this device; run `remote-access allow %s` to allow it",
			entry.Name, platform, fingerprint, requester)
		approveCtx, cancel := context.WithDeadline(ctx, deadline)
		answer, err := t.gate.approve(approveCtx, *entry, pinned.Key)
		cancel()
		var remote *Error
		if errors.As(err, &remote) && remote.Code == CodePeerKeyChanged {
			return rejectOutcome(remote), nil
		}
		if err != nil {
			return rejectOutcome(codeError(CodePeerNotAllowed)), nil
		}
		if !answer {
			return rejectOutcome(codeError(CodePeerDenied)), nil
		}
		allowed = true
		approval := encodeApprovalOK()
		tr.add(approval)
		if err := io.sendHello(approval); err != nil {
			return attemptOutcome{}, err
		}
		ikm = append([]byte(nil), shared...)
	case "pin":
		proofBody, err := io.receiveHello(deadline)
		if errors.Is(err, errHelloTimeout) {
			return attemptOutcome{}, codeError(CodeHandshakeTimeout)
		}
		if err != nil {
			return attemptOutcome{}, err
		}
		proofMessage, err := decodeCanonical(proofBody)
		if err != nil {
			return rejectOutcome(codeError(CodeProtocolError)), nil
		}
		publicA, m1, err := parsePinProof(proofMessage)
		if err != nil {
			return rejectOutcome(codeError(CodeProtocolError)), nil
		}
		tr.add(proofBody)
		result, err := t.store.checkPinProof(t.now(), challenge.generation, privateB, challenge.publicB, publicA, m1)
		if err != nil {
			return attemptOutcome{}, err
		}
		if result.rejection != nil {
			t.logf("wrong PIN from %s (%s): %s", entry.Name, requester, result.rejection.Code)
			return rejectOutcome(result.rejection), nil
		}
		ok := encodePinOK(result.m2)
		tr.add(ok)
		if err := io.sendHello(ok); err != nil {
			return attemptOutcome{}, err
		}
		ikm = append(append([]byte(nil), shared...), result.sessionKey...)
		wipe(result.sessionKey)
		pinVerified = true
		if !allowed && web {
			tier = tierLimited
		}
	}

	linkSalt, _ := uuidBytes(linkID)
	thH := tr.hash()
	keys := deriveLinkKeys(ikm, thH, linkSalt)
	wipe(ikm)
	defer keys.wipe()
	finishedBody, err := io.receiveHello(deadline)
	if errors.Is(err, errHelloTimeout) {
		return attemptOutcome{}, codeError(CodeHandshakeTimeout)
	}
	if err != nil {
		return attemptOutcome{}, err
	}
	finishedMessage, err := decodeCanonical(finishedBody)
	if err != nil {
		return rejectOutcome(codeError(CodeProtocolError)), nil
	}
	macR, err := parseFinished(finishedMessage)
	if err != nil {
		return rejectOutcome(codeError(CodeProtocolError)), nil
	}
	if !constantTimeEqual(macR, hmacSHA256(keys.fkR, thH)) {
		return rejectOutcome(codeError(CodeBadSignature)), nil
	}
	tr.add(finishedBody)
	if err := io.sendHello(encodeFinished(hmacSHA256(keys.fkT, tr.hash()))); err != nil {
		return attemptOutcome{}, err
	}

	var issued *grant
	if auth == "resume" {
		issued = resumed
	} else {
		grantSecret := keys.grantSecret
		if web {
			grantSecret = nil
		}
		issued = t.grants.issue(requester, tier, pinVerified, !web, epoch, generation, grantSecret)
	}
	t.grants.linkOpened(issued.id)
	if pinVerified || auth == "approval" {
		_ = t.store.UpdatePeer(requester, func(p *PeerPin) { p.Confirmed = true })
	}
	sent, received := io.helloCounts()
	return attemptOutcome{link: &securedLink{
		cipher:       newFrameCipher(linkSalt, keys.kT2R, keys.ivT2R, keys.kR2T, keys.ivR2T, sent, received),
		auth:         auth,
		tier:         tier,
		peerPlatform: platform,
		grantID:      issued.id,
		grantExpires: issued.expiresAt,
		pinVerified:  pinVerified,
		web:          web,
	}}, nil
}

var errHelloTimeout = errors.New("hello timeout")
