package remoteaccess

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"syscall"
	"time"
)

// Store is the device-local remote-access state of one signed-in device
// (design §16): settings.json, peers.json, pin.json with pin.key,
// guard.json and the agent's status.json, all 0600 in a 0700 directory
// scoped by the device id. Read-modify-write runs under an exclusive flock
// shared by the running agent and the CLI.
type Store struct {
	Dir       string
	AccountID string
	DeviceID  string
}

// Requester states (design §7.13).
const (
	RequesterAllowed = "allowed"
	RequesterDenied  = "denied"
	RequesterKnown   = "known"
)

// Requester is one requester device this device has seen or decided on.
type Requester struct {
	State       string `json:"state"`
	Name        string `json:"name,omitempty"`
	Platform    string `json:"platform,omitempty"`
	Fingerprint string `json:"key_fingerprint,omitempty"`
	// Key is the signing key (b64u) the decision was made for: the key
	// pinned when `allow` or `deny` ran. An allow decision holds only
	// while the device still presents this key.
	Key       string `json:"key,omitempty"`
	DecidedAt string `json:"decided_at,omitempty"`
	SeenAt    string `json:"seen_at,omitempty"`
	// WaitingUntil is set while a handshake of this requester waits for a
	// local `allow` (auth "approval").
	WaitingUntil string `json:"waiting_until,omitempty"`
}

// Settings is settings.json.
type Settings struct {
	V               int                   `json:"v"`
	DeviceID        string                `json:"device_id"`
	RemoteAccess    bool                  `json:"remote_access"`
	SessionSync     bool                  `json:"session_sync"`
	DeviceName      string                `json:"device_name,omitempty"`
	AdvertSeq       int64                 `json:"advert_seq"`
	RevocationEpoch int64                 `json:"revocation_epoch"`
	ApprovalWait    *int                  `json:"approval_wait_seconds,omitempty"`
	Requesters      map[string]*Requester `json:"requesters"`
}

// DefaultApprovalWait is how long an unknown requester waits for a local
// `allow` when the PIN is off (design §7.13: at most 60 s).
const DefaultApprovalWait = 60

// ApprovalWaitDuration is the configured approval wait.
func (s *Settings) ApprovalWaitDuration() time.Duration {
	if s.ApprovalWait == nil {
		return DefaultApprovalWait * time.Second
	}
	return time.Duration(min(max(*s.ApprovalWait, 0), 60)) * time.Second
}

// OpenStore opens (and creates) the state directory below base.
func OpenStore(base, accountID, deviceID string) (*Store, error) {
	if !IsUUID(accountID) || !IsUUID(deviceID) {
		return nil, errors.New("invalid account or device id")
	}
	dir := filepath.Join(base, deviceID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	for _, path := range []string{base, dir} {
		info, err := os.Lstat(path)
		if err != nil {
			return nil, err
		}
		if !info.IsDir() || info.Mode().Perm()&0o077 != 0 {
			return nil, fmt.Errorf("%s must be a private directory (mode 0700)", path)
		}
	}
	return &Store{Dir: dir, AccountID: accountID, DeviceID: deviceID}, nil
}

// Locked runs fn under the store's exclusive lock.
func (s *Store) Locked(fn func() error) error {
	file, err := os.OpenFile(filepath.Join(s.Dir, "lock"), os.O_CREATE|os.O_RDONLY|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return err
	}
	defer file.Close()
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	defer syscall.Flock(int(file.Fd()), syscall.LOCK_UN)
	return fn()
}

// HoldAgentLock takes the lock that allows one running agent per device.
func (s *Store) HoldAgentLock() (func(), error) {
	file, err := os.OpenFile(filepath.Join(s.Dir, "agent.lock"), os.O_CREATE|os.O_RDONLY|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		file.Close()
		return nil, errors.New("another remote-access agent is already running for this device")
	}
	return func() { file.Close() }, nil
}

func (s *Store) path(name string) string { return filepath.Join(s.Dir, name) }

// readFile reads a private regular file; a missing file is (nil, nil).
func (s *Store) readFile(name string, limit int64) ([]byte, error) {
	file, err := os.OpenFile(s.path(name), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("%s must be a private regular file (mode 0600)", s.path(name))
	}
	return io.ReadAll(io.LimitReader(file, limit))
}

func (s *Store) writeFile(name string, data []byte) error {
	file, err := os.CreateTemp(s.Dir, "."+name+"-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	if err := file.Chmod(0o600); err != nil {
		file.Close()
		return err
	}
	_, writeErr := file.Write(data)
	syncErr := file.Sync()
	closeErr := file.Close()
	if err := errors.Join(writeErr, syncErr, closeErr); err != nil {
		return err
	}
	return os.Rename(file.Name(), s.path(name))
}

func (s *Store) readJSON(name string, value any) (bool, error) {
	data, err := s.readFile(name, 4*1024*1024)
	if err != nil || data == nil {
		return false, err
	}
	if err := json.Unmarshal(data, value); err != nil {
		return false, fmt.Errorf("%s is corrupt", s.path(name))
	}
	return true, nil
}

func (s *Store) writeJSON(name string, value any) error {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	return s.writeFile(name, append(data, '\n'))
}

// stamp identifies a file version for change polling.
func (s *Store) stamp(name string) string {
	info, err := os.Lstat(s.path(name))
	if err != nil {
		return ""
	}
	return fmt.Sprintf("%d/%d/%d", info.ModTime().UnixNano(), info.Size(), info.Sys().(*syscall.Stat_t).Ino)
}

// ErrForeignSettings means settings.json is damaged or belongs to another
// device. It is never replaced by defaults, which would turn Remote Access
// on and drop the deny list: the user moves it away.
var ErrForeignSettings = errors.New("settings.json is damaged or belongs to another device; " +
	"move it away to start over (its allow and deny lists are then lost)")

// ReadSettings reads settings.json; a missing file yields the defaults
// (Remote Access on, Session Sync off), a foreign or damaged one an error.
func (s *Store) ReadSettings() (*Settings, error) {
	settings := &Settings{}
	found, err := s.readJSON("settings.json", settings)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", s.path("settings.json"), err)
	}
	if !found {
		settings = &Settings{V: 1, DeviceID: s.DeviceID, RemoteAccess: true}
	} else if settings.V != 1 || settings.DeviceID != s.DeviceID {
		return nil, fmt.Errorf("%s: %w", s.path("settings.json"), ErrForeignSettings)
	}
	if settings.Requesters == nil {
		settings.Requesters = map[string]*Requester{}
	}
	if !settings.RemoteAccess {
		settings.SessionSync = false
	}
	return settings, nil
}

// UpdateSettings applies fn to settings.json under the lock.
func (s *Store) UpdateSettings(fn func(*Settings) error) (*Settings, error) {
	var result *Settings
	err := s.Locked(func() error {
		settings, err := s.ReadSettings()
		if err != nil {
			return err
		}
		if err := fn(settings); err != nil {
			return err
		}
		if !settings.RemoteAccess {
			settings.SessionSync = false
		}
		result = settings
		return s.writeJSON("settings.json", settings)
	})
	return result, err
}

// SortedRequesters lists the requester records by id.
func (s *Settings) SortedRequesters() []string {
	ids := make([]string, 0, len(s.Requesters))
	for id := range s.Requesters {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}

// PeerPin is one entry of peers.json (protocol §10.9).
type PeerPin struct {
	Key             string         `json:"key"`
	Platform        string         `json:"platform"`
	Source          string         `json:"source"`
	Confirmed       bool           `json:"confirmed"`
	PinSeen         bool           `json:"pin_seen"`
	Advert          map[string]any `json:"advert,omitempty"`
	AdvertSignature string         `json:"advert_signature,omitempty"`
	AdvertSeq       int64          `json:"advert_seq"`
	FirstSeen       string         `json:"first_seen"`
}

type peersFile struct {
	V        int                 `json:"v"`
	DeviceID string              `json:"device_id"`
	Peers    map[string]*PeerPin `json:"peers"`
}

func (s *Store) readPeers() (*peersFile, error) {
	peers := &peersFile{}
	found, err := s.readJSON("peers.json", peers)
	if err != nil {
		return nil, err
	}
	if !found || peers.V != 1 || peers.DeviceID != s.DeviceID {
		peers = &peersFile{V: 1, DeviceID: s.DeviceID}
	}
	if peers.Peers == nil {
		peers.Peers = map[string]*PeerPin{}
	}
	return peers, nil
}

// Peer returns the pin of deviceID, or nil.
func (s *Store) Peer(deviceID string) (*PeerPin, error) {
	var pin *PeerPin
	err := s.Locked(func() error {
		peers, err := s.readPeers()
		if err == nil {
			pin = peers.Peers[deviceID]
		}
		return err
	})
	return pin, err
}

// PinPeerFromDirectory pins a key learnt from the account device list
// (trust on first use). A different key for a pinned id is
// PEER_KEY_CHANGED for ever.
func (s *Store) PinPeerFromDirectory(deviceID, key, platform string, now time.Time) (*PeerPin, error) {
	if _, ok := DecodeB64u(key, 32); !ok {
		return nil, codeError(CodePeerUnknown)
	}
	var pin *PeerPin
	err := s.Locked(func() error {
		peers, err := s.readPeers()
		if err != nil {
			return err
		}
		if existing := peers.Peers[deviceID]; existing != nil {
			if existing.Key != key {
				return codeError(CodePeerKeyChanged)
			}
			pin = existing
			return nil
		}
		pin = &PeerPin{Key: key, Platform: platform, Source: "directory", FirstSeen: Timestamp(now)}
		peers.Peers[deviceID] = pin
		return s.writeJSON("peers.json", peers)
	})
	return pin, err
}

// UpdatePeer applies fn to an existing pin.
func (s *Store) UpdatePeer(deviceID string, fn func(*PeerPin)) error {
	return s.Locked(func() error {
		peers, err := s.readPeers()
		if err != nil {
			return err
		}
		pin := peers.Peers[deviceID]
		if pin == nil {
			return nil
		}
		fn(pin)
		return s.writeJSON("peers.json", peers)
	})
}

// AgentStatus is status.json, written by the running agent for the CLI.
type AgentStatus struct {
	PID       int          `json:"pid"`
	State     string       `json:"state"`
	Since     string       `json:"since"`
	UpdatedAt string       `json:"updated_at"`
	Error     string       `json:"error,omitempty"`
	Instance  string       `json:"instance_id"`
	Links     []LinkStatus `json:"links"`
}

// LinkStatus describes one inbound link.
type LinkStatus struct {
	LinkID      string   `json:"link_id"`
	RequesterID string   `json:"requester_device_id"`
	Name        string   `json:"requester_name,omitempty"`
	Platform    string   `json:"requester_platform,omitempty"`
	Auth        string   `json:"auth"`
	Tier        string   `json:"tier"`
	OpenedAt    string   `json:"opened_at"`
	Channels    []string `json:"channels"`
}

// WriteStatus stores the agent status.
func (s *Store) WriteStatus(status *AgentStatus) error { return s.writeJSON("status.json", status) }

// ReadStatus reads the last agent status, or nil.
func (s *Store) ReadStatus() (*AgentStatus, error) {
	status := &AgentStatus{}
	found, err := s.readJSON("status.json", status)
	if err != nil || !found {
		return nil, err
	}
	return status, nil
}
