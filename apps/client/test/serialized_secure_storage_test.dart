import 'package:aterm_client/storage/serialized_secure_storage.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// Behaves like the Windows plugin: every call loads the whole map, changes
/// it and saves it back, with awaits in between.
class _WholeFileStorage extends FlutterSecureStoragePlatform {
  Map<String, String> file = {};

  Future<Map<String, String>> _load() async {
    await Future<void>.delayed(Duration.zero);
    return Map.of(file);
  }

  Future<void> _save(Map<String, String> map) async {
    await Future<void>.delayed(Duration.zero);
    file = map;
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    final map = await _load();
    map[key] = value;
    await _save(map);
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async => (await _load())[key];

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) async => (await _load()).containsKey(key);

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    final map = await _load();
    if (map.remove(key) != null) await _save(map);
  }

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) =>
      _load();

  @override
  Future<void> deleteAll({required Map<String, String> options}) => _save({});
}

Future<void> _writeAtOnce(FlutterSecureStoragePlatform storage) => Future.wait([
  for (var i = 0; i < 6; i++)
    storage.write(key: 'key-$i', value: 'value-$i', options: const {}),
]);

void main() {
  test('unserialized whole-file storage loses concurrent writes', () async {
    final inner = _WholeFileStorage();
    await _writeAtOnce(inner);
    expect(inner.file.length, lessThan(6));
  });

  test('serialized calls keep every concurrent write', () async {
    final inner = _WholeFileStorage();
    final storage = SerializedSecureStoragePlatform(inner);
    await Future.wait([
      _writeAtOnce(storage),
      storage.delete(key: 'key-0', options: const {}),
    ]);
    expect(
      inner.file.keys,
      unorderedEquals(['key-1', 'key-2', 'key-3', 'key-4', 'key-5']),
    );
    expect(await storage.read(key: 'key-3', options: const {}), 'value-3');
  });

  test('a failed call does not stop the calls after it', () async {
    final storage = SerializedSecureStoragePlatform(_FailingOnce());
    await expectLater(
      storage.write(key: 'a', value: '1', options: const {}),
      throwsStateError,
    );
    await storage.write(key: 'b', value: '2', options: const {});
    expect(await storage.read(key: 'b', options: const {}), '2');
  });

  test(
    'macOS -34018 missing-entitlement falls back to legacy login Keychain',
    () async {
      final inner = _MacOsAdHocKeychainStorage();
      final storage = MacOsKeychainFallbackStoragePlatform(inner);

      await storage.write(
        key: 'token',
        value: 'secret',
        options: const {'usesDataProtectionKeychain': 'true'},
      );
      expect(
        await storage.read(
          key: 'token',
          options: const {'usesDataProtectionKeychain': 'true'},
        ),
        'secret',
      );
      // First call tried Data Protection Keychain (-34018), retried with false,
      // and latched legacy mode so the following read did not fail again.
      expect(inner.dataProtectionAttempts, 1);
      expect(inner.legacyCalls, 2);
    },
  );

  test(
    'macOS entitled builds stay on Data Protection Keychain without fallback',
    () async {
      final inner = _MacOsAdHocKeychainStorage(entitled: true);
      final storage = MacOsKeychainFallbackStoragePlatform(inner);

      await storage.write(
        key: 'token',
        value: 'entitled-secret',
        options: const {'usesDataProtectionKeychain': 'true'},
      );
      expect(
        await storage.read(
          key: 'token',
          options: const {'usesDataProtectionKeychain': 'true'},
        ),
        'entitled-secret',
      );
      expect(inner.dataProtectionAttempts, 2);
      expect(inner.legacyCalls, 0);
    },
  );
}

class _MacOsAdHocKeychainStorage extends _WholeFileStorage {
  _MacOsAdHocKeychainStorage({this.entitled = false});

  final bool entitled;
  int dataProtectionAttempts = 0;
  int legacyCalls = 0;

  void _check(Map<String, String> options) {
    if (options['usesDataProtectionKeychain'] != 'false') {
      dataProtectionAttempts++;
      if (!entitled) {
        throw PlatformException(
          code: 'Unexpected security result code',
          message: 'A required entitlement isn\'t present.',
          details: -34018,
        );
      }
    } else {
      legacyCalls++;
    }
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    _check(options);
    return super.write(key: key, value: value, options: options);
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    _check(options);
    return super.read(key: key, options: options);
  }
}

class _FailingOnce extends _WholeFileStorage {
  var _failed = false;

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    if (!_failed) {
      _failed = true;
      throw StateError('decrypt failed');
    }
    return super.write(key: key, value: value, options: options);
  }
}
