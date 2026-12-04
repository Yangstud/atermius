// Injection point for the C1 security core. RemoteAccessController needs
// more from C1 than the shared §21.2 interfaces (peer key pins, advert
// signing, label opening, the requester-side grant hand-off), so it asks for
// this suite, built per account scope by a [RemoteSecuritySuiteFactory].
// app_controller.dart passes C1's factory; until C1 is wired, the factory is
// null and the controller reports PLATFORM_UNSUPPORTED.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../crypto/vault_crypto.dart';
import '../contracts.dart';

/// Everything C1 needs to bind its stores and keys to one account scope.
@immutable
class RemoteSecurityContext {
  const RemoteSecurityContext({
    required this.scopeName,
    required this.scopeDirectory,
    required this.serverSpaceId,
    required this.accountId,
    required this.deviceId,
    required this.platform,
    required this.identity,
    required this.readDeviceSecret,
    required this.writeDeviceSecret,
    required this.revocationEpoch,
    required this.accountDevices,
  });

  /// `remoteAccessScopeName(...)`; also the suffix of the PIN-store secret
  /// name `remote_pin_store_v1.<scope>` (§16).
  final String scopeName;

  /// Absolute `<app support>/remote-access-v1/<scope>` (pin.json, guard.json
  /// and peers.json live here), or null on Web and in in-memory tests.
  final String? scopeDirectory;
  final String serverSpaceId;
  final String accountId;
  final String deviceId;
  final String platform;

  /// This device's identity; null while the workspace is locked.
  final DeviceIdentity? Function() identity;
  final Future<String?> Function(String name) readDeviceSecret;
  final Future<void> Function(String name, String value) writeDeviceSecret;

  /// Current `settings.json.revocation_epoch`; grants bind to it (§7.12).
  final int Function() revocationEpoch;

  /// `GET /api/v1/devices` (active check and directory platform, §10.1).
  final Future<List<Map<String, dynamic>>> Function() accountDevices;
}

@immutable
class RemotePeerPinView {
  const RemotePeerPinView({
    required this.deviceId,
    required this.keyFingerprint,
    required this.platform,
    required this.confirmed,
    required this.pinSeen,
    this.keyChanged = false,
  });

  final String deviceId;
  final String keyFingerprint;
  final String platform;
  final bool confirmed;
  final bool pinSeen;

  /// The directory presented a key that differs from the pinned one
  /// (PEER_KEY_CHANGED for ever, protocol §10.9).
  final bool keyChanged;
}

@immutable
class RemoteVerifiedAdvert {
  const RemoteVerifiedAdvert({
    required this.advert,
    required this.signature,
    required this.seq,
  });

  final Map<String, Object?> advert;
  final String signature;
  final int seq;
}

/// peers.json (protocol §10.9), as C2 uses it.
abstract interface class RemotePeerPins {
  /// Pins a key verified during device enrollment (`confirmed: true`).
  Future<void> seedFromEnrollment(
    String deviceId,
    String signingPublicKey,
    String platform,
  );

  /// Pins a key read from `GET /api/v1/devices` on first use, or compares it
  /// with the pinned one.
  Future<RemotePeerPinView> observeDirectoryKey(
    String deviceId,
    String signingPublicKey,
    String platform,
  );

  Future<RemotePeerPinView?> lookup(String deviceId);

  /// Verifies [signature] over [advert] with the pinned key and keeps the
  /// highest verified seq. Returns the highest verified advert (which may be
  /// an earlier stored one when [advert] is older), or null when nothing
  /// verifies.
  Future<RemoteVerifiedAdvert?> acceptAdvert(
    String deviceId,
    Map<String, Object?> advert,
    String signature,
  );
}

/// The C1 security core for one account scope.
abstract interface class RemoteSecuritySuite {
  RemoteLinkSecurity get linkSecurity;

  /// Null on Web, which is never a target.
  RemotePinAuthority? get pinAuthority;
  RemotePeerPins get peerPins;

  /// `Ed25519(device key, "atermius-remote-advert-v1\x00" || JCS(advert))`
  /// as b64u (protocol §7). Throws while the workspace is locked.
  Future<String> signAdvert(Map<String, Object?> advert);

  /// Requester side: the target announced the grant of a full handshake on
  /// [linkId] (CTRL `grant`, protocol §12). C1 files the grant secret it
  /// derived on that link as the resumption secret for [peerDeviceId].
  void acceptGrant({
    required String linkId,
    required String peerDeviceId,
    required String grantId,
    required DateTime expiresAt,
    required Duration idleTtl,
  });

  /// Opens a `label_ct` (protocol §8); null when it does not open.
  String? openSessionLabel({
    required Uint8List labelKey,
    required String deviceId,
    required String sessionId,
    required String labelCt,
  });

  Future<void> close();
}

typedef RemoteSecuritySuiteFactory = Future<RemoteSecuritySuite> Function(
  RemoteSecurityContext context,
);

/// Short fingerprint (protocol §10.9): `SHA256:` and the first 16 characters
/// of the unpadded standard base64 of SHA-256(signing public key).
String remoteKeyFingerprint(List<int> signingPublicKey) {
  final digest = sha256.convert(signingPublicKey).bytes;
  return 'SHA256:${base64.encode(digest).replaceAll('=', '').substring(0, 16)}';
}

/// `K_label = HKDF-SHA256(ikm = account_key, salt = "atermius-ra-v1 label",
/// info = account_id, 32)` (protocol §8).
Uint8List remoteSessionLabelKey(List<int> accountKey, String accountId) {
  final prk = Hmac(
    sha256,
    utf8.encode('atermius-ra-v1 label'),
  ).convert(accountKey).bytes;
  final info = utf8.encode(accountId);
  final output = <int>[];
  var previous = <int>[];
  for (var counter = 1; output.length < 32; counter++) {
    previous = Hmac(sha256, prk).convert([...previous, ...info, counter]).bytes;
    output.addAll(previous);
  }
  return Uint8List.fromList(output.sublist(0, 32));
}

/// Where the C1 security core registers itself. The AppController wiring
/// uses [factory] when no factory is passed explicitly; while it is null,
/// Remote Access reports PLATFORM_UNSUPPORTED (it fails closed).
abstract final class RemoteSecuritySuites {
  static RemoteSecuritySuiteFactory? factory;
}
