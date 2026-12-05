package remoteaccess

import (
	"crypto/sha256"
	"errors"
	"math/big"
	"strings"
	"unicode/utf8"

	"golang.org/x/crypto/argon2"
	"golang.org/x/text/unicode/norm"
)

// SRP-6a over an Argon2id-stretched PIN (protocol §10.8): RFC 5054 2048-bit
// group, g = 2, SHA-256, pointycastle/BouncyCastle SRP6Util semantics.
const (
	srpPadLength   = 256
	argonSaltBytes = 16
	srpSaltBytes   = 32
	argonOpsDef    = 3
	argonMemDef    = 64 * 1024 * 1024
	minArgonOps    = 3
	maxArgonOps    = 10
	minArgonMem    = 64 * 1024 * 1024
	maxArgonMem    = 256 * 1024 * 1024
	pinMinRunes    = 6
	pinMaxRunes    = 32
)

var (
	srpN, _ = new(big.Int).SetString(""+
		"ac6bdb41324a9a9bf166de5e1389582faf72b6651987ee07fc3192943db56050"+
		"a37329cbb4a099ed8193e0757767a13dd52312ab4b03310dcd7f48a9da04fd50"+
		"e8083969edb767b0cf6095179a163ab3661a05fbd5faaae82918a9962f0b93b8"+
		"55f97993ec975eeaa80d740adbf4ff747359d041d5c33ea71d281e446b14773b"+
		"ca97b43a23fb801676bd207a436c6481f1d2b9078717461a5b9d32e688f87748"+
		"544523b524b0d57d5ea77a2775d2ecfa032cfbdbf52fb3786160279004e57ae6"+
		"af874e7303ce53299ccc041c7bc308d82a5698f3a8d0c38271ae35f8e9dbfbb6"+
		"94b5c803d89f7ae435de236d525f54759b65e372fcd68ef20fa7111f9e4aff73", 16)
	srpG = big.NewInt(2)
	srpK = hashPadded(srpN, srpG)
)

func srpPad(value *big.Int, n int) []byte {
	out := make([]byte, n)
	value.FillBytes(out)
	return out
}

func hashPadded(values ...*big.Int) *big.Int {
	h := sha256.New()
	for _, v := range values {
		h.Write(srpPad(v, srpPadLength))
	}
	return new(big.Int).SetBytes(h.Sum(nil))
}

func srpIdentity(accountID, targetDeviceID string) []byte {
	return []byte("atermius-remote-pin-v1:" + accountID + ":" + targetDeviceID)
}

// srpX is H(srp_salt || H(I || ":" || P)).
func srpX(salt, identity, password []byte) *big.Int {
	inner := sha256.New()
	inner.Write(identity)
	inner.Write([]byte{':'})
	inner.Write(password)
	outer := sha256.New()
	outer.Write(salt)
	outer.Write(inner.Sum(nil))
	return new(big.Int).SetBytes(outer.Sum(nil))
}

func srpVerifier(x *big.Int) *big.Int { return new(big.Int).Exp(srpG, x, srpN) }

func srpPublicA(a *big.Int) *big.Int { return new(big.Int).Exp(srpG, a, srpN) }

// srpPublicB is k*v + g^b mod N.
func srpPublicB(v, b *big.Int) *big.Int {
	kv := new(big.Int).Mul(srpK, v)
	gb := new(big.Int).Exp(srpG, b, srpN)
	return kv.Add(kv, gb).Mod(kv, srpN)
}

func srpU(a, b *big.Int) *big.Int { return hashPadded(a, b) }

// srpTargetS is (A * v^u)^b mod N.
func srpTargetS(a, v, u, b *big.Int) *big.Int {
	base := new(big.Int).Exp(v, u, srpN)
	base.Mul(base, a).Mod(base, srpN)
	return base.Exp(base, b, srpN)
}

// srpRequesterS is (B - k*g^x)^(a + u*x) mod N.
func srpRequesterS(b, x, a, u *big.Int) *big.Int {
	gx := new(big.Int).Exp(srpG, x, srpN)
	kgx := new(big.Int).Mul(srpK, gx)
	kgx.Mod(kgx, srpN)
	base := new(big.Int).Sub(b, kgx)
	base.Mod(base, srpN)
	exp := new(big.Int).Mul(u, x)
	exp.Add(exp, a)
	return base.Exp(base, exp, srpN)
}

func srpM1(a, b, s *big.Int) []byte { return srpPad(hashPadded(a, b, s), 32) }

func srpM2(a *big.Int, m1 []byte, s *big.Int) []byte {
	return srpPad(hashPadded(a, new(big.Int).SetBytes(m1), s), 32)
}

func srpSessionKey(s *big.Int) []byte { return srpPad(hashPadded(s), 32) }

// srpPrivateValue is a 256-bit value with the top bit set, as pointycastle
// produces.
func srpPrivateValue(random32 []byte) *big.Int {
	b := append([]byte(nil), random32...)
	b[0] |= 0x80
	value := new(big.Int).SetBytes(b)
	wipe(b)
	return value
}

func srpValidPublic(value *big.Int) bool {
	return new(big.Int).Mod(value, srpN).Sign() != 0
}

func argonAllowed(ops, mem int64) bool {
	return ops >= minArgonOps && ops <= maxArgonOps && mem >= minArgonMem && mem <= maxArgonMem
}

// NormalizePIN is the NFKC form used on both sides of the handshake.
func NormalizePIN(pin string) string { return norm.NFKC.String(pin) }

// PIN validation errors (design I10). They never contain the PIN.
var (
	ErrPinTooShort     = errors.New("the PIN must have at least 6 characters")
	ErrPinTooLong      = errors.New("the PIN must have at most 32 characters")
	ErrPinAllIdentical = errors.New("the PIN must not repeat one character")
	ErrPinCombining    = errors.New("the PIN has too many combining marks in a row")
)

// ValidatePIN returns the normalized PIN or a validation error.
func ValidatePIN(pin string) (string, error) {
	normalized := NormalizePIN(pin)
	runes := []rune(normalized)
	if !utf8.ValidString(normalized) || len(runes) < pinMinRunes {
		return "", ErrPinTooShort
	}
	if len(runes) > pinMaxRunes {
		return "", ErrPinTooLong
	}
	same := true
	for _, r := range runes {
		if r != runes[0] {
			same = false
			break
		}
	}
	if same {
		return "", ErrPinAllIdentical
	}
	if strings.ContainsRune(normalized, '\u034f') {
		// Go's NFKC inserts U+034F after 30 non-starters (Stream-Safe
		// Text Format) where Dart does not: such a PIN would not match
		// across implementations.
		return "", ErrPinCombining
	}
	return normalized, nil
}

// ErrPinWeakForHeadless is the stronger rule for this device's own PIN.
var ErrPinWeakForHeadless = errors.New("on this device the PIN needs at least 8 characters including a " +
	"non-digit, or at least 10 digits: its verifier and the key sealing it are on the same disk")

// ValidateTargetPIN checks a PIN set for this headless device. The
// verifier and pin.key share a directory (no system key store on a
// headless Linux), so a copy of both allows an offline Argon2id search;
// the minimum is raised from 10^6 six-digit PINs to at least 10^10 digit
// PINs or 8 characters with a non-digit.
func ValidateTargetPIN(pin string) (string, error) {
	normalized, err := ValidatePIN(pin)
	if err != nil {
		return "", err
	}
	runes := []rune(normalized)
	digits := true
	for _, r := range runes {
		digits = digits && r >= '0' && r <= '9'
	}
	if (digits && len(runes) < 10) || (!digits && len(runes) < 8) {
		return "", ErrPinWeakForHeadless
	}
	return normalized, nil
}

// stretchPIN is P = UTF-8(b64u(Argon2id13(NFKC(pin), salt, ops, mem, 32))).
func stretchPIN(pin string, salt []byte, ops, mem int64) ([]byte, error) {
	if len(salt) != argonSaltBytes || ops < 1 || mem < 8192 || mem > maxArgonMem || ops > maxArgonOps {
		return nil, errProtocol
	}
	password := []byte(NormalizePIN(pin))
	raw := argon2.IDKey(password, salt, uint32(ops), uint32(mem/1024), 1, 32)
	wipe(password)
	out := []byte(B64u(raw))
	wipe(raw)
	return out, nil
}
