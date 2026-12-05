import 'package:aterm_client/storage/serialized_secure_storage.dart';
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
