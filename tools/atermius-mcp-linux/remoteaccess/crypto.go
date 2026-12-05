package remoteaccess

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"io"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/curve25519"
	"golang.org/x/crypto/hkdf"
)

const (
	frameVersion   = 1
	headerBytes    = 14
	maxPayload     = 32768
	tagBytes       = 16
	maxFrameBody   = maxPayload + tagBytes
	maxHelloBody   = 32768
	minWindow      = 4096
	maxWindow      = 16 * 1024 * 1024
	maxChannels    = 16
	handshakeSuite = "RA1-X25519-SHA256-XCHACHA20POLY1305"
	pinMethod      = "SRP6A-2048-SHA256-ARGON2ID13"
	advertFormat   = "atermius-remote-advert-v1"
)

// Frame types (protocol §9.3).
const (
	frameHello     = 0x01
	frameOpen      = 0x02
	frameAccept    = 0x03
	frameReject    = 0x04
	frameData      = 0x05
	frameWindow    = 0x06
	frameClose     = 0x07
	frameCtrl      = 0x08
	framePing      = 0x09
	framePong      = 0x0A
	frameLinkClose = 0x0F
)

func knownFrameType(t byte) bool { return (t >= frameHello && t <= framePong) || t == frameLinkClose }

func hkdfSHA256(ikm, salt []byte, info string, n int) []byte {
	out := make([]byte, n)
	if _, err := io.ReadFull(hkdf.New(sha256.New, ikm, salt, []byte(info)), out); err != nil {
		panic(err)
	}
	return out
}

func hmacSHA256(key, data []byte) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write(data)
	return mac.Sum(nil)
}

func sha256Sum(data []byte) []byte {
	sum := sha256.Sum256(data)
	return sum[:]
}

func constantTimeEqual(a, b []byte) bool {
	return len(a) == len(b) && subtle.ConstantTimeCompare(a, b) == 1
}

// transcript is the running handshake hash input (protocol §10.7).
type transcript struct{ data []byte }

func (t *transcript) add(body []byte) {
	var n [4]byte
	binary.BigEndian.PutUint32(n[:], uint32(len(body)))
	t.data = append(t.data, n[:]...)
	t.data = append(t.data, body...)
}

func (t *transcript) hash() []byte { return sha256Sum(t.data) }

// linkKeys holds everything one completed handshake derives.
type linkKeys struct {
	ms, fkR, fkT, kR2T, ivR2T, kT2R, ivT2R, grantSecret []byte
}

func deriveLinkKeys(ikm, thH, linkSalt []byte) *linkKeys {
	ms := hkdfSHA256(ikm, thH, "atermius-ra-v1 master", 32)
	expand := func(label string, n int) []byte { return hkdfSHA256(ms, linkSalt, "atermius-ra-v1 "+label, n) }
	return &linkKeys{
		ms:          ms,
		fkR:         expand("finished r", 32),
		fkT:         expand("finished t", 32),
		kR2T:        expand("key r2t", 32),
		ivR2T:       expand("iv r2t", 16),
		kT2R:        expand("key t2r", 32),
		ivT2R:       expand("iv t2r", 16),
		grantSecret: expand("grant", 32),
	}
}

func (k *linkKeys) wipe() {
	for _, b := range [][]byte{k.ms, k.fkR, k.fkT, k.kR2T, k.ivR2T, k.kT2R, k.ivT2R, k.grantSecret} {
		wipe(b)
	}
}

func x25519Public(secret []byte) []byte {
	pub, err := curve25519.X25519(secret, curve25519.Basepoint)
	if err != nil {
		panic(err)
	}
	return pub
}

// x25519Shared refuses an all-zero result (protocol §10.7).
func x25519Shared(secret, peer []byte) ([]byte, error) {
	shared, err := curve25519.X25519(secret, peer)
	if err != nil {
		return nil, errProtocol
	}
	zero := true
	for _, b := range shared {
		if b != 0 {
			zero = false
		}
	}
	if zero {
		return nil, errProtocol
	}
	return shared, nil
}

// KeyFingerprint is the short key fingerprint shown to users (protocol
// §10.9): "SHA256:" + 16 characters of unpadded standard base64.
func KeyFingerprint(publicKey []byte) string {
	sum := sha256.Sum256(publicKey)
	return "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])[:16]
}

func verifySignature(publicKey, message, signature []byte) bool {
	return len(publicKey) == ed25519.PublicKeySize && len(signature) == ed25519.SignatureSize &&
		ed25519.Verify(publicKey, message, signature)
}

// aeadHalf seals or opens the post-handshake frames of one direction
// (protocol §11). The send half is used under the link's write lock, the
// receive half only by the link's frame loop.
type aeadHalf struct {
	aead      cipherAEAD
	iv        []byte
	aadPrefix []byte
	next      uint64
	failed    bool
}

type cipherAEAD interface {
	Seal(dst, nonce, plaintext, additionalData []byte) []byte
	Open(dst, nonce, ciphertext, additionalData []byte) ([]byte, error)
}

// frameCipher holds both directions of one secured link.
type frameCipher struct {
	send, recv *aeadHalf
}

func newAEADHalf(linkSalt, key, iv []byte, next uint64) *aeadHalf {
	aead, err := chacha20poly1305.NewX(key)
	if err != nil {
		panic(err)
	}
	return &aeadHalf{
		aead: aead, iv: append([]byte(nil), iv...),
		aadPrefix: append([]byte("ARL1"), linkSalt...), next: next,
	}
}

func newFrameCipher(linkSalt, sendKey, sendIV, recvKey, recvIV []byte, nextSend, nextRecv uint64) *frameCipher {
	return &frameCipher{
		send: newAEADHalf(linkSalt, sendKey, sendIV, nextSend),
		recv: newAEADHalf(linkSalt, recvKey, recvIV, nextRecv),
	}
}

func frameNonce(iv, header []byte) []byte {
	nonce := make([]byte, 24)
	copy(nonce, iv)
	copy(nonce[16:], header[6:14])
	return nonce
}

func (c *aeadHalf) aad(header []byte) []byte {
	return append(append([]byte(nil), c.aadPrefix...), header...)
}

func (c *aeadHalf) check(header []byte) error {
	if c.failed || len(header) != headerBytes || header[0] != frameVersion || header[1] == frameHello ||
		binary.BigEndian.Uint64(header[6:14]) != c.next {
		c.failed = true
		return errProtocol
	}
	return nil
}

func (c *aeadHalf) seal(header, plaintext []byte) ([]byte, error) {
	if err := c.check(header); err != nil {
		return nil, err
	}
	if len(plaintext) > maxPayload {
		c.failed = true
		return nil, errProtocol
	}
	body := c.aead.Seal(nil, frameNonce(c.iv, header), plaintext, c.aad(header))
	c.next++
	return body, nil
}

func (c *aeadHalf) open(header, body []byte) ([]byte, error) {
	if err := c.check(header); err != nil {
		return nil, err
	}
	if len(body) < tagBytes || len(body) > maxFrameBody {
		c.failed = true
		return nil, errProtocol
	}
	plaintext, err := c.aead.Open(nil, frameNonce(c.iv, header), body, c.aad(header))
	if err != nil {
		c.failed = true
		return nil, errProtocol
	}
	c.next++
	return plaintext, nil
}

func encodeHeader(frameType byte, channel uint32, seq uint64) []byte {
	header := make([]byte, headerBytes)
	header[0] = frameVersion
	header[1] = frameType
	binary.BigEndian.PutUint32(header[2:6], channel)
	binary.BigEndian.PutUint64(header[6:14], seq)
	return header
}
