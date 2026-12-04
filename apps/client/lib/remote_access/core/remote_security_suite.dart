// Injection point for the C1 security core. RemoteAccessController needs
// more from C1 than the shared §21.2 interfaces (peer key pins, advert
// signing, label opening), so it asks for this suite, built per account
// scope by a [RemoteSecuritySuiteFactory]. c1_security_suite.dart builds it
// from the C1 classes; without a factory the controller reports
// PLATFORM_UNSUPPORTED.
import 'package:flutter/foundation.dart';

import '../../crypto/vault_crypto.dart';
import '../contracts.dart';
import '../crypto/session_label.dart';

export '../crypto/fingerprint.dart' show remoteKeyFingerprint;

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
    this.storageRoot,
    this.instanceId = '',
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

  /// The app-support directory that holds `remote-access-v1/`, or null
  /// on Web and in in-memory tests.
  final String? storageRoot;

  /// This process's instance id (the replay guard records it).
  final String instanceId;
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
  /// as b64u (protocol §7). Returns the object that was signed (send it as
  /// `advert`) and the signature. Throws while the workspace is locked or
  /// when [advert] breaks a field rule.
  Future<({Map<String, Object?> advert, String signature})> signAdvert(
    Map<String, Object?> advert,
  );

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

/// `K_label = HKDF-SHA256(ikm = account_key, salt = "atermius-ra-v1 label",
/// info = account_id, 32)` (protocol §8), computed by C1.
Uint8List remoteSessionLabelKey(List<int> accountKey, String accountId) =>
    RemoteSessionLabel.deriveKey(Uint8List.fromList(accountKey), accountId);

/// Test or platform override of the suite factory. AppController uses it
/// before its default ([c1SecuritySuiteFactory] over the app's sodium);
/// without any factory Remote Access reports PLATFORM_UNSUPPORTED.
abstract final class RemoteSecuritySuites {
  static RemoteSecuritySuiteFactory? factory;
}
