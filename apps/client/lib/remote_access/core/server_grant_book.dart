// Server grant tokens (protocol §5, §10.6; design I1): one use, 60 s, at most
// 8 outstanding per target instance, issued only to Web requesters on an
// authenticated device-terminated link. Only SHA-256 of a token is kept.
import 'dart:convert';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';

import '../contracts.dart';

class _TokenEntry {
  _TokenEntry({
    required this.grantId,
    required this.requesterDeviceId,
    required this.use,
    required this.expiresAt,
  });

  final String grantId;
  final String requesterDeviceId;
  final RemoteServerGrantUse use;
  final DateTime expiresAt;
}

class RemoteServerGrantIssue {
  const RemoteServerGrantIssue(this.token, this.expiresAt);
  final String token;
  final DateTime expiresAt;

  @override
  String toString() => 'RemoteServerGrantIssue(<redacted>)';
}

class RemoteServerGrantConsumption {
  const RemoteServerGrantConsumption(this.grantId, this.use);
  final String grantId;
  final RemoteServerGrantUse use;
}

class RemoteServerGrantBook {
  RemoteServerGrantBook({Random? random}) : _random = random ?? Random.secure();

  static const ttl = Duration(seconds: 60);
  static const maxOutstanding = 8;
  static const protocols = {'rdp', 'vnc'};

  final Random _random;
  final Map<String, _TokenEntry> _entries = {};

  int get outstanding {
    _purge();
    return _entries.length;
  }

  void _purge() {
    final now = clock.now();
    _entries.removeWhere((_, entry) => !entry.expiresAt.isAfter(now));
  }

  /// Validates a CTRL `server_grant.request` (protocol §12) and issues a
  /// token. Throws [RemoteAccessException] with TARGET_FORBIDDEN or LIMIT.
  RemoteServerGrantIssue issue({
    required String grantId,
    required String requesterDeviceId,
    required String protocol,
    required String host,
    required int port,
  }) {
    if (!protocols.contains(protocol) ||
        host.isEmpty ||
        host.length > 255 ||
        host.trim() != host ||
        port < 1 ||
        port > 65535) {
      throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
    }
    if (literalAddressForbidden(host)) {
      throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
    }
    _purge();
    if (_entries.length >= maxOutstanding) {
      throw const RemoteAccessException(RemoteErrorCode.limit);
    }
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    final token = base64Url.encode(bytes).replaceAll('=', '');
    final expiresAt = clock.now().add(ttl);
    _entries[_hash(token)] = _TokenEntry(
      grantId: grantId,
      requesterDeviceId: requesterDeviceId,
      use: RemoteServerGrantUse(protocol: protocol, host: host, port: port),
      expiresAt: expiresAt,
    );
    return RemoteServerGrantIssue(token, expiresAt);
  }

  /// Consumes [token] once (protocol §10.6). Null when it is unknown, used,
  /// expired, or bound to another requester or protocol. [grantValid] is
  /// asked whether the token's grant still holds for [onBehalfOf].
  RemoteServerGrantConsumption? consume({
    required String token,
    required String onBehalfOf,
    required String protocol,
    required bool Function(String grantId, String requesterDeviceId) grantValid,
  }) {
    _purge();
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) return null;
    final key = _hash(token);
    final entry = _entries.remove(key);
    if (entry == null) return null;
    if (entry.requesterDeviceId != onBehalfOf ||
        entry.use.protocol != protocol ||
        !grantValid(entry.grantId, entry.requesterDeviceId)) {
      return null;
    }
    return RemoteServerGrantConsumption(entry.grantId, entry.use);
  }

  void revokeGrant(String grantId) =>
      _entries.removeWhere((_, entry) => entry.grantId == grantId);

  void revokeDevice(String deviceId) =>
      _entries.removeWhere((_, entry) => entry.requesterDeviceId == deviceId);

  void clear() => _entries.clear();

  static String _hash(String token) =>
      sha256.convert(utf8.encode(token)).toString();
}

/// The target floor (I13) for an IP-literal host, checked when a token is
/// issued. Host names are resolved and checked again by the egress handler
/// at dial time (C3), which is the authoritative check.
bool literalAddressForbidden(String host) {
  List<int> raw;
  try {
    raw = host.contains(':')
        ? Uri.parseIPv6Address(host)
        : Uri.parseIPv4Address(host);
  } on FormatException {
    return false;
  }
  List<int> v4;
  if (raw.length == 16) {
    final mapped =
        raw.sublist(0, 10).every((byte) => byte == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    if (!mapped) {
      if (raw.every((byte) => byte == 0)) return true; // ::
      if (raw[0] == 0xff) return true; // multicast
      const metadata = [
        0xfd, 0, 0x0e, 0xc2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x54, //
      ];
      for (var i = 0; i < 16; i++) {
        if (raw[i] != metadata[i]) return false;
      }
      return true; // fd00:ec2::254
    }
    v4 = raw.sublist(12);
  } else {
    v4 = raw;
  }
  if (v4.every((byte) => byte == 0)) return true; // 0.0.0.0
  if (v4[0] >= 224 && v4[0] <= 239) return true; // multicast
  if (v4.every((byte) => byte == 255)) return true; // broadcast
  if (v4[0] == 169 && v4[1] == 254 && v4[2] == 169 && v4[3] == 254) {
    return true;
  }
  if (v4[0] == 100 && v4[1] == 100 && v4[2] == 100 && v4[3] == 200) {
    return true;
  }
  return false;
}
