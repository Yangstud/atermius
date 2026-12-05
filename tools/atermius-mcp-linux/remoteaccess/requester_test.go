package remoteaccess

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// requesterScript plays the target's messages of a vector and checks the
// requester's against it.
type requesterScript struct{ scriptTransport }

func (s *requesterScript) sendHello(body []byte) error {
	m := s.next("requester")
	if m == nil {
		s.t.Fatalf("unexpected requester message %s", body)
	}
	if string(body) != m["text"] {
		s.t.Fatalf("requester %s mismatch:\n got %s\nwant %s", m["msg"], body, m["text"])
	}
	s.index++
	s.sent++
	return nil
}

func (s *requesterScript) receiveHello(time.Time) ([]byte, error) {
	m := s.next("target")
	if m == nil {
		return nil, errHelloTimeout
	}
	s.index++
	s.received++
	return []byte(m["text"].(string)), nil
}

type fixedPrompt struct {
	pin      string
	confirm  bool
	asked    []string
	waitings int
}

func (p *fixedPrompt) PIN(TargetInfo, string, *int) (string, bool) {
	p.asked = append(p.asked, "pin")
	return p.pin, p.pin != ""
}

func (p *fixedPrompt) Confirm(kind string, _ TargetInfo) bool {
	p.asked = append(p.asked, kind)
	return p.confirm
}

func (p *fixedPrompt) Waiting(TargetInfo) { p.waitings++ }

func vectorDialer(t *testing.T, v map[string]any, prompt RequesterPrompt) (*Dialer, *targetView, *requesterScript) {
	t.Helper()
	requester := v["requester"].(map[string]any)
	target := v["target"].(map[string]any)
	now, _ := ParseTimestamp(v["time"].(string))
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), v["account_id"].(string), requester["device_id"].(string))
	if err != nil {
		t.Fatal(err)
	}
	var srp []byte
	if _, ok := v["srp_a"]; ok {
		srp = hexField(t, v, "srp_a")
	}
	targetKey := ed25519.NewKeyFromSeed(hexField(t, target, "seed")).Public().(ed25519.PublicKey)
	pinned, err := store.PinPeerFromDirectory(target["device_id"].(string), B64u(targetKey), "linux", now)
	if err != nil {
		t.Fatal(err)
	}
	d := &Dialer{
		Account: &Account{
			AccountID: v["account_id"].(string), DeviceID: requester["device_id"].(string),
			Signer: ed25519.NewKeyFromSeed(hexField(t, requester, "seed")),
		},
		Store: store, Prompt: prompt, now: func() time.Time { return now },
		entropy: fixedEntropy{eph: hexField(t, requester, "eph_secret"), nonceValue: hexField(t, requester, "nonce"), srp: srp},
	}
	view := &targetView{
		info:   TargetInfo{DeviceID: target["device_id"].(string), Name: "Target"},
		pinned: pinned, key: targetKey,
	}
	messages := []map[string]any{}
	for _, m := range v["messages"].([]any) {
		messages = append(messages, m.(map[string]any))
	}
	return d, view, &requesterScript{scriptTransport{t: t, messages: messages}}
}

func checkRequesterFrames(t *testing.T, vectors map[string]any, cipher *frameCipher) {
	t.Helper()
	frames := section(vectors, "frames")
	for _, item := range frames["requester_to_target"].([]any) {
		f := item.(map[string]any)
		body, err := cipher.send.seal(hexField(t, f, "header"), hexField(t, f, "plaintext"))
		if err != nil || !bytes.Equal(body, hexField(t, f, "body")) {
			t.Fatalf("requester frame mismatch: %v", err)
		}
	}
	for _, item := range frames["target_to_requester"].([]any) {
		f := item.(map[string]any)
		plaintext, err := cipher.recv.open(hexField(t, f, "header"), hexField(t, f, "body"))
		if err != nil || !bytes.Equal(plaintext, hexField(t, f, "plaintext")) {
			t.Fatalf("target frame did not open: %v", err)
		}
	}
}

func TestRequesterHandshakeFullPinVector(t *testing.T) {
	vectors := loadVectors(t)
	v := section(vectors, "handshake_full_pin")
	prompt := &fixedPrompt{pin: v["pin"].(string)}
	d, view, transport := vectorDialer(t, v, prompt)
	secured, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view)
	if err != nil {
		t.Fatal(err)
	}
	if transport.index != len(transport.messages) || secured.auth != "pin" || len(prompt.asked) != 1 {
		t.Fatalf("handshake incomplete: %+v %v", secured, prompt.asked)
	}
	if !bytes.Equal(secured.grantSecret, hexField(t, v, "grant_secret")) {
		t.Fatal("grant secret mismatch")
	}
	checkRequesterFrames(t, vectors, secured.cipher)
	peer, _ := d.Store.Peer(view.info.DeviceID)
	if !peer.PinSeen || !peer.Confirmed {
		t.Fatalf("pin handshake must mark the target: %+v", peer)
	}
	if d.Store.pinAttemptsExhausted(view.info.DeviceID, d.clock()) {
		t.Fatal("exhausted after one good proof")
	}
	_ = d.Store.updateResume(func(file *resumeFile) error {
		if len(file.Failures[view.info.DeviceID]) != 0 {
			t.Fatalf("a proven PIN must not stay counted: %+v", file.Failures)
		}
		return nil
	})
}

func TestRequesterRefusesDowngradeAfterPin(t *testing.T) {
	v := section(loadVectors(t), "handshake_approval")
	prompt := &fixedPrompt{confirm: false}
	d, view, transport := vectorDialer(t, v, prompt)
	view.pinned.PinSeen = true
	if _, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view); err == nil ||
		err.(*Error).Code != CodePinRequired {
		t.Fatalf("a target that had a PIN must not drop to approval silently: %v", err)
	}
	d, view, transport = vectorDialer(t, v, &fixedPrompt{confirm: true})
	view.pinRequired = true
	if _, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view); err == nil ||
		err.(*Error).Code != CodePinRequired {
		t.Fatalf("a signed pin_required advert must refuse approval: %v", err)
	}
}

func TestRequesterHandshakeApprovalVector(t *testing.T) {
	vectors := loadVectors(t)
	v := section(vectors, "handshake_approval")
	d, view, transport := vectorDialer(t, v, &fixedPrompt{confirm: false})
	if _, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view); err == nil ||
		err.(*Error).Code != CodeUnverifiedDeclined {
		t.Fatalf("an unconfirmed first contact needs a person's yes: %v", err)
	}
	prompt := &fixedPrompt{confirm: true}
	d, view, transport = vectorDialer(t, v, prompt)
	secured, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view)
	if err != nil {
		t.Fatal(err)
	}
	if secured.auth != "approval" || transport.index != len(transport.messages) || prompt.waitings != 1 {
		t.Fatalf("approval handshake: %+v", secured)
	}
	if secured.cipher.send.next != 2 || secured.cipher.recv.next != 3 {
		t.Fatalf("seq after handshake: %d %d", secured.cipher.send.next, secured.cipher.recv.next)
	}
	if peer, _ := d.Store.Peer(view.info.DeviceID); !peer.Confirmed || peer.PinSeen {
		t.Fatalf("confirmation not kept: %+v", peer)
	}
}

func TestRequesterHandshakeResumeVector(t *testing.T) {
	vectors := loadVectors(t)
	v := section(vectors, "handshake_resume")
	d, view, transport := vectorDialer(t, v, nil)
	now := d.clock()
	if err := d.Store.updateResume(func(file *resumeFile) error {
		file.Grants[view.info.DeviceID] = &resumeGrant{
			GrantID: v["grant_id"].(string), Secret: B64u(hexField(t, v, "grant_secret")),
			ExpiresAt: Timestamp(now.Add(time.Hour)), IdleTTL: 1800, LastUsed: Timestamp(now.Add(-29 * time.Minute)),
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	secured, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view)
	if err != nil {
		t.Fatal(err)
	}
	if secured.auth != "resume" || secured.grantSecret != nil || transport.index != len(transport.messages) {
		t.Fatalf("resume handshake: %+v", secured)
	}
	if secured.cipher.send.next != 2 || secured.cipher.recv.next != 2 {
		t.Fatalf("seq after handshake: %d %d", secured.cipher.send.next, secured.cipher.recv.next)
	}
}

func TestRequesterPinCancelAndLimit(t *testing.T) {
	v := section(loadVectors(t), "handshake_full_pin")
	d, view, transport := vectorDialer(t, v, &fixedPrompt{})
	if _, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view); err == nil ||
		err.(*Error).Code != CodePinCancelled {
		t.Fatalf("no PIN typed must cancel: %v", err)
	}
	prompt := &fixedPrompt{pin: v["pin"].(string)}
	d, view, transport = vectorDialer(t, v, prompt)
	for i := 0; i < requesterPinFailures; i++ {
		if _, err := d.Store.beginPinProof(view.info.DeviceID, d.clock()); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := d.Store.beginPinProof(view.info.DeviceID, d.clock()); err == nil {
		t.Fatal("a sixth proof within 15 minutes must not start")
	}
	if _, err := d.handshake(context.Background(), transport, v["link_id"].(string), "", view); err == nil ||
		err.(*Error).Code != CodePinAttemptsExhausted || len(prompt.asked) != 0 {
		t.Fatalf("five failed proofs in 15 minutes stop asking: %v %v", err, prompt.asked)
	}
	later := d.clock().Add(requesterPinWindow)
	d.now = func() time.Time { return later }
	if d.Store.pinAttemptsExhausted(view.info.DeviceID, later) {
		t.Fatal("failures older than the window must not count")
	}
}

func TestStoredGrantHonoursIdleAndExpiry(t *testing.T) {
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), NewUUID(), NewUUID())
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	device := NewUUID()
	put := func(lastUsed, expires time.Time) {
		_ = store.updateResume(func(file *resumeFile) error {
			file.Grants[device] = &resumeGrant{
				InstanceID: "i", GrantID: B64u(randomBytes(16)), Secret: B64u(randomBytes(32)),
				ExpiresAt: Timestamp(expires), IdleTTL: 1800, LastUsed: Timestamp(lastUsed),
			}
			return nil
		})
	}
	put(now.Add(-10*time.Minute), now.Add(time.Hour))
	if g, _ := store.liveGrant(device, "i", now); g == nil {
		t.Fatal("a fresh grant must be usable")
	}
	if g, _ := store.liveGrant(device, "other", now); g != nil {
		t.Fatal("a grant of another target instance must not be used")
	}
	put(now.Add(-31*time.Minute), now.Add(time.Hour))
	if g, _ := store.liveGrant(device, "i", now); g != nil {
		t.Fatal("an idle grant must not be used")
	}
	put(now.Add(-time.Minute), now.Add(-time.Second))
	if g, _ := store.liveGrant(device, "i", now); g != nil {
		t.Fatal("an expired grant must not be used")
	}
	_ = store.updateResume(func(file *resumeFile) error {
		if file.Grants[device] != nil {
			t.Fatal("an unusable grant is dropped")
		}
		return nil
	})
	if err := os.WriteFile(filepath.Join(store.Dir, "resume.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !store.pinAttemptsExhausted(device, now) {
		t.Fatal("an unreadable store must count as exhausted")
	}
}
