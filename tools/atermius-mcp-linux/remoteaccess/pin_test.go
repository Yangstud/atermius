package remoteaccess

import (
	"errors"
	"math/big"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestPinLockoutSchedule(t *testing.T) {
	vectors := loadVectors(t)
	v := section(vectors, "handshake_full_pin")
	srp := section(vectors, "srp")
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), v["account_id"].(string), srp["target_device_id"].(string))
	if err != nil {
		t.Fatal(err)
	}
	setVectorPin(t, store, v)
	b := srpPrivateValue(hexField(t, srp, "b"))
	publicB := hexField(t, srp, "B")
	publicA := hexField(t, srp, "A")
	wrong := make([]byte, 32)
	now := time.Date(2026, 12, 5, 10, 0, 0, 0, time.UTC)
	for attempt := 1; attempt <= 4; attempt++ {
		result, err := store.checkPinProof(now, 1, b, publicB, publicA, wrong)
		if err != nil {
			t.Fatal(err)
		}
		if result.rejection == nil || result.rejection.Code != CodePinInvalid || *result.rejection.AttemptsLeft != 5-attempt {
			t.Fatalf("attempt %d: %+v", attempt, result.rejection)
		}
	}
	result, _ := store.checkPinProof(now, 1, b, publicB, publicA, wrong)
	if result.rejection.Code != CodePinLocked || result.rejection.RetryAfter != 30*time.Second {
		t.Fatalf("5th failure: %+v", result.rejection)
	}
	// While locked, a proof is refused without being counted.
	result, _ = store.checkPinProof(now.Add(10*time.Second), 1, b, publicB, publicA, hexField(t, srp, "M1"))
	if result.rejection.Code != CodePinLocked {
		t.Fatalf("locked proof: %+v", result.rejection)
	}
	status, _ := store.PinStatus(now.Add(10 * time.Second))
	if status.State != PinLockedTemp || status.Failures != 5 {
		t.Fatalf("status: %+v", status)
	}
	now = now.Add(31 * time.Second)
	result, _ = store.checkPinProof(now, 1, b, publicB, publicA, wrong)
	if result.rejection.Code != CodePinLocked || result.rejection.RetryAfter != 60*time.Second {
		t.Fatalf("6th failure: %+v", result.rejection)
	}
	// The right PIN after the lock clears the counter.
	now = now.Add(61 * time.Second)
	result, _ = store.checkPinProof(now, 1, b, publicB, publicA, hexField(t, srp, "M1"))
	if result.rejection != nil || result.m2 == nil {
		t.Fatalf("correct proof: %+v", result.rejection)
	}
	status, _ = store.PinStatus(now)
	if status.State != PinOn || status.Failures != 0 {
		t.Fatalf("status after success: %+v", status)
	}
	// A stale generation is PIN_CHANGED and not counted.
	result, _ = store.checkPinProof(now, 7, b, publicB, publicA, wrong)
	if result.rejection.Code != CodePinChanged {
		t.Fatalf("stale generation: %+v", result.rejection)
	}
	// Twenty consecutive failures hard-lock.
	for i := 0; i < 20; i++ {
		now = now.Add(2 * time.Hour)
		result, _ = store.checkPinProof(now, 1, b, publicB, publicA, wrong)
	}
	if result.rejection.Code != CodePinHardLocked {
		t.Fatalf("expected hard lock, got %+v", result.rejection)
	}
	status, _ = store.PinStatus(now.Add(10 * time.Hour))
	if status.State != PinHardLock {
		t.Fatalf("status: %+v", status)
	}
}

func TestSetVerifyDisablePin(t *testing.T) {
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), NewUUID(), NewUUID())
	if err != nil {
		t.Fatal(err)
	}
	if err := store.SetPin("aaaaaa"); err != ErrPinAllIdentical {
		t.Fatalf("all identical: %v", err)
	}
	if err := store.SetPin("12345"); err != ErrPinTooShort {
		t.Fatalf("short: %v", err)
	}
	for _, weak := range []string{"246810", "135792468", "abc123x"} {
		if err := store.SetPin(weak); err != ErrPinWeakForHeadless {
			t.Fatalf("%q must be too weak for the headless device: %v", weak, err)
		}
	}
	if err := store.SetPin("e\u0301" + strings.Repeat("\u0301", 30)); err != ErrPinCombining {
		t.Fatalf("31 combining marks: %v", err)
	}
	if _, err := ValidateTargetPIN("abcd123x"); err != nil {
		t.Fatalf("8 characters with a non-digit: %v", err)
	}
	if err := store.SetPin("２４６８１０１３５７"); err != nil { // NFKC: fullwidth digits, 10 of them
		t.Fatal(err)
	}
	ok, err := store.VerifyPin("2468101357", time.Now())
	if err != nil || !ok {
		t.Fatalf("verify normalized PIN: %v %v", ok, err)
	}
	ok, _ = store.VerifyPin("2468101358", time.Now())
	if ok {
		t.Fatal("wrong PIN verified")
	}
	status, _ := store.PinStatus(time.Now())
	if status.State != PinOn || status.Failures != 1 || status.Generation != 1 {
		t.Fatalf("status: %+v", status)
	}
	for _, name := range []string{"pin.json", "pin.key"} {
		info, err := os.Stat(filepath.Join(store.Dir, name))
		if err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("%s mode: %v %v", name, info.Mode(), err)
		}
	}
	// A replaced key makes the verifier unreadable: hard-locked, not off.
	if err := store.writeFile("pin.key", []byte(B64u(randomBytes(32)))); err != nil {
		t.Fatal(err)
	}
	status, _ = store.PinStatus(time.Now())
	if status.State != PinHardLock {
		t.Fatalf("replaced key: %+v", status)
	}
	if err := store.DisablePin(); err != nil {
		t.Fatal(err)
	}
	status, _ = store.PinStatus(time.Now())
	if status.State != PinOff || status.Generation != 2 {
		t.Fatalf("disabled: %+v", status)
	}
	data, _ := os.ReadFile(filepath.Join(store.Dir, "pin.json"))
	if len(data) == 0 || containsAny(string(data), "2468101357", "verifier\": \"") {
		t.Fatalf("pin.json after disable: %s", data)
	}
	_ = big.NewInt
}

func containsAny(s string, values ...string) bool {
	for _, v := range values {
		if len(v) > 0 && len(s) >= len(v) {
			for i := 0; i+len(v) <= len(s); i++ {
				if s[i:i+len(v)] == v {
					return true
				}
			}
		}
	}
	return false
}

func TestEgressFloor(t *testing.T) {
	forbidden := []string{
		"0.0.0.0", "0.1.2.3", "224.0.0.1", "239.255.255.255", "255.255.255.255", "169.254.169.254",
		"100.100.100.200", "::", "ff02::1", "fd00:ec2::254", "::ffff:169.254.169.254", "::ffff:0:169.254.169.254",
		"64:ff9b::a9fe:a9fe", "::169.254.169.254", "::ffff:0.0.0.0",
	}
	for _, text := range forbidden {
		if !EgressAddressForbidden(netip.MustParseAddr(text)) {
			t.Errorf("%s should be forbidden", text)
		}
		if !egressLiteralForbidden(text) {
			t.Errorf("literal %s should be forbidden", text)
		}
	}
	allowed := []string{"127.0.0.1", "::1", "10.0.0.5", "192.168.1.1", "169.254.1.1", "fe80::1", "2001:db8::1", "::ffff:10.0.0.1", "8.8.8.8"}
	for _, text := range allowed {
		if EgressAddressForbidden(netip.MustParseAddr(text)) {
			t.Errorf("%s should be allowed", text)
		}
	}
	if !egressLiteralForbidden("[::ffff:169.254.169.254]") || egressLiteralForbidden("metadata.example") {
		t.Error("bracketed literal or name handling")
	}
	cases := map[string]string{
		`{"kind":"egress.tcp","host":"169.254.169.254","port":80,"protocol":"tcp","window":65536}`: CodeTargetForbidden,
		`{"kind":"egress.tcp","host":"example.com","port":0,"protocol":"ssh","window":65536}`:      CodeTargetForbidden,
		`{"kind":"egress.tcp","host":"a b","port":22,"protocol":"ssh","window":65536}`:             CodeProtocolError,
		`{"kind":"egress.tcp","host":"user@h","port":22,"protocol":"ssh","window":65536}`:          CodeProtocolError,
		`{"kind":"egress.tcp","host":"h","port":22,"protocol":"ftp","window":65536}`:               CodeProtocolError,
		`{"kind":"egress.tcp","host":"h","port":70000,"protocol":"ssh","window":65536}`:            CodeProtocolError,
		`{"kind":"egress.tcp","host":"h","port":"22","protocol":"ssh","window":65536}`:             CodeProtocolError,
	}
	for body, code := range cases {
		params, err := decodeJSONObject([]byte(body))
		if err != nil {
			t.Fatal(err)
		}
		if _, rejection := parseEgressTarget(params); rejection == nil || rejection.Code != code {
			t.Errorf("%s: got %v want %s", body, rejection, code)
		}
	}
}

func TestForeignOrDamagedPinRecordIsHardLocked(t *testing.T) {
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), NewUUID(), NewUUID())
	if err != nil {
		t.Fatal(err)
	}
	for _, record := range []*pinRecord{
		{V: 1, DeviceID: NewUUID(), Enabled: false, Generation: 4},
		{V: 2, DeviceID: store.DeviceID},
		{V: 1, DeviceID: store.DeviceID, Enabled: false, LockedUntil: "soon"},
	} {
		if err := store.writePin(record); err != nil {
			t.Fatal(err)
		}
		status, err := store.PinStatus(time.Now())
		if err != nil || status.State != PinHardLock {
			t.Fatalf("%+v must read as hard-locked: %+v %v", record, status, err)
		}
	}
	// Unreadable JSON: reset still works and moves the generation on.
	if err := store.writeFile("pin.json", []byte("{")); err != nil {
		t.Fatal(err)
	}
	if _, err := store.PinStatus(time.Now()); err == nil {
		t.Fatal("broken pin.json must be an error")
	}
	if err := store.DisablePin(); err != nil {
		t.Fatal(err)
	}
	if status, err := store.PinStatus(time.Now()); err != nil || status.State != PinOff || status.Generation < 5 {
		t.Fatalf("after reset: %+v %v", status, err)
	}
}

func TestForeignSettingsFailClosed(t *testing.T) {
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), NewUUID(), NewUUID())
	if err != nil {
		t.Fatal(err)
	}
	if err := store.writeJSON("settings.json", &Settings{V: 1, DeviceID: NewUUID(), RemoteAccess: false}); err != nil {
		t.Fatal(err)
	}
	if _, err := store.ReadSettings(); !errors.Is(err, ErrForeignSettings) {
		t.Fatalf("foreign settings: %v", err)
	}
	if _, err := store.UpdateSettings(func(*Settings) error { return nil }); err == nil {
		t.Fatal("foreign settings must not be overwritten with defaults")
	}
	gate := &storeGate{store: store, now: time.Now}
	if gate.decision(NewUUID(), "") != RequesterDenied {
		t.Fatal("unreadable decisions allow nobody")
	}
}

func TestAllowIsBoundToTheKey(t *testing.T) {
	store, err := OpenStore(filepath.Join(t.TempDir(), "ra"), NewUUID(), NewUUID())
	if err != nil {
		t.Fatal(err)
	}
	device := NewUUID()
	key, other := B64u(randomBytes(32)), B64u(randomBytes(32))
	if _, err := store.Decide(device, true, "Laptop", "linux", "", time.Now()); err == nil {
		t.Fatal("allow without a key")
	}
	if _, err := store.Decide(device, true, "Laptop", "linux", key, time.Now()); err != nil {
		t.Fatal(err)
	}
	gate := &storeGate{store: store, now: time.Now}
	if got := gate.decision(device, key); got != RequesterAllowed {
		t.Fatalf("same key: %s", got)
	}
	if got := gate.decision(device, other); got != decisionKeyChanged {
		t.Fatalf("another key: %s", got)
	}
	// A later handshake does not rewrite the decision's key.
	gate.remember(AccountDevice{DeviceID: device, Name: "Laptop\x1b[2J"}, "linux", other)
	settings, _ := store.ReadSettings()
	record := settings.Requesters[device]
	if record.Key != key || record.Name != "Laptop[2J" {
		t.Fatalf("record after remember: %+v", record)
	}
}
