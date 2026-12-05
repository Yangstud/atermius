package remoteaccess

import (
	"time"
)

// Handshake message bodies (protocol §10). Every body is the JCS encoding
// of a JSON object; parsing is strict.

const (
	clientHelloDomain = "atermius-ra-v1 client_hello"
	targetHelloDomain = "atermius-ra-v1 target_hello"
)

var platforms = map[string]bool{"windows": true, "macos": true, "linux": true, "android": true, "ios": true, "web": true, "unknown": true}

func signingInput(domain string, unsigned map[string]any) ([]byte, error) {
	body, err := JCS(unsigned)
	if err != nil {
		return nil, err
	}
	return append(append([]byte(domain), 0), body...), nil
}

type clientHello struct {
	version           int64
	suite             string
	resume            bool
	linkID            string
	accountID         string
	requesterDeviceID string
	requesterPlatform string
	targetDeviceID    string
	eph, nonce        []byte
	grantID           string
	pinMethods        []string
	time              time.Time
	signature         []byte
}

func (h *clientHello) unsigned() map[string]any {
	mode := "full"
	if h.resume {
		mode = "resume"
	}
	methods := make([]any, len(h.pinMethods))
	for i, m := range h.pinMethods {
		methods[i] = m
	}
	m := map[string]any{
		"msg": "client_hello", "v": h.version, "suite": h.suite, "mode": mode,
		"link_id": h.linkID, "account_id": h.accountID,
		"requester_device_id": h.requesterDeviceID, "requester_platform": h.requesterPlatform,
		"target_device_id": h.targetDeviceID, "eph": B64u(h.eph), "nonce": B64u(h.nonce),
		"pin_methods": methods, "time": Timestamp(h.time),
	}
	if h.grantID != "" {
		m["grant_id"] = h.grantID
	}
	return m
}

func (h *clientHello) signingInput() ([]byte, error) {
	return signingInput(clientHelloDomain, h.unsigned())
}

func (h *clientHello) encode(signature []byte) ([]byte, error) {
	m := h.unsigned()
	m["sig"] = B64u(signature)
	return JCS(m)
}

func parseClientHello(m map[string]any) (*clientHello, error) {
	if m["msg"] != "client_hello" || !fieldsExactly(m, []string{"msg", "v", "suite", "mode", "link_id", "account_id",
		"requester_device_id", "requester_platform", "target_device_id", "eph", "nonce", "pin_methods", "time", "sig"},
		"grant_id") {
		return nil, errProtocol
	}
	h := &clientHello{}
	var ok bool
	if h.version, ok = intField(m["v"], 0, 1<<53-1); !ok {
		return nil, errProtocol
	}
	if h.suite, ok = m["suite"].(string); !ok {
		return nil, errProtocol
	}
	switch m["mode"] {
	case "full":
	case "resume":
		h.resume = true
	default:
		return nil, errProtocol
	}
	grant, hasGrant := m["grant_id"]
	if h.resume != hasGrant {
		return nil, errProtocol
	}
	if hasGrant {
		h.grantID, _ = grant.(string)
		if _, ok := DecodeB64u(h.grantID, 16); !ok {
			return nil, errProtocol
		}
	}
	methods, ok := m["pin_methods"].([]any)
	if !ok || len(methods) > 8 {
		return nil, errProtocol
	}
	for _, method := range methods {
		text, ok := method.(string)
		if !ok || len(text) > 64 {
			return nil, errProtocol
		}
		h.pinMethods = append(h.pinMethods, text)
	}
	if h.time, ok = ParseTimestamp(stringField(m, "time")); !ok {
		return nil, errProtocol
	}
	h.linkID, h.accountID = stringField(m, "link_id"), stringField(m, "account_id")
	h.requesterDeviceID, h.targetDeviceID = stringField(m, "requester_device_id"), stringField(m, "target_device_id")
	h.requesterPlatform = stringField(m, "requester_platform")
	if !IsUUID(h.linkID) || !IsUUID(h.accountID) || !IsUUID(h.requesterDeviceID) || !IsUUID(h.targetDeviceID) ||
		!platforms[h.requesterPlatform] {
		return nil, errProtocol
	}
	if h.eph, ok = DecodeB64u(stringField(m, "eph"), 32); !ok {
		return nil, errProtocol
	}
	if h.nonce, ok = DecodeB64u(stringField(m, "nonce"), 32); !ok {
		return nil, errProtocol
	}
	if h.signature, ok = DecodeB64u(stringField(m, "sig"), 64); !ok {
		return nil, errProtocol
	}
	return h, nil
}

type targetPin struct {
	method    string
	argonSalt []byte
	argonOps  int64
	argonMem  int64
	srpSalt   []byte
	b         []byte
}

type targetHello struct {
	version  int64
	linkID   string
	ch       []byte
	eph      []byte
	nonce    []byte
	auth     string
	pin      *targetPin
	grantTTL int64
	idleTTL  int64
	sig      []byte
}

func (h *targetHello) unsigned() map[string]any {
	m := map[string]any{
		"msg": "target_hello", "v": h.version, "link_id": h.linkID, "ch": B64u(h.ch),
		"eph": B64u(h.eph), "nonce": B64u(h.nonce), "auth": h.auth,
		"policy": map[string]any{"grant_ttl": h.grantTTL, "idle_ttl": h.idleTTL},
	}
	if h.pin != nil {
		m["pin"] = map[string]any{
			"method": h.pin.method, "argon_salt": B64u(h.pin.argonSalt), "argon_ops": h.pin.argonOps,
			"argon_mem": h.pin.argonMem, "srp_salt": B64u(h.pin.srpSalt), "B": B64u(h.pin.b),
		}
	}
	return m
}

func (h *targetHello) signingInput() ([]byte, error) {
	return signingInput(targetHelloDomain, h.unsigned())
}

func (h *targetHello) encode(signature []byte) ([]byte, error) {
	m := h.unsigned()
	m["sig"] = B64u(signature)
	return JCS(m)
}

func parseTargetHello(m map[string]any) (*targetHello, error) {
	if m["msg"] != "target_hello" ||
		!fieldsExactly(m, []string{"msg", "v", "link_id", "ch", "eph", "nonce", "auth", "policy", "sig"}, "pin") {
		return nil, errProtocol
	}
	h := &targetHello{}
	var ok bool
	if h.version, ok = intField(m["v"], 0, 1<<53-1); !ok {
		return nil, errProtocol
	}
	h.auth, _ = m["auth"].(string)
	switch h.auth {
	case "none", "approval", "pin", "resume":
	default:
		return nil, errProtocol
	}
	_, hasPin := m["pin"]
	if (h.auth == "pin") != hasPin {
		return nil, errProtocol
	}
	policy, ok := m["policy"].(map[string]any)
	if !ok || !fieldsExactly(policy, []string{"grant_ttl", "idle_ttl"}) {
		return nil, errProtocol
	}
	if h.grantTTL, ok = intField(policy["grant_ttl"], 0, 7*24*3600); !ok {
		return nil, errProtocol
	}
	if h.idleTTL, ok = intField(policy["idle_ttl"], 0, 7*24*3600); !ok {
		return nil, errProtocol
	}
	h.linkID = stringField(m, "link_id")
	if !IsUUID(h.linkID) {
		return nil, errProtocol
	}
	if h.ch, ok = DecodeB64u(stringField(m, "ch"), 32); !ok {
		return nil, errProtocol
	}
	if h.eph, ok = DecodeB64u(stringField(m, "eph"), 32); !ok {
		return nil, errProtocol
	}
	if h.nonce, ok = DecodeB64u(stringField(m, "nonce"), 32); !ok {
		return nil, errProtocol
	}
	if h.sig, ok = DecodeB64u(stringField(m, "sig"), 64); !ok {
		return nil, errProtocol
	}
	if hasPin {
		p, ok := m["pin"].(map[string]any)
		if !ok || !fieldsExactly(p, []string{"method", "argon_salt", "argon_ops", "argon_mem", "srp_salt", "B"}) {
			return nil, errProtocol
		}
		pin := &targetPin{}
		pin.method, _ = p["method"].(string)
		if pin.argonSalt, ok = DecodeB64u(stringField(p, "argon_salt"), argonSaltBytes); !ok {
			return nil, errProtocol
		}
		if pin.argonOps, ok = intField(p["argon_ops"], 0, 1<<30); !ok {
			return nil, errProtocol
		}
		if pin.argonMem, ok = intField(p["argon_mem"], 0, 1<<40); !ok {
			return nil, errProtocol
		}
		if pin.srpSalt, ok = DecodeB64u(stringField(p, "srp_salt"), srpSaltBytes); !ok {
			return nil, errProtocol
		}
		if pin.b, ok = DecodeB64u(stringField(p, "B"), srpPadLength); !ok {
			return nil, errProtocol
		}
		h.pin = pin
	}
	return h, nil
}

func encodeSimple(m map[string]any) []byte {
	body, err := JCS(m)
	if err != nil {
		panic(err)
	}
	return body
}

func encodePinProof(a, m1 []byte) []byte {
	return encodeSimple(map[string]any{"msg": "pin_proof", "A": B64u(a), "M1": B64u(m1)})
}

func parsePinProof(m map[string]any) (a, m1 []byte, err error) {
	if m["msg"] != "pin_proof" || !fieldsExactly(m, []string{"msg", "A", "M1"}) {
		return nil, nil, errProtocol
	}
	var ok bool
	if a, ok = DecodeB64u(stringField(m, "A"), srpPadLength); !ok {
		return nil, nil, errProtocol
	}
	if m1, ok = DecodeB64u(stringField(m, "M1"), 32); !ok {
		return nil, nil, errProtocol
	}
	return a, m1, nil
}

func encodePinOK(m2 []byte) []byte {
	return encodeSimple(map[string]any{"msg": "pin_ok", "M2": B64u(m2)})
}

func parsePinOK(m map[string]any) ([]byte, error) {
	if m["msg"] != "pin_ok" || !fieldsExactly(m, []string{"msg", "M2"}) {
		return nil, errProtocol
	}
	m2, ok := DecodeB64u(stringField(m, "M2"), 32)
	if !ok {
		return nil, errProtocol
	}
	return m2, nil
}

func encodeApprovalOK() []byte { return encodeSimple(map[string]any{"msg": "approval_ok"}) }

func parseApprovalOK(m map[string]any) error {
	if m["msg"] != "approval_ok" || len(m) != 1 {
		return errProtocol
	}
	return nil
}

func encodeFinished(mac []byte) []byte {
	return encodeSimple(map[string]any{"msg": "finished", "mac": B64u(mac)})
}

func parseFinished(m map[string]any) ([]byte, error) {
	if m["msg"] != "finished" || !fieldsExactly(m, []string{"msg", "mac"}) {
		return nil, errProtocol
	}
	mac, ok := DecodeB64u(stringField(m, "mac"), 32)
	if !ok {
		return nil, errProtocol
	}
	return mac, nil
}

func encodeReject(e *Error) []byte {
	m := map[string]any{"msg": "reject", "code": e.Code}
	if e.Code == CodePinInvalid && e.AttemptsLeft != nil {
		m["attempts_left"] = int64(*e.AttemptsLeft)
	}
	if (e.Code == CodePinLocked || e.Code == CodeHandshakeRateLimited) && e.RetryAfter > 0 {
		m["retry_after"] = int64((e.RetryAfter + time.Second - 1) / time.Second)
	}
	return encodeSimple(m)
}

func parseReject(m map[string]any) (*Error, error) {
	if m["msg"] != "reject" || !fieldsExactly(m, []string{"msg", "code"}, "attempts_left", "retry_after") {
		return nil, errProtocol
	}
	code := stringField(m, "code")
	if !codePattern.MatchString(code) {
		return nil, errProtocol
	}
	e := &Error{Code: code}
	if value, present := m["attempts_left"]; present {
		n, ok := intField(value, 0, 100)
		if !ok {
			return nil, errProtocol
		}
		left := int(n)
		e.AttemptsLeft = &left
	}
	if value, present := m["retry_after"]; present {
		n, ok := intField(value, 0, 7*24*3600)
		if !ok {
			return nil, errProtocol
		}
		e.RetryAfter = time.Duration(n) * time.Second
	}
	return e, nil
}
