package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/aterm-project/atermius/tools/atermius-mcp-linux/sshcore"
	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

type cloudAccess struct {
	Format        string            `json:"format"`
	AccountID     string            `json:"account_id"`
	ServerSpaceID string            `json:"server_space_id"`
	Device        map[string]string `json:"device"`
	Vaults        []struct {
		ID   string `json:"vault_id"`
		Keys []struct {
			Epoch      string `json:"key_epoch"`
			Membership string `json:"membership_version"`
			Key        string `json:"key"`
		} `json:"keys"`
	} `json:"vaults"`
}

func storedCloudAccount() (accountSession, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return accountSession{}, err
	}
	return loadAccountSession(filepath.Join(dir, name, "account", "session.json"))
}

func cloudJSON(ctx context.Context, session accountSession, method, path string, body, result any) error {
	var input io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			return err
		}
		input = bytes.NewReader(encoded)
	}
	request, err := http.NewRequestWithContext(ctx, method, session.Server+path, input)
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+session.AccessToken)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("X-Atermius-Capability-Marker", "v2")
	request.Header.Set("X-Atermius-Redaction-Marker", "v1")
	response, err := accountHTTP.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return fmt.Errorf("Atermius account request failed (HTTP %d)", response.StatusCode)
	}
	if result == nil {
		return nil
	}
	decoder := json.NewDecoder(io.LimitReader(response.Body, 8*1024*1024))
	decoder.UseNumber()
	return decoder.Decode(result)
}

type cloudRecords map[string]map[string]any

func canonicalCloud(value any) ([]byte, error) {
	// Protocol objects use ASCII keys, integral counters, and Unicode strings.
	// encoding/json sorts map keys. Disable HTML escaping to match JCS.
	var output bytes.Buffer
	encoder := json.NewEncoder(&output)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		return nil, err
	}
	return bytes.TrimSpace(output.Bytes()), nil
}

func stringField(row map[string]any, key string) string {
	value, _ := row[key].(string)
	return value
}

func decodeCloud(value string) ([]byte, error) {
	return base64.RawURLEncoding.DecodeString(value)
}

func decryptCloudRecord(access *cloudAccess, vaultKey []byte, envelope map[string]any, authorKey string) (map[string]any, error) {
	header, ok := envelope["header"].(map[string]any)
	if !ok || stringField(header, "server_space_id") != access.ServerSpaceID {
		return nil, errors.New("invalid encrypted record context")
	}
	signature, err := decodeCloud(stringField(envelope, "signature"))
	if err != nil {
		return nil, err
	}
	author, err := decodeCloud(authorKey)
	if err != nil || len(author) != ed25519.PublicKeySize {
		return nil, errors.New("invalid record author")
	}
	unsigned := map[string]any{"header": header, "nonce": envelope["nonce"], "ciphertext": envelope["ciphertext"]}
	encoded, err := canonicalCloud(unsigned)
	if err != nil || !ed25519.Verify(author, encoded, signature) {
		return nil, errors.New("encrypted record signature is invalid")
	}
	salt, err := decodeCloud(stringField(header, "kdf_salt"))
	if err != nil || len(salt) != 32 {
		return nil, errors.New("invalid record salt")
	}
	info, err := canonicalCloud([]any{"atermius", "record", 1, header["vault_id"], header["record_id"], header["revision_id"]})
	if err != nil {
		return nil, err
	}
	key := make([]byte, 32)
	if _, err := io.ReadFull(hkdf.New(sha256.New, vaultKey, salt, info), key); err != nil {
		return nil, err
	}
	defer clear(key)
	aead, err := chacha20poly1305.NewX(key)
	if err != nil {
		return nil, err
	}
	nonce, err := decodeCloud(stringField(envelope, "nonce"))
	if err != nil || len(nonce) != aead.NonceSize() {
		return nil, errors.New("invalid record nonce")
	}
	ciphertext, err := decodeCloud(stringField(envelope, "ciphertext"))
	if err != nil {
		return nil, err
	}
	additional, err := canonicalCloud(header)
	if err != nil {
		return nil, err
	}
	plaintext, err := aead.Open(nil, nonce, ciphertext, additional)
	if err != nil {
		return nil, errors.New("record authentication failed")
	}
	defer clear(plaintext)
	var record map[string]any
	if err := json.Unmarshal(plaintext, &record); err != nil {
		return nil, err
	}
	if record["id"] != header["record_id"] {
		return nil, errors.New("record identity mismatch")
	}
	return record, nil
}

func readCloudRecords(ctx context.Context, session accountSession) (cloudRecords, error) {
	if session.Access == nil {
		return nil, errors.New("sign in again with the updated CLI to receive approved workspace access")
	}
	var devices struct {
		Devices []struct {
			ID  string `json:"device_id"`
			Key string `json:"signing_public_key"`
		} `json:"devices"`
	}
	if err := cloudJSON(ctx, session, "GET", "/api/v1/devices", nil, &devices); err != nil {
		return nil, err
	}
	authors := map[string]string{}
	for _, device := range devices.Devices {
		authors[device.ID] = device.Key
	}
	records := cloudRecords{}
	for _, vault := range session.Access.Vaults {
		var vaultDevices struct {
			Devices []struct {
				ID  string `json:"device_id"`
				Key string `json:"signing_public_key"`
			} `json:"devices"`
		}
		if err := cloudJSON(ctx, session, "GET", "/api/v1/vaults/"+url.PathEscape(vault.ID)+"/devices", nil, &vaultDevices); err != nil {
			return nil, err
		}
		for _, device := range vaultDevices.Devices {
			authors[device.ID] = device.Key
		}
		var snapshot struct {
			ID string `json:"snapshot_id"`
		}
		if err := cloudJSON(ctx, session, "POST", "/api/v1/vaults/"+url.PathEscape(vault.ID)+"/snapshots", map[string]any{}, &snapshot); err != nil {
			return nil, err
		}
		cursor := ""
		for {
			var page struct {
				Manifest []struct {
					Envelope map[string]any `json:"envelope"`
					Deleted  bool           `json:"deleted"`
				} `json:"manifest"`
				More   bool   `json:"has_more"`
				Cursor string `json:"next_page_cursor"`
			}
			path := "/api/v1/snapshots/" + url.PathEscape(snapshot.ID) + "?limit=200"
			if cursor != "" {
				path += "&page_cursor=" + url.QueryEscape(cursor)
			}
			if err := cloudJSON(ctx, session, "GET", path, nil, &page); err != nil {
				return nil, err
			}
			for _, item := range page.Manifest {
				if item.Envelope == nil {
					continue
				}
				header, _ := item.Envelope["header"].(map[string]any)
				if stringField(header, "operation") == "delete" || item.Deleted {
					continue
				}
				if stringField(header, "vault_id") != vault.ID {
					return nil, errors.New("record belongs to a different vault")
				}
				var key []byte
				for _, epoch := range vault.Keys {
					if epoch.Epoch == fmt.Sprint(header["key_epoch"]) && epoch.Membership == fmt.Sprint(header["membership_version"]) {
						key, _ = decodeCloud(epoch.Key)
						break
					}
				}
				if len(key) != 32 {
					return nil, errors.New("the terminal is missing a vault epoch key")
				}
				record, err := decryptCloudRecord(session.Access, key, item.Envelope, authors[stringField(header, "device_id")])
				clear(key)
				if err != nil {
					return nil, err
				}
				records[vault.ID+"/"+stringField(record, "id")] = record
			}
			if !page.More {
				break
			}
			if page.Cursor == "" || page.Cursor == cursor {
				return nil, errors.New("invalid snapshot continuation")
			}
			cursor = page.Cursor
		}
	}
	return records, nil
}

func (records cloudRecords) hosts() []string {
	var result []string
	counts := map[string]int{}
	for _, record := range records {
		if stringField(record, "type") == "host" &&
			(stringField(record, "protocol") == "" || stringField(record, "protocol") == "ssh") {
			counts[stringField(record, "name")]++
		}
	}
	for id, record := range records {
		name := stringField(record, "name")
		if stringField(record, "type") != "host" ||
			(stringField(record, "protocol") != "" && stringField(record, "protocol") != "ssh") {
			continue
		}
		if counts[name] > 1 {
			name += " [" + id + "]"
		}
		result = append(result, name)
	}
	sort.Strings(result)
	return result
}

func (records cloudRecords) target(ctx context.Context, hostName string) (settings, string, error) {
	var host map[string]any
	var scope string
	for key, record := range records {
		matches := stringField(record, "name") == hostName ||
			key == hostName || stringField(record, "name")+" ["+key+"]" == hostName
		if stringField(record, "type") == "host" && matches {
			if host != nil {
				return settings{}, "", errors.New("host name is ambiguous; use its record ID")
			}
			host = record
			scope = strings.SplitN(key, "/", 2)[0] + "/"
		}
	}
	if host == nil {
		return settings{}, "", errors.New("unknown account host")
	}
	login, _ := host["login"].(map[string]any)
	credential := records[scope+stringField(host, "credential_id")]
	if login == nil && credential == nil {
		group := records[scope+stringField(host, "group_id")]
		credential = records[scope+stringField(group, "default_credential_id")]
	}
	if login == nil {
		login = credential
	}
	user := stringField(host, "username")
	if value := stringField(credential, "username"); value != "" {
		user = value
	}
	port := 22
	if value, ok := host["port"].(float64); ok {
		port = int(value)
	}
	target := sshcore.Target{Host: stringField(host, "address"), User: user, Port: port, ConnectTimeout: 10}
	source, via := hostConnectionSource(host, records.selfDevice())
	if source == sourceServer {
		// No silent fallback to a direct connection (design §13.3).
		return settings{}, "", errors.New("this host's Connection Source is Server (Server Sync), which the " +
			"headless tool does not offer; set it to Local or a device in Atermius to use it here")
	}
	target.Via = via
	if _, err := target.Normalize(); err != nil {
		return settings{}, "", err
	}
	if stringField(host, "jump_host_id") != "" {
		return settings{}, "", errors.New("this host requires a saved jump host")
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		return settings{}, "", err
	}
	dir = filepath.Join(dir, name, "account", "ssh", stringField(host, "id"))
	if err = os.MkdirAll(dir, 0700); err != nil {
		return settings{}, "", err
	}
	target.KnownHosts = filepath.Join(dir, "known_hosts")
	var scanned []byte
	if target.Via != "" {
		// The host is reached from the source device's network.
		scanCtx, cancel := context.WithTimeout(ctx, 45*time.Second)
		defer cancel()
		scanned, err = scanHostKeysVia(scanCtx, target.Via, target.Host, port)
		if err != nil {
			return settings{}, "", fmt.Errorf("could not obtain the saved host public key through device %s: %w", target.Via, err)
		}
	} else {
		scanCtx, cancel := context.WithTimeout(ctx, 10*1e9)
		defer cancel()
		scanned, err = exec.CommandContext(scanCtx, "ssh-keyscan", "-T", "8", "-p", strconv.Itoa(port), "--", target.Host).Output()
		if err != nil {
			return settings{}, "", errors.New("could not obtain the saved host public key")
		}
	}
	var localTrust ssh.HostKeyCallback
	if userHome, err := os.UserHomeDir(); err == nil {
		localTrust, _ = knownhosts.New(filepath.Join(userHome, ".ssh", "known_hosts"))
	}
	var trusted []string
	for _, line := range strings.Split(string(scanned), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 3 {
			continue
		}
		public, _, _, _, err := ssh.ParseAuthorizedKey([]byte(strings.Join(fields[1:], " ")))
		if err != nil {
			continue
		}
		approved := records.hostKeyTrusted(scope, target.Host, port, public, localTrust)
		if approved {
			trusted = append(trusted, line)
		}
	}
	if len(trusted) == 0 {
		return settings{}, "", errors.New("saved host key does not match the remote host")
	}
	if err = os.WriteFile(target.KnownHosts, []byte(strings.Join(trusted, "\n")+"\n"), 0600); err != nil {
		return settings{}, "", err
	}
	password := stringField(login, "password")
	if password == "" {
		password = stringField(login, "secret")
	}
	if private := stringField(login, "private_key"); private != "" {
		target.Identity = filepath.Join(dir, "identity")
		target.KeyAuthentication = true
		if err = os.WriteFile(target.Identity, []byte(private), 0600); err != nil {
			return settings{}, "", err
		}
		password = stringField(login, "passphrase")
	}
	return settings{target: target, vaultID: strings.TrimSuffix(scope, "/"), hostID: stringField(host, "id")}, password, nil
}

// Account-backed destinations inherit the account's host access directly.
func accountDestinations(ctx context.Context) (cloudRecords, error) {
	session, err := storedCloudAccount()
	if err != nil {
		return nil, err
	}
	return readCloudRecords(ctx, session)
}

func accountHostsAvailable() bool {
	session, err := storedCloudAccount()
	return err == nil && session.Access != nil
}

func (records cloudRecords) hostDescriptions() []map[string]any {
	var hosts []map[string]any
	for id, host := range records {
		if stringField(host, "type") != "host" {
			continue
		}
		scope := strings.SplitN(id, "/", 2)[0] + "/"
		var pins []string
		for key, known := range records {
			if strings.HasPrefix(key, scope) && stringField(known, "type") == "knownHost" &&
				stringField(known, "host") == stringField(host, "address") &&
				fmt.Sprint(known["port"]) == fmt.Sprint(host["port"]) {
				pins = append(pins, stringField(known, "state")+" "+stringField(known, "fingerprint"))
			}
		}
		description := map[string]any{
			"id": id, "name": host["name"], "address": host["address"],
			"port": host["port"], "username": host["username"], "host_keys": pins,
		}
		switch source, via := hostConnectionSource(host, records.selfDevice()); source {
		case sourceDevice:
			description["via_device"] = via
		case sourceServer:
			description["connection_source"] = "server (not available here)"
		}
		hosts = append(hosts, description)
	}
	return hosts
}

// hostKeyTrusted decides one scanned host key. Vault knownHost records for
// this host, port and fingerprint decide when there are any (a revoked one
// wins); only without a Vault decision does ~/.ssh/known_hosts count.
func (records cloudRecords) hostKeyTrusted(scope, host string, port int, public ssh.PublicKey,
	localTrust ssh.HostKeyCallback) bool {
	fingerprint := ssh.FingerprintSHA256(public)
	approved, decided := false, false
	for key, known := range records {
		if !strings.HasPrefix(key, scope) || stringField(known, "type") != "knownHost" ||
			stringField(known, "host") != host || fmt.Sprint(known["port"]) != strconv.Itoa(port) ||
			stringField(known, "fingerprint") != fingerprint {
			continue
		}
		decided = true
		switch stringField(known, "state") {
		case "revoked":
			return false
		case "trusted":
			approved = true
		}
	}
	if decided || localTrust == nil {
		return approved
	}
	remote := &net.TCPAddr{IP: net.ParseIP(host), Port: port}
	return localTrust(net.JoinHostPort(host, strconv.Itoa(port)), remote, public) == nil
}
