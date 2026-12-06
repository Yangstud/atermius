package remoteaccess

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"syscall"
)

// Session Sync on a headless device: every MCP process of this user
// writes its open sessions to sessions/<pid>.json in the device's state
// directory, and the running agent reports the union (design §7.4). The
// files hold only what the state plane may carry: ids, protocol, kind,
// state and start time; never host names, addresses or users.

var sessionFileName = regexp.MustCompile(`^([1-9][0-9]{0,9})\.json$`)

type localSessionFile struct {
	V        int                 `json:"v"`
	PID      int                 `json:"pid"`
	Sessions []localSessionEntry `json:"sessions"`
}

type localSessionEntry struct {
	SessionID string `json:"session_id"`
	Protocol  string `json:"protocol"`
	Kind      string `json:"kind"`
	State     string `json:"state"`
	StartedAt string `json:"started_at"`
	VaultID   string `json:"vault_id,omitempty"`
	HostID    string `json:"host_id,omitempty"`
}

func (s *Store) sessionsDir() (string, error) {
	dir := filepath.Join(s.Dir, "sessions")
	// Mkdir, not MkdirAll: a state directory removed by `account logout`
	// is never recreated from here.
	if err := os.Mkdir(dir, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
		return "", err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0o077 != 0 {
		return "", errors.New("the sessions directory must be private (mode 0700)")
	}
	return dir, nil
}

// WriteLocalSessions stores the sessions of process pid; an empty list
// removes its file.
func (s *Store) WriteLocalSessions(pid int, sessions []SessionEntry) error {
	dir, err := s.sessionsDir()
	if err != nil {
		return err
	}
	path := filepath.Join(dir, strconv.Itoa(pid)+".json")
	if len(sessions) == 0 {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	file := localSessionFile{V: 1, PID: pid}
	for _, entry := range sessions {
		file.Sessions = append(file.Sessions, localSessionEntry{
			SessionID: entry.SessionID, Protocol: entry.Protocol, Kind: entry.Kind, State: entry.State,
			StartedAt: Timestamp(entry.StartedAt), VaultID: entry.VaultID, HostID: entry.HostID,
		})
	}
	data, err := json.Marshal(file)
	if err != nil {
		return err
	}
	sub := &Store{Dir: dir, AccountID: s.AccountID, DeviceID: s.DeviceID}
	return sub.writeFile(strconv.Itoa(pid)+".json", data)
}

func processAlive(pid int) bool {
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

// LocalSessions merges the session files of running processes and removes
// the files of processes that are gone.
func (s *Store) LocalSessions() []SessionEntry {
	dir, err := s.sessionsDir()
	if err != nil {
		return nil
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	sub := &Store{Dir: dir, AccountID: s.AccountID, DeviceID: s.DeviceID}
	var result []SessionEntry
	for _, item := range entries {
		match := sessionFileName.FindStringSubmatch(item.Name())
		if match == nil {
			continue
		}
		pid, _ := strconv.Atoi(match[1])
		if !processAlive(pid) {
			_ = os.Remove(filepath.Join(dir, item.Name()))
			continue
		}
		file := localSessionFile{}
		if found, err := sub.readJSON(item.Name(), &file); err != nil || !found || file.V != 1 || file.PID != pid {
			continue
		}
		for _, entry := range file.Sessions {
			started, ok := ParseTimestamp(entry.StartedAt)
			if !ok {
				continue
			}
			result = append(result, SessionEntry{
				SessionID: entry.SessionID, Protocol: entry.Protocol, Kind: entry.Kind, State: entry.State,
				StartedAt: started, VaultID: entry.VaultID, HostID: entry.HostID,
			})
		}
	}
	sort.Slice(result, func(i, j int) bool {
		if !result[i].StartedAt.Equal(result[j].StartedAt) {
			return result[i].StartedAt.Before(result[j].StartedAt)
		}
		return result[i].SessionID < result[j].SessionID
	})
	return result
}
