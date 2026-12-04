import 'dart:convert';
import 'dart:typed_data';

import 'codec.dart';
import 'key_schedule.dart';

/// Short key fingerprint shown in Settings, prompts and the Remote devices
/// page (protocol §10.9): `SHA256:` followed by the first 16 characters of
/// the unpadded standard base64 of SHA-256(signing public key).
String remoteKeyFingerprint(Uint8List signingPublicKey) {
  final encoded = base64
      .encode(remoteSha256(signingPublicKey))
      .replaceAll('=', '');
  return 'SHA256:${encoded.substring(0, 16)}';
}

/// [remoteKeyFingerprint] of a b64u-encoded key; null when it is malformed.
String? remoteKeyFingerprintB64u(String signingPublicKey) {
  final key = RemoteCodec.tryB64u(signingPublicKey, length: 32);
  return key == null ? null : remoteKeyFingerprint(key);
}
