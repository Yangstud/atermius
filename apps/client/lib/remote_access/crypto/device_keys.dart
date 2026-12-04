import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import '../../crypto/vault_crypto.dart' show DeviceIdentity;

/// This device's Ed25519 signing key as the security core sees it.
abstract interface class RemoteDeviceSigner {
  String get deviceId;

  /// 32-byte Ed25519 public key.
  Uint8List get publicKey;

  /// Detached 64-byte Ed25519 signature.
  Uint8List sign(Uint8List message);
}

/// [RemoteDeviceSigner] over the unlocked [DeviceIdentity]. The identity is
/// disposed on lock (I31); signing afterwards throws, and C2 suspends remote
/// access before that happens.
final class DeviceIdentityRemoteSigner implements RemoteDeviceSigner {
  DeviceIdentityRemoteSigner(this._sodium, this._identity);

  final Sodium _sodium;
  final DeviceIdentity _identity;

  @override
  String get deviceId => _identity.deviceId;

  @override
  Uint8List get publicKey => _identity.signing.publicKey;

  @override
  Uint8List sign(Uint8List message) => _sodium.crypto.sign.detached(
    message: message,
    secretKey: _identity.signing.secretKey,
  );
}

/// Seeded signer for test vectors and tests.
final class SeededRemoteSigner implements RemoteDeviceSigner {
  SeededRemoteSigner(this._sodium, this.deviceId, Uint8List seed)
    : _keyPair = _sodium.crypto.sign.seedKeyPair(_sodium.secureCopy(seed));

  final Sodium _sodium;
  final KeyPair _keyPair;

  @override
  final String deviceId;

  @override
  Uint8List get publicKey => _keyPair.publicKey;

  @override
  Uint8List sign(Uint8List message) => _sodium.crypto.sign.detached(
    message: message,
    secretKey: _keyPair.secretKey,
  );

  void dispose() => _keyPair.secretKey.dispose();
}

/// Ed25519 verification that never throws.
bool remoteVerifySignature(
  Sodium sodium, {
  required Uint8List message,
  required Uint8List signature,
  required Uint8List publicKey,
}) {
  if (signature.length != 64 || publicKey.length != 32) return false;
  try {
    return sodium.crypto.sign.verifyDetached(
      message: message,
      signature: signature,
      publicKey: publicKey,
    );
  } on Object {
    return false;
  }
}
