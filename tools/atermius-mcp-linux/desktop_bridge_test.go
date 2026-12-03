package main

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func desktopTestToken(fill byte) string {
	return base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{fill}, 32))
}

func writeDesktopTestToken(t *testing.T, file, token string) {
	t.Helper()
	data, err := json.Marshal(map[string]any{"v": 1, "token": token})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, data, 0600); err != nil {
		t.Fatal(err)
	}
}

func TestDesktopHTTPRelayAndTokenRotation(t *testing.T) {
	var token atomic.Value
	token.Store(desktopTestToken(1))
	fixture := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/mcp" || r.Header.Get("Authorization") != "Bearer "+token.Load().(string) || r.Header.Get("Cookie") != "" {
			http.Error(w, "bad upstream authorization or route", http.StatusForbidden)
			return
		}
		if r.Header.Get("Mcp-Protocol-Version") != "2026-07-28" || r.Header.Get("Mcp-Method") == "" {
			http.Error(w, "missing MCP metadata", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Mcp-Session-Id", "desktop-session")
		_, _ = io.Copy(w, r.Body)
	}))
	defer fixture.Close()
	file := filepath.Join(t.TempDir(), "mcp-token-v1.json")
	writeDesktopTestToken(t, file, token.Load().(string))
	pool := newSessionPool()
	defer pool.close()
	handler := httpHandler(daemonConfig{
		Token: "daemon-token", DesktopMCP: &desktopConfig{URL: fixture.URL + "/mcp", TokenFile: file},
	}, pool)
	for i, method := range []string{"tools/list", "tools/call", "resources/read", "prompts/get"} {
		if i == 1 {
			token.Store(desktopTestToken(2))
			writeDesktopTestToken(t, file, token.Load().(string))
		}
		body := `{"jsonrpc":"2.0","id":"request","method":"` + method + `","params":{"name":"ui_snapshot"}}`
		r := httptest.NewRequest("POST", desktopMCPPath, strings.NewReader(body))
		r.Header.Set("Mcp-Protocol-Version", "2026-07-28")
		r.Header.Set("Mcp-Method", method)
		r.Header.Set("Cookie", "must-not-be-forwarded")
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, r)
		if response.Code != http.StatusUnauthorized {
			t.Fatalf("desktop route accepted an unauthenticated request: %d", response.Code)
		}
		r.Header.Set("Authorization", "Bearer daemon-token")
		response = httptest.NewRecorder()
		handler.ServeHTTP(response, r)
		if response.Code != http.StatusOK || response.Body.String() != body || response.Header().Get("Mcp-Session-Id") != "desktop-session" {
			t.Fatalf("%s did not pass through: %d %s", method, response.Code, response.Body)
		}
	}
}

func TestDesktopStdioRelayKeepsSessionAndProtocol(t *testing.T) {
	token := desktopTestToken(3)
	entered := make(chan string, 4)
	fixture := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var message desktopMessage
		if err := json.NewDecoder(r.Body).Decode(&message); err != nil || r.Header.Get("Authorization") != "Bearer "+token {
			http.Error(w, "invalid forwarded request", http.StatusBadRequest)
			return
		}
		var result any
		switch message.Method {
		case "initialize":
			w.Header().Set("Mcp-Session-Id", "desktop-session")
			result = map[string]any{"protocolVersion": "2025-06-18"}
		case "tools/call":
			if r.Header.Get("Mcp-Protocol-Version") != "2025-06-18" || r.Header.Get("Mcp-Session-Id") != "desktop-session" {
				t.Error("missing negotiated version or session identifier")
			}
			result = map[string]any{"tool": message.Params.Name}
		case "prompts/get":
			if r.Header.Get("Mcp-Protocol-Version") != "2026-07-28" || r.Header.Get("Mcp-Method") != message.Method || r.Header.Get("Mcp-Name") != message.Params.Name {
				t.Error("missing modern method headers")
			}
			result = map[string]any{"prompt": message.Params.Name}
		case "notifications/cancelled":
			entered <- message.Method
			w.WriteHeader(http.StatusAccepted)
			return
		}
		var id any
		if err := json.Unmarshal(message.ID, &id); err != nil {
			t.Error(err)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": id, "result": result})
	}))
	defer fixture.Close()
	endpoint, err := desktopEndpoint(fixture.URL + "/mcp")
	if err != nil {
		t.Fatal(err)
	}
	bridge := newDesktopBridge(endpoint, "", token)
	defer bridge.client.CloseIdleConnections()
	in, input := io.Pipe()
	output, out := io.Pipe()
	defer input.Close()
	defer output.Close()
	done := make(chan error, 1)
	go func() {
		done <- desktopStdio(t.Context(), bridge, in, out)
		_ = out.Close()
	}()
	read := bufio.NewReader(output)
	for _, step := range []struct{ frame, want string }{
		{`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`, `"protocolVersion":"2025-06-18"`},
		{`{"jsonrpc":"2.0","id":"\u4f60","method":"tools/call","params":{"name":"ui_snapshot"}}`, `"tool":"ui_snapshot"`},
		{`{"jsonrpc":"2.0","id":3,"method":"prompts/get","params":{"name":"ssh-diagnose","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}`, `"prompt":"ssh-diagnose"`},
	} {
		if _, err := io.WriteString(input, step.frame+"\n"); err != nil {
			t.Fatal(err)
		}
		line, err := read.ReadString('\n')
		if err != nil || !strings.Contains(line, step.want) {
			t.Fatalf("expected %s in %q (%v)", step.want, line, err)
		}
	}
	if _, err := io.WriteString(input, `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}`+"\n"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("cancellation was not forwarded")
	}
	if err := input.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestDesktopEndpointRejectsNonLoopback(t *testing.T) {
	for _, raw := range []string{"http://192.0.2.1:8765/mcp", "http://0.0.0.0:8765/mcp",
		"http://localhost:8765/mcp?secret=x", "http://localhost@192.0.2.1:8765/mcp", "http://localhost:8765/mcp/"} {
		if _, err := desktopEndpoint(raw); err == nil {
			t.Errorf("accepted %s", raw)
		}
	}
}
