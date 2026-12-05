package main

import (
	"strings"
	"testing"

	"github.com/aterm-project/atermius/tools/atermius-mcp-linux/sshcore"
)

func TestHostSourceDevice(t *testing.T) {
	self := "11111111-1111-4111-8111-111111111111"
	other := "22222222-2222-4222-8222-222222222222"
	host := func(manifest map[string]any, protocol string) map[string]any {
		h := map[string]any{"type": "host", "_manifest": manifest}
		if protocol != "" {
			h["protocol"] = protocol
		}
		return h
	}
	cases := []struct {
		name string
		host map[string]any
		want string
	}{
		{"no manifest", map[string]any{"type": "host"}, ""},
		{"local", host(map[string]any{"connection_source": "local"}, ""), ""},
		{"server", host(map[string]any{"connection_source": "server", "ssh_connection_mode": "cloud"}, ""), ""},
		{"device", host(map[string]any{"connection_source": "device:" + other, "ssh_connection_mode": "device"}, ""), other},
		{"device upper case", host(map[string]any{"connection_source": "device:" + strings.ToUpper(other)}, ""), other},
		{"older client set Server later", host(map[string]any{"connection_source": "device:" + other, "ssh_connection_mode": "cloud"}, ""), ""},
		{"telnet ignores the SSH legacy key", host(map[string]any{"connection_source": "device:" + other, "ssh_connection_mode": "cloud"}, "telnet"), other},
		{"this device itself", host(map[string]any{"connection_source": "device:" + self}, ""), ""},
		{"not a uuid", host(map[string]any{"connection_source": "device:x; rm -rf /"}, ""), ""},
	}
	for _, c := range cases {
		if got := hostSourceDevice(c.host, self); got != c.want {
			t.Errorf("%s: got %q want %q", c.name, got, c.want)
		}
	}
}

func TestViaTargetRefusesJumpAndBadIDs(t *testing.T) {
	if _, err := (sshcore.Target{Host: "db.lan", Via: "22222222-2222-4222-8222-222222222222", Jump: "bastion"}).Normalize(); err == nil {
		t.Fatal("a device source with a jump host must be refused")
	}
	if _, err := (sshcore.Target{Host: "db.lan", Via: "not-a-device"}).Normalize(); err == nil {
		t.Fatal("an invalid device id must be refused")
	}
	if _, err := (sshcore.Target{Host: "db.lan", Via: "22222222-2222-4222-8222-222222222222"}).Normalize(); err != nil {
		t.Fatal(err)
	}
}
