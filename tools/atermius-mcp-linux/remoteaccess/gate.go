package remoteaccess

import (
	"context"
	"errors"
	"strings"
	"time"
	"unicode"
)

// Requester decisions stored in settings.json (design §7.13), shared by
// the running agent (the handshake gate) and the CLI (allow/deny/forget).

const maxRequesters = 256

func cleanName(name, fallback string) string {
	cleaned := strings.TrimSpace(strings.Map(func(r rune) rune {
		if r < 32 || (r >= 127 && r <= 159) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, name))
	if cleaned == "" {
		return fallback
	}
	if runes := []rune(cleaned); len(runes) > 120 {
		cleaned = string(runes[:120])
	}
	return cleaned
}

func boundRequesters(s *Settings) {
	if len(s.Requesters) <= maxRequesters {
		return
	}
	for _, id := range s.SortedRequesters() {
		if len(s.Requesters) <= maxRequesters {
			return
		}
		if s.Requesters[id].State == RequesterKnown && s.Requesters[id].WaitingUntil == "" {
			delete(s.Requesters, id)
		}
	}
}

// Decide stores an allow or deny decision for deviceID, made for the
// pinned signing key (b64u; empty only to deny a device that is no longer
// in the account).
func (s *Store) Decide(deviceID string, allowed bool, name, platform, key string, now time.Time) (*Settings, error) {
	if allowed && key == "" {
		return nil, errors.New("an allow decision needs the device's pinned key")
	}
	fingerprint := ""
	if key != "" {
		raw, ok := DecodeB64u(key, 32)
		if !ok {
			return nil, errors.New("invalid device key")
		}
		fingerprint = KeyFingerprint(raw)
	}
	return s.UpdateSettings(func(settings *Settings) error {
		previous := settings.Requesters[deviceID]
		record := &Requester{State: RequesterDenied, DecidedAt: Timestamp(now), Key: key, Fingerprint: fingerprint}
		if allowed {
			record.State = RequesterAllowed
		}
		if previous != nil {
			record.Name, record.Platform, record.SeenAt = previous.Name, previous.Platform, previous.SeenAt
			if key == "" {
				record.Key, record.Fingerprint = previous.Key, previous.Fingerprint
			}
		}
		if name != "" {
			record.Name = cleanName(name, record.Name)
		}
		if platform != "" && record.Platform == "" {
			record.Platform = platform
		}
		settings.Requesters[deviceID] = record
		boundRequesters(settings)
		return nil
	})
}

// Forget removes the decision (the device is unknown again).
func (s *Store) Forget(deviceID string) (bool, error) {
	found := false
	_, err := s.UpdateSettings(func(settings *Settings) error {
		_, found = settings.Requesters[deviceID]
		delete(settings.Requesters, deviceID)
		return nil
	})
	return found, err
}

// RevokeAll ends every grant (revocation epoch) and denies every
// requester this device knows (design §7.12 "Revoke all").
func (s *Store) RevokeAll(now time.Time) error {
	_, err := s.UpdateSettings(func(settings *Settings) error {
		settings.RevocationEpoch++
		for _, record := range settings.Requesters {
			record.State = RequesterDenied
			record.DecidedAt = Timestamp(now)
			record.WaitingUntil = ""
		}
		return nil
	})
	return err
}

// storeGate is the handshake's requesterGate backed by settings.json.
type storeGate struct {
	store *Store
	now   func() time.Time
	wait  func() time.Duration
	poll  time.Duration
}

// decisionKeyChanged is returned by decision when deviceID is allowed but
// for another key than the one it presents now.
const decisionKeyChanged = "key_changed"

func (g *storeGate) decision(deviceID, key string) string {
	settings, err := g.store.ReadSettings()
	if err != nil {
		// Unreadable decisions never allow anybody.
		return RequesterDenied
	}
	record := settings.Requesters[deviceID]
	if record == nil {
		return RequesterKnown
	}
	if record.State == RequesterAllowed && record.Key != key {
		return decisionKeyChanged
	}
	return record.State
}

func (g *storeGate) remember(device AccountDevice, platform, key string) {
	raw, _ := DecodeB64u(key, 32)
	_, _ = g.store.UpdateSettings(func(settings *Settings) error {
		record := settings.Requesters[device.DeviceID]
		if record == nil {
			record = &Requester{State: RequesterKnown}
			settings.Requesters[device.DeviceID] = record
		}
		record.Name = cleanName(device.Name, record.Name)
		record.Platform = platform
		// A decision keeps the key it was made for; only an undecided
		// record shows the key seen last.
		if record.Key == "" && record.State == RequesterKnown {
			record.Fingerprint = KeyFingerprint(raw)
		}
		record.SeenAt = Timestamp(g.now())
		boundRequesters(settings)
		return nil
	})
}

// approve waits for `remote-access allow|deny`. Nothing is decided on
// timeout: the requester stays unknown and is refused.
func (g *storeGate) approve(ctx context.Context, device AccountDevice, key string) (bool, error) {
	wait := g.wait()
	if wait <= 0 {
		return false, codeError(CodePeerNotAllowed)
	}
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	until := Timestamp(g.now().Add(wait))
	_, err := g.store.UpdateSettings(func(settings *Settings) error {
		record := settings.Requesters[device.DeviceID]
		if record == nil {
			record = &Requester{State: RequesterKnown}
			settings.Requesters[device.DeviceID] = record
		}
		record.WaitingUntil = until
		return nil
	})
	if err != nil {
		return false, err
	}
	defer func() {
		_, _ = g.store.UpdateSettings(func(settings *Settings) error {
			if record := settings.Requesters[device.DeviceID]; record != nil && record.WaitingUntil == until {
				record.WaitingUntil = ""
			}
			return nil
		})
	}()
	ticker := time.NewTicker(g.poll)
	defer ticker.Stop()
	for {
		switch g.decision(device.DeviceID, key) {
		case RequesterAllowed:
			return true, nil
		case RequesterDenied:
			return false, nil
		case decisionKeyChanged:
			return false, codeError(CodePeerKeyChanged)
		}
		select {
		case <-ctx.Done():
			return false, codeError(CodePeerNotAllowed)
		case <-ticker.C:
		}
	}
}
