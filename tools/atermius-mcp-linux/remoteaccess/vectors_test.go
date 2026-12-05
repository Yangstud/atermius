package remoteaccess

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func loadVectors(t *testing.T) map[string]any {
	t.Helper()
	_, file, _, _ := runtime.Caller(0)
	path := filepath.Join(filepath.Dir(file), "..", "..", "..", "protocol", "test-vectors", "remote-access-v1.json")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var vectors map[string]any
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if err := decoder.Decode(&vectors); err != nil {
		t.Fatal(err)
	}
	return vectors
}

func section(v map[string]any, name string) map[string]any { return v[name].(map[string]any) }

func hexField(t *testing.T, m map[string]any, key string) []byte {
	t.Helper()
	b, err := hex.DecodeString(m[key].(string))
	if err != nil {
		t.Fatalf("%s: %v", key, err)
	}
	return b
}

func TestAdvertVector(t *testing.T) {
	v := section(loadVectors(t), "advert")
	seed := hexField(t, v, "seed")
	signer := ed25519.NewKeyFromSeed(seed)
	if B64u(signer.Public().(ed25519.PublicKey)) != v["public_key"] {
		t.Fatalf("public key mismatch")
	}
	advert := v["advert"].(map[string]any)
	body, err := JCS(advert)
	if err != nil {
		t.Fatal(err)
	}
	if string(body) != v["jcs"] {
		t.Fatalf("JCS mismatch:\n%s\n%s", body, v["jcs"])
	}
	signature, err := SignAdvert(signer, advert)
	if err != nil {
		t.Fatal(err)
	}
	if signature != v["signature"] {
		t.Fatalf("signature mismatch")
	}
}

func TestSRPVector(t *testing.T) {
	v := section(loadVectors(t), "srp")
	identity := srpIdentity(v["account_id"].(string), v["target_device_id"].(string))
	if string(identity) != v["I"] {
		t.Fatalf("I mismatch: %s", identity)
	}
	ops, _ := v["argon_ops"].(json.Number).Int64()
	mem, _ := v["argon_mem"].(json.Number).Int64()
	password, err := stretchPIN(v["pin"].(string), hexField(t, v, "argon_salt"), ops, mem)
	if err != nil {
		t.Fatal(err)
	}
	if string(password) != v["P"] {
		t.Fatalf("P mismatch")
	}
	num := func(key string) *big.Int { return new(big.Int).SetBytes(hexField(t, v, key)) }
	check := func(name string, got *big.Int, want string) {
		t.Helper()
		if got.Cmp(num(want)) != 0 {
			t.Fatalf("%s mismatch", name)
		}
	}
	x := srpX(hexField(t, v, "srp_salt"), identity, password)
	check("x", x, "x")
	verifier := srpVerifier(x)
	check("v", verifier, "v")
	check("k", srpK, "k")
	a, b := srpPrivateValue(hexField(t, v, "a")), srpPrivateValue(hexField(t, v, "b"))
	publicA, publicB := srpPublicA(a), srpPublicB(verifier, b)
	check("A", publicA, "A")
	check("B", publicB, "B")
	u := srpU(publicA, publicB)
	check("u", u, "u")
	sTarget := srpTargetS(publicA, verifier, u, b)
	check("S target", sTarget, "S")
	check("S requester", srpRequesterS(publicB, x, a, u), "S")
	m1 := srpM1(publicA, publicB, sTarget)
	if !bytes.Equal(m1, hexField(t, v, "M1")) {
		t.Fatalf("M1 mismatch")
	}
	if !bytes.Equal(srpM2(publicA, m1, sTarget), hexField(t, v, "M2")) {
		t.Fatalf("M2 mismatch")
	}
	if !bytes.Equal(srpSessionKey(sTarget), hexField(t, v, "K_srp")) {
		t.Fatalf("K_srp mismatch")
	}
}

type fixedEntropy struct{ eph, nonceValue, srp []byte }

func (f fixedEntropy) ephemeralSecret() []byte { return append([]byte(nil), f.eph...) }
func (f fixedEntropy) nonce() []byte           { return append([]byte(nil), f.nonceValue...) }
func (f fixedEntropy) srpPrivate() []byte      { return append([]byte(nil), f.srp...) }

// scriptTransport replays the requester's messages and checks the
// target's against the vector.
type scriptTransport struct {
	t        *testing.T
	messages []map[string]any
	index    int
	sent     uint64
	received uint64
	rejects  []string
}

func (s *scriptTransport) next(from string) map[string]any {
	for s.index < len(s.messages) {
		m := s.messages[s.index]
		if m["from"] == from {
			return m
		}
		return nil
	}
	return nil
}

func (s *scriptTransport) sendHello(body []byte) error {
	if bytes.Contains(body, []byte(`"msg":"reject"`)) {
		s.rejects = append(s.rejects, string(body))
		return nil
	}
	m := s.next("target")
	if m == nil {
		s.t.Fatalf("unexpected target message %s", body)
	}
	if string(body) != m["text"] {
		s.t.Fatalf("target %s mismatch:\n got %s\nwant %s", m["msg"], body, m["text"])
	}
	s.index++
	s.sent++
	return nil
}

func (s *scriptTransport) receiveHello(time.Time) ([]byte, error) {
	m := s.next("requester")
	if m == nil {
		return nil, errHelloTimeout
	}
	s.index++
	s.received++
	return []byte(m["text"].(string)), nil
}

func (s *scriptTransport) helloCounts() (uint64, uint64) { return s.sent, s.received }

type fixedGate struct {
	state    string
	approved bool
}

func (g *fixedGate) decision(string) string                 { return g.state }
func (g *fixedGate) remember(AccountDevice, string, string) {}
func (g *fixedGate) approve(context.Context, AccountDevice, string, string) (bool, error) {
	return g.approved, nil
}

func vectorHandshake(t *testing.T, v map[string]any, gate requesterGate) (*targetHandshake, *scriptTransport) {
	t.Helper()
	requester := v["requester"].(map[string]any)
	target := v["target"].(map[string]any)
	now, ok := ParseTimestamp(v["time"].(string))
	if !ok {
		t.Fatal("time")
	}
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), v["account_id"].(string), target["device_id"].(string))
	if err != nil {
		t.Fatal(err)
	}
	var srp []byte
	if _, ok := v["srp_b"]; ok {
		srp = hexField(t, v, "srp_b")
	}
	messages := []map[string]any{}
	for _, m := range v["messages"].([]any) {
		messages = append(messages, m.(map[string]any))
	}
	h := &targetHandshake{
		store: store, signer: ed25519.NewKeyFromSeed(hexField(t, target, "seed")),
		accountID: v["account_id"].(string), deviceID: target["device_id"].(string),
		instanceID: "AAAAAAAAAAAAAAAAAAAAAA", grants: newGrantBook(func() time.Time { return now }),
		now:     func() time.Time { return now },
		entropy: fixedEntropy{eph: hexField(t, target, "eph_secret"), nonceValue: hexField(t, target, "nonce"), srp: srp},
		directory: func(context.Context) ([]AccountDevice, error) {
			return []AccountDevice{{
				DeviceID: requester["device_id"].(string), SigningKey: requester["public_key"].(string),
				Platform: requester["platform"].(string), Name: "Requester", Active: true,
			}}, nil
		},
		gate:  gate,
		epoch: func() int64 { return 0 },
		logf:  func(string, ...any) {},
	}
	return h, &scriptTransport{t: t, messages: messages}
}

func checkFrames(t *testing.T, vectors map[string]any, link *securedLink) {
	t.Helper()
	frames := section(vectors, "frames")
	for _, item := range frames["requester_to_target"].([]any) {
		f := item.(map[string]any)
		plaintext, err := link.cipher.recv.open(hexField(t, f, "header"), hexField(t, f, "body"))
		if err != nil || !bytes.Equal(plaintext, hexField(t, f, "plaintext")) {
			t.Fatalf("requester frame did not open: %v", err)
		}
	}
	replay := frames["replayed_seq"].(map[string]any)
	if _, err := link.cipher.recv.open(hexField(t, replay, "header"), hexField(t, replay, "body")); err == nil {
		t.Fatal("replayed frame accepted")
	}
	for _, item := range frames["target_to_requester"].([]any) {
		f := item.(map[string]any)
		body, err := link.cipher.send.seal(hexField(t, f, "header"), hexField(t, f, "plaintext"))
		if err != nil || !bytes.Equal(body, hexField(t, f, "body")) {
			t.Fatalf("target frame mismatch: %v", err)
		}
	}
}

func setVectorPin(t *testing.T, store *Store, v map[string]any) {
	t.Helper()
	srpV := section(loadVectors(t), "srp")
	ct, nonce, err := store.sealVerifier(srpPad(new(big.Int).SetBytes(hexField(t, srpV, "v")), srpPadLength))
	if err != nil {
		t.Fatal(err)
	}
	ops, _ := v["argon_ops"].(json.Number).Int64()
	mem, _ := v["argon_mem"].(json.Number).Int64()
	if err := store.writePin(&pinRecord{
		V: 1, DeviceID: store.DeviceID, Enabled: true, Generation: 1,
		SrpSalt: B64u(hexField(t, v, "srp_salt")), VerifierCt: ct, VerifierNonce: nonce,
		ArgonSalt: B64u(hexField(t, v, "argon_salt")), Ops: ops, Mem: mem,
	}); err != nil {
		t.Fatal(err)
	}
}

func TestTargetHandshakeFullPinVector(t *testing.T) {
	vectors := loadVectors(t)
	v := section(vectors, "handshake_full_pin")
	h, transport := vectorHandshake(t, v, &fixedGate{state: RequesterKnown})
	setVectorPin(t, h.store, v)
	link, err := h.run(context.Background(), transport, v["link_id"].(string), v["requester"].(map[string]any)["device_id"].(string))
	if err != nil {
		t.Fatal(err)
	}
	if transport.index != len(transport.messages) || link.auth != "pin" || link.tier != tierStrong || !link.pinVerified {
		t.Fatalf("handshake incomplete: %+v", link)
	}
	if link.cipher.recv.next != 3 || link.cipher.send.next != 3 {
		t.Fatalf("seq after handshake: %d %d", link.cipher.recv.next, link.cipher.send.next)
	}
	checkFrames(t, vectors, link)
	status, _ := h.store.PinStatus(time.Now())
	if status.Failures != 0 || status.State != PinOn {
		t.Fatalf("pin status after success: %+v", status)
	}
	grant := h.grants.grants[link.grantID]
	if grant == nil || !bytes.Equal(grant.secret, hexField(t, v, "grant_secret")) {
		t.Fatal("grant secret mismatch")
	}
}

func TestTargetHandshakeApprovalVector(t *testing.T) {
	v := section(loadVectors(t), "handshake_approval")
	h, transport := vectorHandshake(t, v, &fixedGate{state: RequesterKnown, approved: true})
	link, err := h.run(context.Background(), transport, v["link_id"].(string), v["requester"].(map[string]any)["device_id"].(string))
	if err != nil {
		t.Fatal(err)
	}
	if link.auth != "approval" || transport.index != len(transport.messages) {
		t.Fatalf("approval handshake: %+v", link)
	}
	if !bytes.Equal(h.grants.grants[link.grantID].secret, hexField(t, v, "grant_secret")) {
		t.Fatal("grant secret mismatch")
	}
}

func TestTargetHandshakeDeniedApproval(t *testing.T) {
	v := section(loadVectors(t), "handshake_approval")
	h, transport := vectorHandshake(t, v, &fixedGate{state: RequesterKnown, approved: false})
	transport.messages = transport.messages[:2]
	_, err := h.run(context.Background(), transport, v["link_id"].(string), v["requester"].(map[string]any)["device_id"].(string))
	var remote *Error
	if !errors.As(err, &remote) || remote.Code != CodePeerDenied {
		t.Fatalf("expected PEER_DENIED, got %v", err)
	}
}

func TestTargetHandshakeResumeVector(t *testing.T) {
	v := section(loadVectors(t), "handshake_resume")
	h, transport := vectorHandshake(t, v, &fixedGate{state: RequesterKnown})
	requester := v["requester"].(map[string]any)["device_id"].(string)
	now := h.now()
	h.grants.grants[v["grant_id"].(string)] = &grant{
		id: v["grant_id"].(string), requester: requester, tier: tierStrong, resumable: true,
		secret: hexField(t, v, "grant_secret"), issuedAt: now, expiresAt: now.Add(time.Hour), idle: grantIdleTTL, lastUsed: now,
	}
	link, err := h.run(context.Background(), transport, v["link_id"].(string), requester)
	if err != nil {
		t.Fatal(err)
	}
	if link.auth != "resume" || transport.index != len(transport.messages) {
		t.Fatalf("resume handshake: %+v", link)
	}
}

func TestResumeUnknownGrant(t *testing.T) {
	v := section(loadVectors(t), "handshake_resume")
	h, transport := vectorHandshake(t, v, &fixedGate{state: RequesterKnown})
	transport.messages = transport.messages[:1]
	_, err := h.run(context.Background(), transport, v["link_id"].(string), v["requester"].(map[string]any)["device_id"].(string))
	var remote *Error
	if !errors.As(err, &remote) || remote.Code != CodeGrantUnknown {
		t.Fatalf("expected GRANT_UNKNOWN, got %v", err)
	}
}

func TestDeniedRequesterIsRefused(t *testing.T) {
	v := section(loadVectors(t), "handshake_approval")
	h, transport := vectorHandshake(t, v, &fixedGate{state: RequesterDenied})
	transport.messages = transport.messages[:1]
	_, err := h.run(context.Background(), transport, v["link_id"].(string), v["requester"].(map[string]any)["device_id"].(string))
	var remote *Error
	if !errors.As(err, &remote) || remote.Code != CodePeerDenied {
		t.Fatalf("expected PEER_DENIED, got %v", err)
	}
}

func TestHelloForAnotherPeerIsRefused(t *testing.T) {
	v := section(loadVectors(t), "handshake_approval")
	h, transport := vectorHandshake(t, v, &fixedGate{state: RequesterAllowed})
	transport.messages = transport.messages[:1]
	_, err := h.run(context.Background(), transport, v["link_id"].(string), NewUUID())
	var remote *Error
	if !errors.As(err, &remote) || remote.Code != CodePeerUnknown {
		t.Fatalf("expected PEER_UNKNOWN, got %v", err)
	}
}

func TestTamperedFrameFails(t *testing.T) {
	vectors := loadVectors(t)
	v := section(vectors, "handshake_full_pin")
	frames := section(vectors, "frames")
	half := newAEADHalf(hexField(t, v, "link_salt"), hexField(t, v, "k_r2t"), hexField(t, v, "iv_r2t"), 3)
	tampered := frames["tampered_tag"].(map[string]any)
	if _, err := half.open(hexField(t, tampered, "header"), hexField(t, tampered, "body")); err == nil {
		t.Fatal("tampered frame accepted")
	}
	// A failed half stays failed.
	first := frames["requester_to_target"].([]any)[0].(map[string]any)
	if _, err := half.open(hexField(t, first, "header"), hexField(t, first, "body")); err == nil {
		t.Fatal("cipher not poisoned after failure")
	}
}

func TestKeyScheduleVector(t *testing.T) {
	v := section(loadVectors(t), "handshake_full_pin")
	keys := deriveLinkKeys(hexField(t, v, "ikm"), hexField(t, v, "th_h"), hexField(t, v, "link_salt"))
	for name, got := range map[string][]byte{
		"ms": keys.ms, "fk_r": keys.fkR, "fk_t": keys.fkT, "k_r2t": keys.kR2T, "iv_r2t": keys.ivR2T,
		"k_t2r": keys.kT2R, "iv_t2r": keys.ivT2R, "grant_secret": keys.grantSecret,
	} {
		if !bytes.Equal(got, hexField(t, v, name)) {
			t.Fatalf("%s mismatch", name)
		}
	}
	if !bytes.Equal(hmacSHA256(keys.fkR, hexField(t, v, "th_h")), hexField(t, v, "mac_r")) {
		t.Fatal("mac_r mismatch")
	}
}
