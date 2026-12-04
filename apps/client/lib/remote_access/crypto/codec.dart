import 'dart:convert';
import 'dart:typed_data';

import '../contracts.dart';

/// Strict wire encodings shared by the remote-access security core
/// (protocol §1 type aliases).
abstract final class RemoteCodec {
  static final RegExp _b64u = RegExp(r'^[A-Za-z0-9_-]*$');
  static final RegExp _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  static final RegExp _timestamp = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$',
  );

  /// Base64url without padding.
  static String b64u(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  /// Decodes canonical unpadded base64url. When [length] is given the value
  /// must decode to exactly that many bytes. Returns null on any deviation
  /// (padding, foreign characters, non-zero trailing bits).
  static Uint8List? tryB64u(Object? value, {int? length}) {
    if (value is! String || !_b64u.hasMatch(value)) return null;
    if (value.length % 4 == 1) return null;
    final Uint8List bytes;
    try {
      bytes = base64Url.decode(
        value.padRight((value.length + 3) ~/ 4 * 4, '='),
      );
    } on FormatException {
      return null;
    }
    if (length != null && bytes.length != length) return null;
    if (b64u(bytes) != value) return null;
    return bytes;
  }

  /// [tryB64u] that throws `RemoteAccessException(PROTOCOL_ERROR)`.
  static Uint8List b64uField(Object? value, {int? length}) {
    final bytes = tryB64u(value, length: length);
    if (bytes == null) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    return bytes;
  }

  static bool isUuid(Object? value) => value is String && _uuid.hasMatch(value);

  /// The 16 raw bytes of a canonical lowercase UUID.
  static Uint8List uuidBytes(String uuid) {
    if (!isUuid(uuid)) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    final hex = uuid.replaceAll('-', '');
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  /// RFC 3339 UTC with seconds and `Z` (protocol `ts`).
  static String timestamp(DateTime time) {
    final utc = time.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-'
        '${two(utc.day)}T${two(utc.hour)}:${two(utc.minute)}:'
        '${two(utc.second)}Z';
  }

  static DateTime? tryTimestamp(Object? value) {
    if (value is! String || !_timestamp.hasMatch(value)) return null;
    final parsed = DateTime.tryParse(value);
    if (parsed == null || timestamp(parsed) != value) return null;
    return parsed;
  }

  static String hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List fromHex(String text) {
    if (text.length.isOdd) throw const FormatException('odd hex length');
    final out = Uint8List(text.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(text.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}

/// Compares two byte strings in time that depends only on their lengths.
bool remoteConstantTimeEquals(List<int> a, List<int> b) {
  var diff = a.length ^ b.length;
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Overwrites [bytes] with zeros (best effort; Dart may hold copies).
void remoteWipe(List<int>? bytes) {
  if (bytes == null) return;
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = 0;
  }
}
