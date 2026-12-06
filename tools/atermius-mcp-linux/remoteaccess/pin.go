package remoteaccess

import (
	"errors"
	"math/big"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
)

// The device PIN (design §7.10, §7.11): pin.json holds the SRP verifier
// sealed with pin.key, the generation and the lockout counters. Every
// operation re-reads the record under the store lock; the verifier is
// opened only for the computation that needs it.

type pinRecord struct {
	V             int      `json:"v"`
	DeviceID      string   `json:"device_id"`
	Enabled       bool     `json:"enabled"`
	Generation    int64    `json:"generation"`
	SrpSalt       string   `json:"srp_salt,omitempty"`
	VerifierCt    string   `json:"verifier_ct,omitempty"`
	VerifierNonce string   `json:"verifier_nonce,omitempty"`
	ArgonSalt     string   `json:"argon_salt,omitempty"`
	Ops           int64    `json:"ops,omitempty"`
	Mem           int64    `json:"mem,omitempty"`
	Failures      int      `json:"failures"`
	FailureTimes  []string `json:"failure_times,omitempty"`
	LockedUntil   string   `json:"locked_until,omitempty"`
	HardLocked    bool     `json:"hard_locked"`
}

// Lockout schedule (design §7.11).
const (
	pinFreeAttempts       = 5
	pinBaseDelay          = 30 * time.Second
	pinMaxDelay           = 60 * time.Minute
	pinHardConsecutive    = 20
	pinHardWindowFailures = 50
	pinFailureWindow      = 24 * time.Hour
)

// PinState is the state the CLI and the advert report.
type PinState string

const (
	PinOff        PinState = "off"
	PinOn         PinState = "on"
	PinLockedTemp PinState = "locked"
	PinHardLock   PinState = "hard_locked"
)

// PinStatus summarizes pin.json.
type PinStatus struct {
	State       PinState
	Generation  int64
	Failures    int
	LockedUntil time.Time
}

// Enabled reports whether the PIN protects new handshakes.
func (p PinStatus) Enabled() bool { return p.State != PinOff }

func (s *Store) readPin() (*pinRecord, error) {
	record := &pinRecord{}
	found, err := s.readJSON("pin.json", record)
	if err != nil {
		return nil, err
	}
	if !found {
		return &pinRecord{V: 1, DeviceID: s.DeviceID}, nil
	}
	_, lockParses := ParseTimestamp(record.LockedUntil)
	if record.V != 1 || record.DeviceID != s.DeviceID || (record.LockedUntil != "" && !lockParses) ||
		record.Generation < 0 || record.Failures < 0 {
		// Restored from another device or damaged: hard-locked until
		// `pin reset`, never "no PIN" (design §7.11). The new generation
		// starts above whatever the record claimed.
		return &pinRecord{V: 1, DeviceID: s.DeviceID, Enabled: true, HardLocked: true,
			Generation: max(record.Generation, 0)}, nil
	}
	return record, nil
}

func (s *Store) writePin(record *pinRecord) error { return s.writeJSON("pin.json", record) }

func (s *Store) pinKey(create bool) ([]byte, error) {
	data, err := s.readFile("pin.key", 128)
	if err != nil {
		return nil, err
	}
	if data != nil {
		key, ok := DecodeB64u(string(data), 32)
		if !ok {
			return nil, errors.New("pin.key is corrupt")
		}
		return key, nil
	}
	if !create {
		return nil, nil
	}
	key := randomBytes(32)
	if err := s.writeFile("pin.key", []byte(B64u(key))); err != nil {
		return nil, err
	}
	return key, nil
}

func (s *Store) pinAAD() []byte { return append([]byte("atermius-ra-v1 pin-store"), s.DeviceID...) }

func (s *Store) sealVerifier(verifier []byte) (ct, nonce string, err error) {
	key, err := s.pinKey(true)
	if err != nil {
		return "", "", err
	}
	defer wipe(key)
	aead, err := chacha20poly1305.NewX(key)
	if err != nil {
		return "", "", err
	}
	n := randomBytes(24)
	return B64u(aead.Seal(nil, n, verifier, s.pinAAD())), B64u(n), nil
}

// openVerifier returns the verifier, or nil when it cannot be opened (a
// missing or replaced pin.key): the PIN then counts as hard-locked.
func (s *Store) openVerifier(record *pinRecord) []byte {
	key, err := s.pinKey(false)
	if err != nil || key == nil {
		return nil
	}
	defer wipe(key)
	ct, ok1 := DecodeB64u(record.VerifierCt, -1)
	nonce, ok2 := DecodeB64u(record.VerifierNonce, 24)
	if !ok1 || !ok2 {
		return nil
	}
	aead, err := chacha20poly1305.NewX(key)
	if err != nil {
		return nil
	}
	verifier, err := aead.Open(nil, nonce, ct, s.pinAAD())
	if err != nil || len(verifier) != srpPadLength {
		return nil
	}
	return verifier
}

func pinDelay(failures int) time.Duration {
	if failures < pinFreeAttempts {
		return 0
	}
	exponent := failures - pinFreeAttempts
	if exponent >= 7 {
		return pinMaxDelay
	}
	return min(pinBaseDelay*time.Duration(1<<exponent), pinMaxDelay)
}

func recordPinFailure(record *pinRecord, now time.Time) *pinRecord {
	after := *record
	after.Failures++
	after.FailureTimes = nil
	for _, value := range record.FailureTimes {
		if t, ok := ParseTimestamp(value); ok && now.Sub(t) < pinFailureWindow {
			after.FailureTimes = append(after.FailureTimes, value)
		}
	}
	after.FailureTimes = append(after.FailureTimes, Timestamp(now))
	after.HardLocked = record.HardLocked || after.Failures >= pinHardConsecutive ||
		len(after.FailureTimes) >= pinHardWindowFailures
	after.LockedUntil = ""
	if delay := pinDelay(after.Failures); !after.HardLocked && delay > 0 {
		// Whole seconds, rounded up, so the stored lock never ends early.
		after.LockedUntil = Timestamp(now.Add(delay + time.Second - 1))
	}
	return &after
}

func recordPinSuccess(before *pinRecord) *pinRecord {
	after := *before
	after.Failures = 0
	after.LockedUntil = ""
	return &after
}

func retryAfter(until, now time.Time) time.Duration {
	d := until.Sub(now)
	seconds := (d + time.Second - 1) / time.Second
	if seconds < 1 {
		seconds = 1
	}
	return seconds * time.Second
}

func activePinLock(record *pinRecord, now time.Time) *Error {
	if record.HardLocked {
		return codeError(CodePinHardLocked)
	}
	if until, ok := ParseTimestamp(record.LockedUntil); ok && until.After(now) {
		return &Error{Code: CodePinLocked, RetryAfter: retryAfter(until, now)}
	}
	return nil
}

func pinFailure(after *pinRecord, now time.Time) *Error {
	if lock := activePinLock(after, now); lock != nil {
		return lock
	}
	left := pinFreeAttempts - after.Failures
	return &Error{Code: CodePinInvalid, AttemptsLeft: &left}
}

// PinStatus reads the current PIN state.
func (s *Store) PinStatus(now time.Time) (PinStatus, error) {
	var status PinStatus
	err := s.Locked(func() error {
		record, err := s.readPin()
		if err != nil {
			return err
		}
		status = s.statusOf(record, now)
		return nil
	})
	return status, err
}

func (s *Store) statusOf(record *pinRecord, now time.Time) PinStatus {
	status := PinStatus{Generation: record.Generation, Failures: record.Failures}
	switch {
	case !record.Enabled:
		status.State = PinOff
	case record.HardLocked:
		status.State = PinHardLock
	default:
		verifier := s.openVerifier(record)
		if verifier == nil {
			status.State = PinHardLock
			break
		}
		wipe(verifier)
		status.State = PinOn
		if until, ok := ParseTimestamp(record.LockedUntil); ok && until.After(now) {
			status.State = PinLockedTemp
			status.LockedUntil = until
		}
	}
	return status
}

// SetPin stores a new PIN (design §7.10). The PIN is validated and
// stretched with Argon2id (3 passes, 64 MiB) before the lock is taken.
func (s *Store) SetPin(pin string) error {
	normalized, err := ValidateTargetPIN(pin)
	if err != nil {
		return err
	}
	argonSalt := randomBytes(argonSaltBytes)
	srpSalt := randomBytes(srpSaltBytes)
	password, err := stretchPIN(normalized, argonSalt, argonOpsDef, argonMemDef)
	if err != nil {
		return err
	}
	verifier := srpPad(srpVerifier(srpX(srpSalt, srpIdentity(s.AccountID, s.DeviceID), password)), srpPadLength)
	wipe(password)
	defer wipe(verifier)
	return s.Locked(func() error {
		ct, nonce, err := s.sealVerifier(verifier)
		if err != nil {
			return err
		}
		current, err := s.readPin()
		if err != nil {
			return err
		}
		return s.writePin(&pinRecord{
			V: 1, DeviceID: s.DeviceID, Enabled: true, Generation: current.Generation + 1,
			SrpSalt: B64u(srpSalt), VerifierCt: ct, VerifierNonce: nonce, ArgonSalt: B64u(argonSalt),
			Ops: argonOpsDef, Mem: argonMemDef,
		})
	})
}

// VerifyPin checks pin locally (change and disable). It counts towards
// the lockout exactly like a remote proof.
func (s *Store) VerifyPin(pin string, now time.Time) (bool, error) {
	var ok bool
	err := s.Locked(func() error {
		before, err := s.readPin()
		if err != nil {
			return err
		}
		if !before.Enabled {
			return errors.New("the PIN is off")
		}
		if lock := activePinLock(before, now); lock != nil {
			return lock
		}
		if err := s.writePin(recordPinFailure(before, now)); err != nil {
			return err
		}
		stored := s.openVerifier(before)
		if stored == nil {
			return codeError(CodePinHardLocked)
		}
		defer wipe(stored)
		salt, ok1 := DecodeB64u(before.ArgonSalt, argonSaltBytes)
		srpSalt, ok2 := DecodeB64u(before.SrpSalt, srpSaltBytes)
		if !ok1 || !ok2 {
			return codeError(CodePinHardLocked)
		}
		password, err := stretchPIN(pin, salt, before.Ops, before.Mem)
		if err != nil {
			return err
		}
		candidate := srpPad(srpVerifier(srpX(srpSalt, srpIdentity(s.AccountID, s.DeviceID), password)), srpPadLength)
		wipe(password)
		ok = constantTimeEqual(candidate, stored)
		wipe(candidate)
		if ok {
			return s.writePin(recordPinSuccess(before))
		}
		return nil
	})
	return ok, err
}

// DisablePin turns the PIN off (also Reset): the verifier and counters are
// wiped and the generation moves, which revokes every grant.
func (s *Store) DisablePin() error {
	return s.Locked(func() error {
		generation := time.Now().Unix()
		if current, err := s.readPin(); err == nil {
			generation = current.Generation + 1
		}
		// An unreadable record (bad mode, broken JSON) is replaced: reset
		// must always work. Its generation is unknown, so the new one is
		// the clock's, far above any count of PIN changes.
		return s.writePin(&pinRecord{V: 1, DeviceID: s.DeviceID, Generation: generation})
	})
}

// pinChallenge is what target_hello needs for auth "pin".
type pinChallenge struct {
	enabled    bool
	generation int64
	rejection  *Error
	argonSalt  []byte
	ops, mem   int64
	srpSalt    []byte
	publicB    []byte
}

func (s *Store) pinChallenge(now time.Time, privateB func() *big.Int) (*pinChallenge, error) {
	var challenge *pinChallenge
	err := s.Locked(func() error {
		record, err := s.readPin()
		if err != nil {
			return err
		}
		challenge = &pinChallenge{enabled: record.Enabled, generation: record.Generation}
		if !record.Enabled {
			return nil
		}
		if lock := activePinLock(record, now); lock != nil {
			challenge.rejection = lock
			return nil
		}
		verifier := s.openVerifier(record)
		argonSalt, ok1 := DecodeB64u(record.ArgonSalt, argonSaltBytes)
		srpSalt, ok2 := DecodeB64u(record.SrpSalt, srpSaltBytes)
		if verifier == nil || !ok1 || !ok2 {
			challenge.rejection = codeError(CodePinHardLocked)
			return nil
		}
		v := new(big.Int).SetBytes(verifier)
		wipe(verifier)
		challenge.argonSalt, challenge.srpSalt = argonSalt, srpSalt
		challenge.ops, challenge.mem = record.Ops, record.Mem
		challenge.publicB = srpPad(srpPublicB(v, privateB()), srpPadLength)
		return nil
	})
	return challenge, err
}

type pinProofResult struct {
	rejection  *Error
	m2         []byte
	sessionKey []byte
}

// checkPinProof follows protocol §10.3: generation and lock first (not
// counted), then the failure is counted and written before M1 is compared
// in constant time; a success rolls it back.
func (s *Store) checkPinProof(now time.Time, generation int64, privateB *big.Int, publicB, publicA, m1 []byte) (*pinProofResult, error) {
	var result *pinProofResult
	err := s.Locked(func() error {
		before, err := s.readPin()
		if err != nil {
			return err
		}
		if !before.Enabled || before.Generation != generation {
			result = &pinProofResult{rejection: codeError(CodePinChanged)}
			return nil
		}
		if lock := activePinLock(before, now); lock != nil {
			result = &pinProofResult{rejection: lock}
			return nil
		}
		after := recordPinFailure(before, now)
		if err := s.writePin(after); err != nil {
			return err
		}
		failure := &pinProofResult{rejection: pinFailure(after, now)}
		a := new(big.Int).SetBytes(publicA)
		if !srpValidPublic(a) {
			result = failure
			return nil
		}
		verifier := s.openVerifier(before)
		if verifier == nil {
			result = &pinProofResult{rejection: codeError(CodePinHardLocked)}
			return nil
		}
		v := new(big.Int).SetBytes(verifier)
		wipe(verifier)
		b := new(big.Int).SetBytes(publicB)
		u := srpU(a, b)
		if u.Sign() == 0 {
			result = failure
			return nil
		}
		sValue := srpTargetS(a, v, u, privateB)
		expected := srpM1(a, b, sValue)
		ok := constantTimeEqual(expected, m1)
		wipe(expected)
		if !ok {
			result = failure
			return nil
		}
		if err := s.writePin(recordPinSuccess(before)); err != nil {
			return err
		}
		result = &pinProofResult{m2: srpM2(a, m1, sValue), sessionKey: srpSessionKey(sValue)}
		return nil
	})
	return result, err
}
