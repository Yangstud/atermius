package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestAccountCommandsCompleteDeviceLogin(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	pollCode := strings.Repeat("p", 43)
	token := "atcli_" + strings.Repeat("s", 43)
	var polls atomic.Int32
	var revoked atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case accountAPI + "/start":
			json.NewEncoder(w).Encode(deviceGrant{
				DeviceCode: pollCode, UserCode: "ABCD-E346", VerificationURI: "/settings/device-login",
				ExpiresIn: 30, Interval: 1,
			})
		case accountAPI + "/poll":
			var body map[string]string
			if err := json.NewDecoder(request.Body).Decode(&body); err != nil || body["device_code"] != pollCode {
				t.Error("poll did not send the private device code")
			}
			if polls.Add(1) == 1 {
				w.WriteHeader(http.StatusAccepted)
				return
			}
			json.NewEncoder(w).Encode(accountSession{
				AccessToken: token, Username: "operator@example.test", AccountID: "account-id",
				ExpiresAt: time.Now().Add(time.Hour).Unix(),
			})
		case accountAPI + "/session":
			if request.Header.Get("Authorization") != "Bearer "+token || revoked.Load() {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			if request.Method == http.MethodDelete {
				revoked.Store(true)
				w.WriteHeader(http.StatusNoContent)
				return
			}
			json.NewEncoder(w).Encode(accountSession{Username: "operator@example.test"})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()

	var output bytes.Buffer
	if err := accountCommand([]string{"login", "--server", server.URL, "--name", "Build terminal"}, &output); err != nil {
		t.Fatal(err)
	}
	if logs := output.String(); !strings.Contains(logs, "ABCD-E346") ||
		!strings.Contains(logs, server.URL+"/settings/device-login") ||
		strings.Contains(logs, token) || strings.Contains(logs, pollCode) {
		t.Fatal("login did not print the public instructions safely")
	}
	credentialPath := filepath.Join(os.Getenv("XDG_CONFIG_HOME"), name, "account", "session.json")
	if info, err := os.Stat(credentialPath); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatal("the credentials file must have mode 0600")
	}
	output.Reset()
	if err := accountCommand([]string{"status"}, &output); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(output.String(), "operator@example.test") || strings.Contains(output.String(), token) {
		t.Fatal("status did not identify the signed-in account safely")
	}
	if err := accountCommand([]string{"logout"}, &output); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(credentialPath); !os.IsNotExist(err) || !revoked.Load() {
		t.Fatal("logout must remove the cached credential and revoke the server session")
	}
}
