// The egress floor of a target client (design I13, protocol §14.1). Pure
// Dart, so the same checks run in tests and on every native target.
//
// Refused: non-unicast destinations (unspecified, multicast, the limited
// broadcast), port 0, and the cloud metadata addresses 169.254.169.254,
// 100.100.100.200 and fd00:ec2::254, also when an IPv6 address carries one
// of them as an embedded IPv4 address (IPv4-mapped, IPv4-compatible,
// IPv4-translated and the NAT64 well-known prefix).
// Allowed: loopback and link-local, the primary use case (services on the
// target itself and LAN gear). The floor is fixed; there is no policy.

/// Whether [port] may be dialled: 1–65535.
bool remoteEgressPortAllowed(int port) => port >= 1 && port <= 65535;

/// The raw bytes (4 or 16) of an IP literal, or null when [host] is not
/// one. IPv6 may carry a zone (`fe80::1%eth0`); the zone is ignored.
List<int>? remoteEgressIpLiteral(String host) {
  var text = host.trim();
  if (text.startsWith('[') && text.endsWith(']')) {
    text = text.substring(1, text.length - 1);
  }
  try {
    if (text.contains(':')) {
      final zone = text.indexOf('%');
      if (zone >= 0) text = text.substring(0, zone);
      return Uri.parseIPv6Address(text);
    }
    if (!RegExp(r'^[0-9.]+$').hasMatch(text)) return null;
    return Uri.parseIPv4Address(text);
  } on FormatException {
    return null;
  }
}

/// Whether the address [raw] (4 or 16 bytes) is refused by the floor.
/// Anything that is not 4 or 16 bytes long is refused.
bool remoteEgressAddressForbidden(List<int> raw) {
  if (raw.length == 4) return _ipv4Forbidden(raw);
  if (raw.length != 16) return true;
  final embedded = _embeddedIpv4(raw);
  if (embedded != null) return _ipv4Forbidden(embedded);
  if (raw.every((byte) => byte == 0)) return true; // ::
  if (raw[0] == 0xff) return true; // ff00::/8 multicast
  return _sameBytes(raw, _awsMetadataV6);
}

/// Whether [host] is an IP literal the floor refuses. Host names are
/// checked after resolution, address by address.
bool remoteEgressLiteralForbidden(String host) {
  final raw = remoteEgressIpLiteral(host);
  return raw != null && remoteEgressAddressForbidden(raw);
}

const _awsMetadataV6 = [
  0xfd, 0x00, 0x0e, 0xc2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x54, //
];

bool _ipv4Forbidden(List<int> raw) {
  final a = raw[0], b = raw[1], c = raw[2], d = raw[3];
  if (a == 0) return true; // 0.0.0.0/8: unspecified ("this network")
  if (a >= 224 && a <= 239) return true; // multicast
  if (a == 255 && b == 255 && c == 255 && d == 255) return true; // broadcast
  if (a == 169 && b == 254 && c == 169 && d == 254) return true; // metadata
  if (a == 100 && b == 100 && c == 100 && d == 200) return true; // Alibaba
  return false;
}

/// The IPv4 address an IPv6 address stands for, when it embeds one in a
/// form a resolver or the OS may hand to the IPv4 stack.
List<int>? _embeddedIpv4(List<int> raw) {
  bool zeros(int from, int to) {
    for (var i = from; i < to; i++) {
      if (raw[i] != 0) return false;
    }
    return true;
  }

  final tail = raw.sublist(12);
  // ::ffff:a.b.c.d (IPv4-mapped)
  if (zeros(0, 10) && raw[10] == 0xff && raw[11] == 0xff) return tail;
  // ::ffff:0:a.b.c.d (IPv4-translated, RFC 2765)
  if (zeros(0, 8) && raw[8] == 0xff && raw[9] == 0xff && zeros(10, 12)) {
    return tail;
  }
  // 64:ff9b::a.b.c.d (NAT64 well-known prefix, RFC 6052)
  if (raw[0] == 0 &&
      raw[1] == 0x64 &&
      raw[2] == 0xff &&
      raw[3] == 0x9b &&
      zeros(4, 12)) {
    return tail;
  }
  // ::a.b.c.d (deprecated IPv4-compatible), but not :: and ::1 themselves.
  if (zeros(0, 12) && !(zeros(12, 15) && raw[15] <= 1)) return tail;
  return null;
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
