import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import 'codec.dart';
import 'key_schedule.dart';

/// Sealed node labels in session state entries (protocol §8).
///
/// `K_label = HKDF-SHA256(account_key, "atermius-ra-v1 label", account_id)`;
/// `label_ct = b64u(nonce(24) || XChaCha20-Poly1305(K_label, nonce,
/// "atermius-ra-v1 label|" + device_id + "|" + session_id, UTF-8(label)))`.
abstract final class RemoteSessionLabel {
  static const maxLabelBytes = 256;
  static const maxSealedLength = 400;

  /// `K_label` (32 bytes) for [accountId] from the 32-byte account key.
  static Uint8List deriveKey(Uint8List accountKey, String accountId) {
    if (accountKey.length != 32) {
      throw ArgumentError('account key must be 32 bytes');
    }
    return remoteHkdf(
      accountKey,
      utf8.encode('atermius-ra-v1 label'),
      accountId,
      32,
    );
  }

  static Uint8List _aad(String deviceId, String sessionId) =>
      Uint8List.fromList(
        utf8.encode('atermius-ra-v1 label|$deviceId|$sessionId'),
      );

  /// Truncates [label] to at most [maxLabelBytes] UTF-8 bytes on a code
  /// point boundary.
  static String clamp(String label) {
    final bytes = utf8.encode(label);
    if (bytes.length <= maxLabelBytes) return label;
    final out = StringBuffer();
    var used = 0;
    for (final rune in label.runes) {
      final size = utf8.encode(String.fromCharCode(rune)).length;
      if (used + size > maxLabelBytes) break;
      out.writeCharCode(rune);
      used += size;
    }
    return out.toString();
  }

  /// Seals [label] for the session entry `(deviceId, sessionId)`.
  /// [nonce] is for test vectors only.
  static String seal(
    Sodium sodium, {
    required Uint8List labelKey,
    required String deviceId,
    required String sessionId,
    required String label,
    Uint8List? nonce,
  }) {
    final n = nonce ?? sodium.randombytes.buf(24);
    if (n.length != 24) throw ArgumentError('nonce must be 24 bytes');
    final key = sodium.secureCopy(labelKey);
    try {
      final ciphertext = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: Uint8List.fromList(utf8.encode(clamp(label))),
        additionalData: _aad(deviceId, sessionId),
        nonce: n,
        key: key,
      );
      return RemoteCodec.b64u([...n, ...ciphertext]);
    } finally {
      key.dispose();
    }
  }

  /// Opens a [labelCt]; null when it is malformed, tampered with, or sealed
  /// with another key or for another entry (readers then show the protocol).
  static String? open(
    Sodium sodium, {
    required Uint8List labelKey,
    required String deviceId,
    required String sessionId,
    required String? labelCt,
  }) {
    if (labelCt == null || labelCt.length > maxSealedLength) return null;
    final bytes = RemoteCodec.tryB64u(labelCt);
    if (bytes == null || bytes.length < 24 + 16) return null;
    final key = sodium.secureCopy(labelKey);
    try {
      final plaintext = sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: Uint8List.sublistView(bytes, 24),
        additionalData: _aad(deviceId, sessionId),
        nonce: Uint8List.sublistView(bytes, 0, 24),
        key: key,
      );
      if (plaintext.length > maxLabelBytes) return null;
      return utf8.decode(plaintext, allowMalformed: false);
    } on Object {
      return null;
    } finally {
      key.dispose();
    }
  }
}
