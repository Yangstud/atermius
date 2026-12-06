package remoteaccess

import (
	"net/netip"
	"regexp"
	"strings"
)

// The egress floor (design I13, protocol §14.1), identical to the GUI
// targets (apps/client/lib/remote_access/egress/egress_floor.dart): the
// unspecified, multicast and broadcast addresses and the cloud metadata
// endpoints are refused, also through every IPv6 form that embeds an IPv4
// address. Loopback, link-local and private ranges stay allowed because
// they are exactly the "machine behind this device" a user reaches.

var dottedDigits = regexp.MustCompile(`^[0-9.]+$`)

var awsMetadataV6 = netip.MustParseAddr("fd00:ec2::254")

// egressIPLiteral parses an IP literal host ("[v6]", "v6%zone", dotted
// IPv4). Anything else is a name.
func egressIPLiteral(host string) (netip.Addr, bool) {
	text := strings.TrimSpace(host)
	if strings.HasPrefix(text, "[") && strings.HasSuffix(text, "]") {
		text = text[1 : len(text)-1]
	}
	if strings.Contains(text, ":") {
		addr, err := netip.ParseAddr(text)
		if err != nil || !addr.Is6() {
			return netip.Addr{}, false
		}
		return addr, true
	}
	if !dottedDigits.MatchString(text) {
		return netip.Addr{}, false
	}
	addr, err := netip.ParseAddr(text)
	if err != nil || !addr.Is4() {
		return netip.Addr{}, false
	}
	return addr, true
}

func ipv4Forbidden(b [4]byte) bool {
	switch {
	case b[0] == 0:
		return true // 0.0.0.0/8
	case b[0] >= 224 && b[0] <= 239:
		return true // multicast
	case b == [4]byte{255, 255, 255, 255}:
		return true
	case b == [4]byte{169, 254, 169, 254}:
		return true // cloud metadata
	case b == [4]byte{100, 100, 100, 200}:
		return true // Alibaba metadata
	}
	return false
}

func embeddedIPv4(raw [16]byte) ([4]byte, bool) {
	zeros := func(from, to int) bool {
		for i := from; i < to; i++ {
			if raw[i] != 0 {
				return false
			}
		}
		return true
	}
	tail := [4]byte{raw[12], raw[13], raw[14], raw[15]}
	switch {
	case zeros(0, 10) && raw[10] == 0xff && raw[11] == 0xff: // ::ffff:a.b.c.d
		return tail, true
	case zeros(0, 8) && raw[8] == 0xff && raw[9] == 0xff && zeros(10, 12): // ::ffff:0:a.b.c.d
		return tail, true
	case raw[0] == 0 && raw[1] == 0x64 && raw[2] == 0xff && raw[3] == 0x9b && zeros(4, 12): // 64:ff9b::/96
		return tail, true
	case zeros(0, 12) && !(zeros(12, 15) && raw[15] <= 1): // ::a.b.c.d (not :: or ::1)
		return tail, true
	}
	return [4]byte{}, false
}

// EgressAddressForbidden reports an address the floor refuses.
func EgressAddressForbidden(addr netip.Addr) bool {
	if addr.Is4() {
		return ipv4Forbidden(addr.As4())
	}
	if !addr.Is6() {
		return true
	}
	raw := addr.As16()
	if v4, ok := embeddedIPv4(raw); ok {
		return ipv4Forbidden(v4)
	}
	if raw == [16]byte{} || raw[0] == 0xff {
		return true
	}
	return addr.WithZone("") == awsMetadataV6
}

func egressLiteralForbidden(host string) bool {
	addr, ok := egressIPLiteral(host)
	return ok && EgressAddressForbidden(addr)
}

var egressProtocols = map[string]bool{"ssh": true, "telnet": true, "vnc": true, "rdp": true, "tcp": true}

func validEgressHost(host string) bool {
	if len(host) == 0 || len(host) > 255 {
		return false
	}
	for i := 0; i < len(host); i++ {
		if host[i] <= 0x20 || host[i] == 0x7f {
			return false
		}
	}
	return !strings.ContainsAny(host, `/\@`)
}
