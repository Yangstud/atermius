package remoteaccess

import (
	"sort"
	"time"
)

// The client_hello replay guard and the handshake rate limits (design
// §7.11, protocol §10.1 steps 8-10), persisted in guard.json under the
// store lock so they survive restarts.
const (
	replayWindow           = 15 * time.Minute
	maxReplayEntries       = 4096
	maxInFlight            = 10
	maxHandshakesPerMinute = 30
	maxPerRequesterMinute  = 10
	inFlightTTL            = 130 * time.Second
)

type guardFile struct {
	V        int    `json:"v"`
	DeviceID string `json:"device_id"`
	Replay   []struct {
		D   string `json:"d"`
		N   string `json:"n"`
		Exp string `json:"exp"`
	} `json:"replay"`
	Links []struct {
		ID  string `json:"id"`
		Exp string `json:"exp"`
	} `json:"links"`
	InFlight []struct {
		Instance string `json:"instance"`
		Link     string `json:"link"`
		Exp      string `json:"exp"`
	} `json:"inflight"`
	Rate []struct {
		D string `json:"d"`
		T string `json:"t"`
	} `json:"rate"`
}

type guardState struct {
	replay   []replayEntry
	links    []expiring
	inFlight []inFlightEntry
	rate     []rateEntry
}

type replayEntry struct {
	device, nonce string
	exp           time.Time
}
type expiring struct {
	id  string
	exp time.Time
}
type inFlightEntry struct {
	instance, link string
	exp            time.Time
}
type rateEntry struct {
	device string
	t      time.Time
}

func (s *Store) readGuard(now time.Time) (*guardState, error) {
	file := &guardFile{}
	found, err := s.readJSON("guard.json", file)
	if err != nil {
		// A corrupt guard file holds only short-lived entries: start over.
		found = false
	}
	state := &guardState{}
	if !found || file.V != 1 || file.DeviceID != s.DeviceID {
		return state, nil
	}
	for _, e := range file.Replay {
		if t, ok := ParseTimestamp(e.Exp); ok && t.After(now) {
			state.replay = append(state.replay, replayEntry{e.D, e.N, t})
		}
	}
	for _, e := range file.Links {
		if t, ok := ParseTimestamp(e.Exp); ok && t.After(now) {
			state.links = append(state.links, expiring{e.ID, t})
		}
	}
	for _, e := range file.InFlight {
		if t, ok := ParseTimestamp(e.Exp); ok && t.After(now) {
			state.inFlight = append(state.inFlight, inFlightEntry{e.Instance, e.Link, t})
		}
	}
	for _, e := range file.Rate {
		if t, ok := ParseTimestamp(e.T); ok && now.Sub(t) < time.Minute {
			state.rate = append(state.rate, rateEntry{e.D, t})
		}
	}
	sort.Slice(state.rate, func(i, j int) bool { return state.rate[i].t.Before(state.rate[j].t) })
	return state, nil
}

func (s *Store) writeGuard(state *guardState) error {
	type kv = map[string]string
	replay := make([]kv, 0, len(state.replay))
	for _, e := range state.replay {
		replay = append(replay, kv{"d": e.device, "n": e.nonce, "exp": Timestamp(e.exp)})
	}
	links := make([]kv, 0, len(state.links))
	for _, e := range state.links {
		links = append(links, kv{"id": e.id, "exp": Timestamp(e.exp)})
	}
	inFlight := make([]kv, 0, len(state.inFlight))
	for _, e := range state.inFlight {
		inFlight = append(inFlight, kv{"instance": e.instance, "link": e.link, "exp": Timestamp(e.exp)})
	}
	rate := make([]kv, 0, len(state.rate))
	for _, e := range state.rate {
		rate = append(rate, kv{"d": e.device, "t": Timestamp(e.t)})
	}
	return s.writeJSON("guard.json", map[string]any{
		"v": 1, "device_id": s.DeviceID, "replay": replay, "links": links, "inflight": inFlight, "rate": rate,
	})
}

func secondsAtLeastOne(d time.Duration) time.Duration {
	seconds := (d + time.Second - 1) / time.Second
	if seconds < 1 {
		seconds = 1
	}
	return seconds * time.Second
}

// admitHello admits one client_hello in protocol order: replay
// (HELLO_REPLAYED), deny list (PEER_DENIED), then the rate limits
// (HANDSHAKE_RATE_LIMITED). linkRecorded reports whether the link id is
// now recorded for this link.
func (s *Store) admitHello(now time.Time, instance, requester, nonce, linkID string, continuing, denied bool) (rejection *Error, linkRecorded bool, err error) {
	err = s.Locked(func() error {
		state, err := s.readGuard(now)
		if err != nil {
			return err
		}
		for _, e := range state.replay {
			if e.device == requester && e.nonce == nonce {
				rejection = codeError(CodeHelloReplayed)
				return nil
			}
		}
		if !continuing {
			for _, e := range state.links {
				if e.id == linkID {
					rejection = codeError(CodeHelloReplayed)
					return nil
				}
			}
		}
		linkRecorded = true
		if len(state.replay) >= maxReplayEntries || len(state.links) >= maxReplayEntries {
			oldest := now.Add(replayWindow)
			for _, e := range state.replay {
				if e.exp.Before(oldest) {
					oldest = e.exp
				}
			}
			rejection = &Error{Code: CodeHandshakeRateLimited, RetryAfter: secondsAtLeastOne(oldest.Sub(now))}
			return nil
		}
		state.replay = append(state.replay, replayEntry{requester, nonce, now.Add(replayWindow)})
		if !continuing {
			state.links = append(state.links, expiring{linkID, now.Add(replayWindow)})
		}
		if denied {
			rejection = codeError(CodePeerDenied)
			return s.writeGuard(state)
		}
		var recent, mine []rateEntry
		for _, e := range state.rate {
			if now.Sub(e.t) < time.Minute {
				recent = append(recent, e)
				if e.device == requester {
					mine = append(mine, e)
				}
			}
		}
		var others []inFlightEntry
		for _, e := range state.inFlight {
			if !(e.instance == instance && e.link == linkID) {
				others = append(others, e)
			}
		}
		switch {
		case len(others) >= maxInFlight:
			first := others[0].exp
			for _, e := range others {
				if e.exp.Before(first) {
					first = e.exp
				}
			}
			rejection = &Error{Code: CodeHandshakeRateLimited, RetryAfter: secondsAtLeastOne(first.Sub(now))}
		case len(recent) >= maxHandshakesPerMinute:
			rejection = &Error{Code: CodeHandshakeRateLimited, RetryAfter: secondsAtLeastOne(recent[0].t.Add(time.Minute).Sub(now))}
		case len(mine) >= maxPerRequesterMinute:
			rejection = &Error{Code: CodeHandshakeRateLimited, RetryAfter: secondsAtLeastOne(mine[0].t.Add(time.Minute).Sub(now))}
		default:
			state.rate = append(state.rate, rateEntry{requester, now})
			state.inFlight = append(others, inFlightEntry{instance, linkID, now.Add(inFlightTTL)})
		}
		return s.writeGuard(state)
	})
	return rejection, linkRecorded, err
}

// releaseHello ends the in-flight entry of linkID in this instance.
func (s *Store) releaseHello(now time.Time, instance, linkID string) error {
	return s.Locked(func() error {
		state, err := s.readGuard(now)
		if err != nil {
			return err
		}
		kept := state.inFlight[:0]
		for _, e := range state.inFlight {
			if !(e.instance == instance && e.link == linkID) {
				kept = append(kept, e)
			}
		}
		if len(kept) == len(state.inFlight) {
			return nil
		}
		state.inFlight = kept
		return s.writeGuard(state)
	})
}
