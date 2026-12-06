package remoteaccess

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"time"
)

// Account is the signed-in CLI device as remote access needs it: the
// server origin, the bearer session and the device identity handed over
// by the approving device (atermius-cli-access-v1).
type Account struct {
	Server    string
	Token     string
	AccountID string
	DeviceID  string
	Signer    ed25519.PrivateKey
	HTTP      *http.Client
}

// NewAccount validates the identity of a stored CLI session.
func NewAccount(server, token, accountID string, device map[string]string, client *http.Client) (*Account, error) {
	deviceID := device["device_id"]
	if !IsUUID(accountID) || !IsUUID(deviceID) {
		return nil, errors.New("the saved account session has no device identity; run account logout and account login again")
	}
	secret, ok := DecodeB64u(device["signing_secret"], ed25519.PrivateKeySize)
	if !ok {
		return nil, errors.New("the saved account session has no signing key; run account logout and account login again")
	}
	signer := ed25519.PrivateKey(secret)
	public, ok := DecodeB64u(device["signing_public"], ed25519.PublicKeySize)
	if !ok || !bytes.Equal(public, signer.Public().(ed25519.PublicKey)) ||
		!bytes.Equal(ed25519.NewKeyFromSeed(signer.Seed()), signer) {
		wipe(secret)
		return nil, errors.New("the saved device signing key is inconsistent")
	}
	if client == nil {
		client = &http.Client{Timeout: 15 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}}
	}
	return &Account{Server: server, Token: token, AccountID: accountID, DeviceID: deviceID, Signer: signer, HTTP: client}, nil
}

// APIError is a non-2xx answer of the account server.
type APIError struct {
	Status     int
	Code       string
	RetryAfter time.Duration
}

func (e *APIError) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("Atermius server refused the request: %s (HTTP %d)", e.Code, e.Status)
	}
	return fmt.Sprintf("Atermius server refused the request (HTTP %d)", e.Status)
}

// Call sends one authenticated JSON request.
func (a *Account) Call(ctx context.Context, method, path string, body, result any) error {
	var input io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			return err
		}
		input = bytes.NewReader(encoded)
	}
	request, err := http.NewRequestWithContext(ctx, method, a.Server+path, input)
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+a.Token)
	request.Header.Set("Accept", "application/json")
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	// Without these markers the server would treat this device as an old
	// client and drop its capability report.
	request.Header.Set("X-Atermius-Capability-Marker", "v2")
	request.Header.Set("X-Atermius-Redaction-Marker", "v1")
	response, err := a.HTTP.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	reader := io.LimitReader(response.Body, 8*1024*1024)
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		apiErr := &APIError{Status: response.StatusCode}
		if seconds, err := strconv.Atoi(response.Header.Get("Retry-After")); err == nil && seconds > 0 && seconds <= 86400 {
			apiErr.RetryAfter = time.Duration(seconds) * time.Second
		}
		var envelope struct {
			Error struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		if json.NewDecoder(reader).Decode(&envelope) == nil && codePattern.MatchString(envelope.Error.Code) {
			apiErr.Code = envelope.Error.Code
		}
		return apiErr
	}
	if result == nil {
		return nil
	}
	decoder := json.NewDecoder(reader)
	decoder.UseNumber()
	return decoder.Decode(result)
}

// AccountDevices lists the account's devices (GET /api/v1/devices).
func (a *Account) AccountDevices(ctx context.Context) ([]AccountDevice, error) {
	var reply struct {
		Devices []map[string]any `json:"devices"`
	}
	if err := a.Call(ctx, http.MethodGet, "/api/v1/devices", nil, &reply); err != nil {
		return nil, err
	}
	devices := make([]AccountDevice, 0, len(reply.Devices))
	for _, item := range reply.Devices {
		id, _ := item["device_id"].(string)
		key, _ := item["signing_public_key"].(string)
		if !IsUUID(id) || key == "" {
			continue
		}
		device := AccountDevice{DeviceID: id, SigningKey: key, Platform: "unknown", Active: item["status"] == "active"}
		var activityName string
		if activity, ok := item["activity"].(map[string]any); ok {
			if platform, ok := activity["platform"].(string); ok && platforms[platform] {
				device.Platform = platform
			}
			activityName, _ = activity["device_name"].(string)
		}
		name, _ := item["name"].(string)
		// Names come from the server and reach logs and terminals: no
		// control characters or line breaks.
		device.Name = cleanName(activityName, cleanName(name, id))
		devices = append(devices, device)
	}
	return devices, nil
}

// RemoteDevice is one entry of GET /api/v1/remote/devices.
type RemoteDevice struct {
	DeviceID        string           `json:"device_id"`
	Self            bool             `json:"self"`
	Name            string           `json:"name"`
	Platform        string           `json:"platform"`
	Online          bool             `json:"online"`
	Accepting       bool             `json:"accepting"`
	Advert          map[string]any   `json:"advert"`
	AdvertSignature string           `json:"advert_signature"`
	Sessions        []map[string]any `json:"sessions"`
}

// RemoteDevices lists the devices with an advert.
func (a *Account) RemoteDevices(ctx context.Context) ([]RemoteDevice, error) {
	var reply struct {
		Devices []RemoteDevice `json:"devices"`
	}
	if err := a.Call(ctx, http.MethodGet, "/api/v1/remote/devices", nil, &reply); err != nil {
		return nil, err
	}
	for i := range reply.Devices {
		reply.Devices[i].Name = cleanName(reply.Devices[i].Name, reply.Devices[i].DeviceID)
	}
	return reply.Devices, nil
}
