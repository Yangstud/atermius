package remoteaccess

import (
	"fmt"
	"time"
)

// Wire codes (protocol §16.1).
const (
	CodeRemoteAccessOff      = "REMOTE_ACCESS_OFF"
	CodeDeviceLocked         = "DEVICE_LOCKED"
	CodeAccountMismatch      = "ACCOUNT_MISMATCH"
	CodePeerUnknown          = "PEER_UNKNOWN"
	CodePeerKeyChanged       = "PEER_KEY_CHANGED"
	CodePeerDenied           = "PEER_DENIED"
	CodePeerNotAllowed       = "PEER_NOT_ALLOWED"
	CodeHelloReplayed        = "HELLO_REPLAYED"
	CodeBadSignature         = "BAD_SIGNATURE"
	CodeUnsupportedSuite     = "UNSUPPORTED_SUITE"
	CodeGrantUnknown         = "GRANT_UNKNOWN"
	CodeGrantRevoked         = "GRANT_REVOKED"
	CodePinRequired          = "PIN_REQUIRED"
	CodePinInvalid           = "PIN_INVALID"
	CodePinLocked            = "PIN_LOCKED"
	CodePinHardLocked        = "PIN_HARD_LOCKED"
	CodePinChanged           = "PIN_CHANGED"
	CodePinCancelled         = "PIN_CANCELLED"
	CodePinAttemptsExhausted = "PIN_ATTEMPTS_EXHAUSTED"
	CodeTargetUnverified     = "TARGET_UNVERIFIED"
	CodeUnverifiedDeclined   = "UNVERIFIED_DECLINED"
	CodeHandshakeRateLimited = "HANDSHAKE_RATE_LIMITED"
	CodeHandshakeTimeout     = "HANDSHAKE_TIMEOUT"
	CodeServerGrantInvalid   = "SERVER_GRANT_INVALID"
	CodeUnsupportedKind      = "UNSUPPORTED_KIND"
	CodeFeatureOff           = "FEATURE_OFF"
	CodeTargetForbidden      = "TARGET_FORBIDDEN"
	CodeDNSFailed            = "DNS_FAILED"
	CodeTargetUnreachable    = "TARGET_UNREACHABLE"
	CodeTargetTimeout        = "TARGET_TIMEOUT"
	CodeChannelLimit         = "CHANNEL_LIMIT"
	CodeLimit                = "LIMIT"
	CodeProtocolError        = "PROTOCOL_ERROR"
	CodeInternal             = "INTERNAL"
	CodeLinkClosed           = "LINK_CLOSED"
)

// Error is a remote-access refusal with its wire code.
type Error struct {
	Code         string
	AttemptsLeft *int
	RetryAfter   time.Duration
	Detail       string
}

func (e *Error) Error() string {
	text := "remote access: " + e.Code
	if e.AttemptsLeft != nil {
		text += fmt.Sprintf(" (%d attempts left)", *e.AttemptsLeft)
	}
	if e.RetryAfter > 0 {
		text += fmt.Sprintf(" (retry after %s)", e.RetryAfter)
	}
	if e.Detail != "" {
		text += ": " + e.Detail
	}
	return text
}

func codeError(code string) *Error { return &Error{Code: code} }

// linkCloseStatus maps a LINK_CLOSE code to the WebSocket close code its
// sender uses (protocol §16.2).
func linkCloseStatus(code string) int {
	switch code {
	case CodeLinkClosed:
		return 1000
	case CodeProtocolError:
		return 4400
	case CodeHandshakeTimeout:
		return 4408
	case CodeRemoteAccessOff, CodeDeviceLocked, CodeGrantRevoked, CodePeerDenied, CodePeerNotAllowed,
		CodeAccountMismatch, CodePeerUnknown, CodePeerKeyChanged, CodeHelloReplayed, CodeBadSignature,
		CodeUnsupportedSuite, CodeGrantUnknown, CodePinRequired, CodePinInvalid, CodePinLocked,
		CodePinHardLocked, CodePinChanged, CodePinCancelled, CodePinAttemptsExhausted,
		CodeTargetUnverified, CodeUnverifiedDeclined, CodeHandshakeRateLimited, CodeServerGrantInvalid:
		return 4403
	}
	return 4500
}

// codeForClose names a link WebSocket close code without a readable
// LINK_CLOSE (protocol §9.4), refined by the server's close reason.
func codeForClose(status int, reason string) string {
	switch status {
	case 4403:
		switch reason {
		case CodeRemoteAccessOff, CodeDeviceLocked, CodePeerDenied, CodeLimit, CodeGrantRevoked, CodeServerGrantInvalid:
			return reason
		}
		return CodeRemoteAccessOff
	case 4400:
		return CodeProtocolError
	case 4404:
		return "REMOTE_TARGET_OFFLINE"
	case 4408:
		return "REMOTE_TARGET_TIMEOUT"
	case 4429:
		return "REMOTE_LIMIT_REACHED"
	}
	return CodeLinkClosed
}
