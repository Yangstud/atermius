import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import '../contracts.dart';
import '../crypto/codec.dart';
import '../storage/file_lock_names.dart';
import '../storage/scope.dart';
import '../storage/scope_files.dart';
import 'pin_record.dart';
import 'pin_store_web.dart'
    if (dart.library.io) 'pin_store_native.dart'
    as platform;

/// Generic this-device-only secret storage (`RemoteAccessHost.readDeviceSecret`
/// / `writeDeviceSecret`, backed by ClientSecureStore). Injected so the
/// security core never touches platform storage itself.
abstract interface class RemoteDeviceSecrets {
  Future<String?> read(String name);
  Future<void> write(String name, String value);
}

/// [RemoteDeviceSecrets] from two callbacks.
final class CallbackRemoteDeviceSecrets implements RemoteDeviceSecrets {
  CallbackRemoteDeviceSecrets({required this.reader, required this.writer});

  final Future<String?> Function(String name) reader;
  final Future<void> Function(String name, String value) writer;

  @override
  Future<String?> read(String name) => reader(name);

  @override
  Future<void> write(String name, String value) => writer(name, value);
}

/// In-memory secrets for tests.
final class MemoryRemoteDeviceSecrets implements RemoteDeviceSecrets {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String name) async => values[name];

  @override
  Future<void> write(String name, String value) async => values[name] = value;
}

/// pin.json and guard.json of one scope, under the shared `pin` lock, plus
/// K_pin_store (design §7.10, §16).
final class RemotePinStore {
  RemotePinStore({
    required this.files,
    required this.scope,
    required this.secrets,
    required this._sodium,
  });

  /// The platform store: files under `<appSupportPath>/remote-access-v1/` on
  /// native platforms. Returns null on the Web, which is never a target.
  static RemotePinStore? open({
    required RemoteAccessScope scope,
    required String? appSupportPath,
    required RemoteDeviceSecrets secrets,
    required Sodium sodium,
  }) {
    final files = platform.openPinScopeFiles(scope, appSupportPath);
    if (files == null) return null;
    return RemotePinStore(
      files: files,
      scope: scope,
      secrets: secrets,
      sodium: sodium,
    );
  }

  final RemoteScopeFiles files;
  final RemoteAccessScope scope;
  final RemoteDeviceSecrets secrets;
  final Sodium _sodium;

  static const _pinAadPrefix = 'atermius-ra-v1 pin-store';
  static const _maxPinBytes = 64 * 1024;

  String get deviceId => scope.deviceId;

  /// Runs [action] under the `pin` lock (pin.json and guard.json).
  Future<T> locked<T>(Future<T> Function() action) =>
      files.locked(RemoteLockName.pin, action);

  Future<RemotePinRecordRead> readRecord() async {
    final json = await files.readJson(
      RemoteScopeFile.pin,
      maxBytes: _maxPinBytes,
    );
    if (json == null && await files.exists(RemoteScopeFile.pin)) {
      // Present but unreadable: fail closed.
      return RemotePinRecordRead(
        RemotePinRecord(
          deviceId: deviceId,
          enabled: true,
          generation: 0,
          hardLocked: true,
        ),
        corrupt: true,
      );
    }
    return RemotePinRecord.read(json, deviceId);
  }

  Future<void> writeRecord(RemotePinRecord record) {
    if (record.deviceId != deviceId) {
      throw StateError('PIN record of another device');
    }
    return files.writeJson(RemoteScopeFile.pin, record.toJson());
  }

  Future<Map<String, Object?>?> readGuard() =>
      files.readJson(RemoteScopeFile.guard);

  Future<void> writeGuard(Map<String, Object?> guard) =>
      files.writeJson(RemoteScopeFile.guard, guard);

  /// Fires when pin.json changes, whoever wrote it.
  Stream<void> get changes => files.watch(RemoteScopeFile.pin);

  /// K_pin_store, or null when it is missing or malformed.
  Future<Uint8List?> _loadKey() async {
    try {
      final value = await secrets.read(scope.pinStoreKeyName);
      return RemoteCodec.tryB64u(value, length: 32);
    } on Object {
      return null;
    }
  }

  /// Seals the 256-byte verifier with K_pin_store, creating the key when it
  /// does not exist yet.
  Future<({Uint8List ciphertext, Uint8List nonce})> sealVerifier(
    Uint8List verifier,
  ) async {
    var key = await _loadKey();
    if (key == null) {
      key = _sodium.randombytes.buf(32);
      await secrets.write(scope.pinStoreKeyName, RemoteCodec.b64u(key));
      final check = await _loadKey();
      if (check == null || !remoteConstantTimeEquals(check, key)) {
        remoteWipe(key);
        remoteWipe(check);
        throw const RemoteAccessException(RemoteErrorCode.internal);
      }
      remoteWipe(check);
    }
    final secureKey = _sodium.secureCopy(key);
    remoteWipe(key);
    try {
      final nonce = _sodium.randombytes.buf(24);
      final ciphertext = _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
        message: verifier,
        additionalData: _aad(),
        nonce: nonce,
        key: secureKey,
      );
      return (ciphertext: ciphertext, nonce: nonce);
    } finally {
      secureKey.dispose();
    }
  }

  /// Opens the verifier of [record]; null when the key is missing or the
  /// ciphertext does not authenticate (the PIN then reads as hard-locked).
  /// The caller wipes the result after use; it is never cached.
  Future<Uint8List?> openVerifier(RemotePinRecord record) async {
    if (!record.hasVerifier) return null;
    final key = await _loadKey();
    if (key == null) return null;
    final secureKey = _sodium.secureCopy(key);
    remoteWipe(key);
    try {
      final verifier = _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: record.verifierCt!,
        additionalData: _aad(),
        nonce: record.verifierNonce!,
        key: secureKey,
      );
      return verifier.length == 256 ? verifier : null;
    } on Object {
      return null;
    } finally {
      secureKey.dispose();
    }
  }

  Uint8List _aad() =>
      Uint8List.fromList(utf8.encode('$_pinAadPrefix${scope.deviceId}'));
}
