// The C1 security core behind RemoteSecuritySuite: one RemoteLinkSecurityImpl
// per account scope with its pin store, replay guard, grant book and peer key
// pins, plus advert signing and session-label opening. AppController installs
// [c1SecuritySuiteFactory] as the controller's factory.
import 'dart:async';
import 'dart:typed_data';

import 'package:sodium/sodium_sumo.dart';

import '../../crypto/vault_crypto.dart' show DeviceIdentity;
import '../contracts.dart';
import '../crypto/advert_signer.dart';
import '../crypto/device_keys.dart';
import '../crypto/grant_book.dart';
import '../crypto/link_security.dart';
import '../crypto/peer_key_pins.dart';
import '../crypto/session_label.dart';
import '../pin/pin_authority.dart';
import '../pin/pin_store.dart';
import '../pin/replay_guard.dart';
import '../storage/scope.dart';
import 'remote_security_suite.dart';

/// Builds the C1 suite for a scope. [sodium] is the app's SodiumSumo.
RemoteSecuritySuiteFactory c1SecuritySuiteFactory(
  Future<SodiumSumo> Function() sodium,
) =>
    (context) async => C1SecuritySuite.open(context, await sodium());

final class C1SecuritySuite implements RemoteSecuritySuite {
  C1SecuritySuite._({
    required SodiumSumo sodium,
    required RemoteDeviceSigner signer,
    required RemoteLinkSecurityImpl security,
    required RemotePeerKeyPins pins,
    required RemoteGrantBookImpl grants,
    required RemotePinAuthorityImpl? authority,
  }) : _sodium = sodium,
       _signer = signer,
       _security = security,
       _grants = grants,
       _authority = authority,
       peerPins = _C1PeerPins(pins);

  static C1SecuritySuite open(
    RemoteSecurityContext context,
    SodiumSumo sodium,
  ) {
    final scope = RemoteAccessScope(
      serverSpaceId: context.serverSpaceId,
      accountId: context.accountId,
      deviceId: context.deviceId,
    );
    if (scope.hash != context.scopeName) {
      throw StateError('Remote access scope mismatch.');
    }
    final root = context.storageRoot;
    final pins = RemotePeerKeyPins.open(
      scope: scope,
      appSupportPath: root,
      sodium: sodium,
    );
    // Null on Web, which is never a target (no PIN, no replay guard).
    final pinStore = RemotePinStore.open(
      scope: scope,
      appSupportPath: root,
      secrets: CallbackRemoteDeviceSecrets(
        reader: context.readDeviceSecret,
        writer: context.writeDeviceSecret,
      ),
      sodium: sodium,
    );
    final authority = pinStore == null
        ? null
        : RemotePinAuthorityImpl(
            sodium: sodium,
            store: pinStore,
            accountId: context.accountId,
          );
    final guard = pinStore == null
        ? null
        : RemoteReplayGuard(store: pinStore, instanceId: context.instanceId);
    final grants = RemoteGrantBookImpl(randomBytes: sodium.randombytes.buf);
    final signer = _LiveIdentitySigner(
      sodium,
      context.deviceId,
      context.identity,
    );
    final security = RemoteLinkSecurityImpl(
      sodium: sodium,
      signer: signer,
      accountId: context.accountId,
      peerPins: pins,
      accountDevices: context.accountDevices,
      pinAuthority: authority,
      replayGuard: guard,
      grants: grants,
      revocationEpoch: () async => context.revocationEpoch(),
    );
    return C1SecuritySuite._(
      sodium: sodium,
      signer: signer,
      security: security,
      pins: pins,
      grants: grants,
      authority: authority,
    );
  }

  final SodiumSumo _sodium;
  final RemoteDeviceSigner _signer;
  final RemoteLinkSecurityImpl _security;
  final RemoteGrantBookImpl _grants;
  final RemotePinAuthorityImpl? _authority;
  bool _closed = false;

  @override
  RemoteLinkSecurity get linkSecurity => _security;

  @override
  RemotePinAuthority? get pinAuthority => _authority;

  @override
  final RemotePeerPins peerPins;

  @override
  Future<({Map<String, Object?> advert, String signature})> signAdvert(
    Map<String, Object?> advert,
  ) async {
    final parsed = RemoteAdvert.tryParse(advert);
    if (parsed == null) throw const FormatException('Remote advert');
    final signed = RemoteAdvertSigner.sign(parsed, _signer);
    return (advert: signed.json, signature: signed.signature);
  }

  @override
  String? openSessionLabel({
    required Uint8List labelKey,
    required String deviceId,
    required String sessionId,
    required String labelCt,
  }) => RemoteSessionLabel.open(
    _sodium,
    labelKey: labelKey,
    deviceId: deviceId,
    sessionId: sessionId,
    labelCt: labelCt,
  );

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _security.dispose();
    _authority?.dispose();
    _grants.dispose();
  }
}

/// Signs with the identity of the moment: it is replaced on unlock and
/// disposed on lock (I31); C2 suspends before that, so a signature while
/// locked is a bug and fails closed.
final class _LiveIdentitySigner implements RemoteDeviceSigner {
  _LiveIdentitySigner(this._sodium, this.deviceId, this._identity);

  final Sodium _sodium;
  final DeviceIdentity? Function() _identity;

  @override
  final String deviceId;

  DeviceIdentity get _current {
    final identity = _identity();
    if (identity == null || identity.deviceId != deviceId) {
      throw const RemoteAccessException(RemoteErrorCode.deviceLocked);
    }
    return identity;
  }

  @override
  Uint8List get publicKey => _current.signing.publicKey;

  @override
  Uint8List sign(Uint8List message) => _sodium.crypto.sign.detached(
    message: message,
    secretKey: _current.signing.secretKey,
  );
}

class _C1PeerPins implements RemotePeerPins {
  _C1PeerPins(this._pins);

  final RemotePeerKeyPins _pins;

  static RemotePeerPinView _view(
    RemotePeerPin pin, {
    bool keyChanged = false,
  }) => RemotePeerPinView(
    deviceId: pin.deviceId,
    keyFingerprint: pin.fingerprint,
    platform: pin.platform,
    confirmed: pin.confirmed,
    pinSeen: pin.pinSeen,
    keyChanged: keyChanged,
  );

  @override
  Future<void> seedFromEnrollment(
    String deviceId,
    String signingPublicKey,
    String platform,
  ) async {
    await _pins.seedFromEnrollment(deviceId, signingPublicKey, platform);
  }

  @override
  Future<RemotePeerPinView> observeDirectoryKey(
    String deviceId,
    String signingPublicKey,
    String platform,
  ) async {
    try {
      final pin = await _pins.pinFromDirectory(
        RemoteAccountDevice(
          deviceId: deviceId,
          signingPublicKey: signingPublicKey,
          platform: platform,
          name: deviceId,
          active: true,
        ),
      );
      return _view(pin);
    } on RemoteAccessException catch (error) {
      if (error.code == RemoteErrorCode.peerKeyChanged) {
        final pinned = await _pins.pin(deviceId);
        if (pinned != null) return _view(pinned, keyChanged: true);
      }
      rethrow;
    }
  }

  @override
  Future<RemotePeerPinView?> lookup(String deviceId) async {
    final pin = await _pins.pin(deviceId);
    return pin == null ? null : _view(pin);
  }

  @override
  Future<RemoteVerifiedAdvert?> acceptAdvert(
    String deviceId,
    Map<String, Object?> advert,
    String signature,
  ) async {
    final verified = await _pins.recordAdvert(deviceId, advert, signature);
    if (verified == null) return null;
    final pin = await _pins.pin(deviceId);
    final stored = pin?.advert;
    final storedSignature = pin?.advertSignature;
    if (stored != null && storedSignature != null) {
      return RemoteVerifiedAdvert(
        advert: stored,
        signature: storedSignature,
        seq: pin!.advertSeq,
      );
    }
    return RemoteVerifiedAdvert(
      advert: verified.toJson(),
      signature: signature,
      seq: verified.seq,
    );
  }
}
