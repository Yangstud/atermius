import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

/// Configures platform-specific `FlutterSecureStoragePlatform` wrappers:
/// - Windows: serializes calls because the plugin stores every value in one
///   DPAPI-encrypted file and concurrent load/modify/save calls lose writes.
/// - macOS: falls back from the Data Protection Keychain to the file-based
///   login Keychain when an ad-hoc / unsigned build lacks provisioning
///   entitlements (`errSecMissingEntitlement`, `OSStatus -34018`).
void serializeSecureStorageCalls() {
  if (kIsWeb) return;
  final current = FlutterSecureStoragePlatform.instance;
  if (defaultTargetPlatform == TargetPlatform.windows) {
    if (current is SerializedSecureStoragePlatform) return;
    FlutterSecureStoragePlatform.instance = SerializedSecureStoragePlatform(
      current,
    );
  } else if (defaultTargetPlatform == TargetPlatform.macOS) {
    if (current is MacOsKeychainFallbackStoragePlatform) return;
    FlutterSecureStoragePlatform.instance =
        MacOsKeychainFallbackStoragePlatform(current);
  }
}

/// Transparently falls back to `usesDataProtectionKeychain: 'false'` on macOS
/// when the process lacks the Data Protection Keychain entitlement (`-34018`),
/// while keeping Data Protection Keychain active for entitled builds.
class MacOsKeychainFallbackStoragePlatform
    extends FlutterSecureStoragePlatform {
  MacOsKeychainFallbackStoragePlatform(this.inner);

  final FlutterSecureStoragePlatform inner;
  bool _useLegacyKeychain = false;

  static bool isMissingEntitlementError(PlatformException error) {
    final text = '${error.code} ${error.message ?? ''} ${error.details ?? ''}';
    return text.contains('-34018') ||
        text.contains('errSecMissingEntitlement');
  }

  Map<String, String> _effectiveOptions(Map<String, String> options) =>
      _useLegacyKeychain
      ? {...options, 'usesDataProtectionKeychain': 'false'}
      : options;

  Future<T> _withFallback<T>(
    Map<String, String> options,
    Future<T> Function(Map<String, String> effective) action,
  ) async {
    if (_useLegacyKeychain ||
        options['usesDataProtectionKeychain'] == 'false') {
      return action(_effectiveOptions(options));
    }
    try {
      return await action(options);
    } on PlatformException catch (error) {
      if (!isMissingEntitlementError(error)) rethrow;
      _useLegacyKeychain = true;
      return action(_effectiveOptions(options));
    }
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) => _withFallback(
    options,
    (effective) => inner.write(key: key, value: value, options: effective),
  );

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) => _withFallback(
    options,
    (effective) => inner.read(key: key, options: effective),
  );

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) => _withFallback(
    options,
    (effective) => inner.containsKey(key: key, options: effective),
  );

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) => _withFallback(
    options,
    (effective) => inner.delete(key: key, options: effective),
  );

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) =>
      _withFallback(options, (effective) => inner.readAll(options: effective));

  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      _withFallback(
        options,
        (effective) => inner.deleteAll(options: effective),
      );

  @override
  Future<SecureStorageUpgradeStatus> checkUpgradeStatus({
    required Map<String, String> options,
  }) => _withFallback(
    options,
    (effective) => inner.checkUpgradeStatus(options: effective),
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
