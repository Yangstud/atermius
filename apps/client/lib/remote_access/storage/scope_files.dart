import 'dart:async';
import 'dart:convert';

/// JSON files of one remote-access scope (design §16), shared by every
/// instance of the device.
///
/// Native: `<app support>/remote-access-v1/<scope>/`, written atomically
/// (temp file + rename) with mode 0600 in a 0700 directory, guarded by
/// `ProcessFileLock`. Web: browser storage (only peers.json is kept there).
/// Tests use [MemoryRemoteScopeFiles].
abstract interface class RemoteScopeFiles {
  /// Absolute directory on native platforms; null elsewhere.
  String? get path;

  /// Runs [action] while holding [lockName] across every process of this
  /// device and every caller in this process. Not reentrant.
  Future<T> locked<T>(String lockName, Future<T> Function() action);

  /// The decoded object, or null when the file is absent, not a regular
  /// file, larger than [maxBytes] or not a JSON object.
  Future<Map<String, Object?>?> readJson(String name, {int maxBytes});

  /// Whether [name] exists (as anything, links included).
  Future<bool> exists(String name);

  /// Atomically replaces [name] with the JSON encoding of [value].
  Future<void> writeJson(String name, Map<String, Object?> value);

  Future<void> delete(String name);

  /// Emits whenever [name] changes on disk, whoever wrote it. Change
  /// detection runs only while the stream has a listener and is at most
  /// [interval] late.
  Stream<void> watch(
    String name, {
    Duration interval = const Duration(milliseconds: 500),
  });
}

/// Default size cap for [RemoteScopeFiles.readJson].
const remoteScopeMaxFileBytes = 2 * 1024 * 1024;

/// Serializes async sections per key inside this isolate. `ProcessFileLock`
/// requires callers to queue writers locally (POSIX record locks are per
/// process), so every [RemoteScopeFiles] implementation funnels its lock
/// through this.
final class RemoteLocalMutex {
  RemoteLocalMutex._();

  static final Map<String, Future<void>> _tails = {};

  static Future<T> run<T>(String key, Future<T> Function() action) async {
    final previous = _tails[key] ?? Future<void>.value();
    final done = Completer<void>();
    final tail = done.future;
    _tails[key] = tail;
    try {
      await previous;
      return await action();
    } finally {
      done.complete();
      if (identical(_tails[key], tail)) _tails.remove(key);
    }
  }
}

Map<String, Object?>? decodeRemoteJsonObject(String text) {
  try {
    final decoded = jsonDecode(text);
    if (decoded is! Map) return null;
    return Map<String, Object?>.from(decoded);
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  }
}

/// In-memory scope files for tests and for platforms without storage.
/// Instances created with the same [store] share files, like two processes
/// sharing one directory.
final class MemoryRemoteScopeFiles implements RemoteScopeFiles {
  MemoryRemoteScopeFiles([MemoryRemoteScopeStore? store])
    : store = store ?? MemoryRemoteScopeStore();

  final MemoryRemoteScopeStore store;

  @override
  String? get path => null;

  @override
  Future<T> locked<T>(String lockName, Future<T> Function() action) =>
      RemoteLocalMutex.run(
        'memory:${identityHashCode(store)}:$lockName',
        action,
      );

  @override
  Future<Map<String, Object?>?> readJson(
    String name, {
    int maxBytes = remoteScopeMaxFileBytes,
  }) async {
    final text = store.files[name];
    if (text == null || utf8.encode(text).length > maxBytes) return null;
    return decodeRemoteJsonObject(text);
  }

  @override
  Future<bool> exists(String name) async => store.files.containsKey(name);

  @override
  Future<void> writeJson(String name, Map<String, Object?> value) async {
    store.files[name] = jsonEncode(value);
    store._changed(name);
  }

  @override
  Future<void> delete(String name) async {
    if (store.files.remove(name) != null) store._changed(name);
  }

  @override
  Stream<void> watch(
    String name, {
    Duration interval = const Duration(milliseconds: 500),
  }) => store._controller.stream.where((changed) => changed == name);
}

/// Backing map of [MemoryRemoteScopeFiles].
final class MemoryRemoteScopeStore {
  final Map<String, String> files = {};
  final StreamController<String> _controller =
      StreamController<String>.broadcast(sync: false);

  void _changed(String name) => _controller.add(name);

  /// Replaces a file's raw text, as another process or a test would.
  void setRaw(String name, String? text) {
    if (text == null) {
      files.remove(name);
    } else {
      files[name] = text;
    }
    _changed(name);
  }
}
