import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

/// Windows keeps every secure value in one DPAPI-encrypted file and changes
/// it by load, modify, save with awaits in between. Two calls in flight at
/// once then lose one of the writes: signing in writes several keys at the
/// same moment, and the session resume hint was regularly the one lost, so
/// the next start (also the Auto Start in the background) came up signed
/// out. Calls of this process run one after another here.
void serializeSecureStorageCalls() {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
  final current = FlutterSecureStoragePlatform.instance;
  if (current is SerializedSecureStoragePlatform) return;
  FlutterSecureStoragePlatform.instance = SerializedSecureStoragePlatform(
    current,
  );
}

/// Runs the calls of [inner] strictly one after another.
class SerializedSecureStoragePlatform extends FlutterSecureStoragePlatform {
  SerializedSecureStoragePlatform(this.inner);

  final FlutterSecureStoragePlatform inner;
  Future<void> _tail = Future<void>.value();

  Future<T> _run<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => _run(() => inner.write(key: key, value: value, options: options));

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) => _run(() => inner.read(key: key, options: options));

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) => _run(() => inner.containsKey(key: key, options: options));

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) => _run(() => inner.delete(key: key, options: options));

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) =>
      _run(() => inner.readAll(options: options));

  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      _run(() => inner.deleteAll(options: options));

  @override
  Future<SecureStorageUpgradeStatus> checkUpgradeStatus({
    required Map<String, String> options,
  }) => _run(() => inner.checkUpgradeStatus(options: options));
}
