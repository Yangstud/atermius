// Native scope store: settings.json under the `settings` ProcessFileLock and
// instances/<id>.json, written atomically with mode 0600 (design §16). Pure
// Dart (dart:io, dart:ffi), so the two-process tests can run it in a plain
// `dart` process.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../../platform/process_file_lock.dart';
import '../storage/file_watch_native.dart';
import 'settings_store.dart';

Future<RemoteScopeStore> openNativeScopeStore({
  required String rootPath,
  required String scopeName,
  required String deviceId,
  required Duration pollInterval,
}) async {
  if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(scopeName)) {
    throw ArgumentError.value(scopeName, 'scopeName');
  }
  final directory = Directory(
    p.join(rootPath, remoteAccessStorageDirectory, scopeName),
  );
  await directory.create(recursive: true);
  await restrictRemoteAccessPath(directory.path, directory: true);
  await restrictRemoteAccessPath(
    p.join(rootPath, remoteAccessStorageDirectory),
    directory: true,
  );
  return NativeRemoteScopeStore(
    directory,
    deviceId: deviceId,
    pollInterval: pollInterval,
  );
}

class NativeRemoteScopeStore extends RemoteScopeStore {
  NativeRemoteScopeStore(
    this.directory, {
    required this.deviceId,
    this.pollInterval = const Duration(milliseconds: 500),
  }) : _lock = ProcessFileLock(directory);

  final Directory directory;
  @override
  final String deviceId;
  final Duration pollInterval;
  final ProcessFileLock _lock;

  static const _maxSettingsBytes = 1 << 20;
  static const _maxInstanceBytes = 256 * 1024;
  static const _settingsNamespace = 'settings';

  StreamController<RemoteSettingsData>? _watch;
  StreamSubscription<void>? _poll;
  String? _lastSeen;
  bool _polling = false;
  bool _closed = false;

  File get _settingsFile => File(p.join(directory.path, 'settings.json'));
  Directory get _instancesDirectory =>
      Directory(p.join(directory.path, 'instances'));

  @override
  String? get directoryPath => directory.path;

  @override
  Future<RemoteSettingsData> readSettings() async =>
      RemoteSettingsData.parse(await _readSettingsText(), deviceId: deviceId);

  Future<String?> _readSettingsText() async {
    final file = _settingsFile;
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      if (await file.length() > _maxSettingsBytes) return null;
      return await file.readAsString();
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<RemoteSettingsData> updateSettings(
    RemoteSettingsData Function(RemoteSettingsData current) change,
  ) => _serialized(
    p.join(directory.path, 'settings'),
    () => _lock.run(_settingsNamespace, () async {
      final text = await _readSettingsText();
      final current = RemoteSettingsData.parse(text, deviceId: deviceId);
      final next = change(current);
      final encoded = jsonEncode(next.toJson());
      if (encoded != text) {
        await _writeAtomically(_settingsFile, encoded);
        // Deliver this process's own change at once rather than at the next
        // poll; the poll then sees no difference.
        _deliver(encoded);
      }
      return next;
    }),
  );

  /// ProcessFileLock wants callers to queue writers locally; several stores
  /// of one process (windows of one device, tests) share the queue per
  /// directory.
  static final Map<String, Future<void>> _tails = {};

  static Future<T> _serialized<T>(String key, Future<T> Function() action) {
    final previous = _tails[key] ?? Future<void>.value();
    final result = previous.then((_) => action());
    final tail = result.then<void>((_) {}, onError: (Object _) {});
    _tails[key] = tail;
    unawaited(
      tail.whenComplete(() {
        if (identical(_tails[key], tail)) _tails.remove(key);
      }),
    );
    return result;
  }

  @override
  Stream<RemoteSettingsData> watchSettings() {
    final existing = _watch;
    if (existing != null) return existing.stream;
    final controller = StreamController<RemoteSettingsData>.broadcast(
      onListen: _startPolling,
      onCancel: _stopPolling,
    );
    _watch = controller;
    return controller.stream;
  }

  /// Re-reads settings.json when the file-system reports a change (every
  /// [pollInterval] only where it reports none); an idle scope does no I/O.
  void _startPolling() {
    if (_closed) return;
    _poll ??= watchRemoteScopeFile(
      directory,
      'settings.json',
      pollInterval: pollInterval,
    ).listen((_) => unawaited(_pollOnce()));
    unawaited(_pollOnce());
  }

  void _stopPolling() {
    unawaited(_poll?.cancel());
    _poll = null;
  }

  bool _pollAgain = false;

  Future<void> _pollOnce() async {
    if (_closed) return;
    if (_polling) {
      // A change signalled during a read is read again afterwards.
      _pollAgain = true;
      return;
    }
    _polling = true;
    try {
      do {
        _pollAgain = false;
        final text = await _readSettingsText();
        if (text != null) _deliver(text);
      } while (_pollAgain && !_closed);
    } finally {
      _polling = false;
    }
  }

  void _deliver(String text) {
    if (text == _lastSeen) return;
    final first = _lastSeen == null;
    _lastSeen = text;
    final watch = _watch;
    if (watch == null || watch.isClosed) return;
    // The first read only establishes the baseline for a listener that
    // already read the settings itself; emitting it is harmless.
    if (!first || watch.hasListener) {
      watch.add(RemoteSettingsData.parse(text, deviceId: deviceId));
    }
  }

  @override
  Future<void> writeInstance(
    String instanceId,
    Map<String, Object?> record,
  ) async {
    _checkInstanceId(instanceId);
    await _instancesDirectory.create(recursive: true);
    await _writeAtomically(
      File(p.join(_instancesDirectory.path, '$instanceId.json')),
      jsonEncode({...record, 'device_id': deviceId}),
    );
  }

  @override
  Future<void> touchInstance(String instanceId) async {
    _checkInstanceId(instanceId);
    final file = File(p.join(_instancesDirectory.path, '$instanceId.json'));
    try {
      await file.setLastModified(DateTime.now());
    } on FileSystemException {
      // Removed by a cleanup or never written; the next publish rewrites it.
    }
  }

  @override
  Future<void> deleteInstance(String instanceId) async {
    _checkInstanceId(instanceId);
    final file = File(p.join(_instancesDirectory.path, '$instanceId.json'));
    try {
      await file.delete();
    } on FileSystemException {
      // Already gone.
    }
  }

  @override
  Future<List<Map<String, Object?>>> readInstances({
    required Duration staleAfter,
    String? excludeInstanceId,
  }) async {
    final result = <Map<String, Object?>>[];
    final directory = _instancesDirectory;
    if (!await directory.exists()) return result;
    final now = DateTime.now();
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.endsWith('.json')) continue;
        final id = name.substring(0, name.length - 5);
        if (!isValidInstanceId(id) || id == excludeInstanceId) continue;
        try {
          final stat = await entity.stat();
          final age = now.difference(stat.modified);
          if (age > staleAfter) {
            // A crashed instance leaves its record; remove it once clearly
            // abandoned so the directory does not grow.
            if (age > const Duration(minutes: 1)) {
              await entity.delete().catchError((Object _) => entity);
            }
            continue;
          }
          if (stat.size > _maxInstanceBytes) continue;
          final decoded = jsonDecode(await entity.readAsString());
          if (decoded is Map<String, dynamic> &&
              decoded['device_id'] == deviceId &&
              decoded['instance_id'] == id) {
            result.add(decoded);
          }
        } on Object {
          // Torn or removed while listing; the next read sees it again.
        }
      }
    } on FileSystemException {
      return result;
    }
    return result;
  }

  void _checkInstanceId(String id) {
    if (!isValidInstanceId(id)) throw ArgumentError.value(id, 'instanceId');
  }

  Future<void> _writeAtomically(File destination, String text) async {
    final random = Random.secure();
    final suffix = List.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final temporary = File('${destination.path}.tmp-$suffix');
    try {
      await temporary.writeAsString(text, flush: true);
      await restrictRemoteAccessPath(temporary.path, directory: false);
      for (var attempt = 0; ; attempt++) {
        try {
          await temporary.rename(destination.path);
          return;
        } on FileSystemException {
          // Windows refuses to replace a file that a reader has open.
          if (attempt >= 20) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }
    } finally {
      if (await temporary.exists()) {
        await temporary.delete().catchError((Object _) => temporary);
      }
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    _stopPolling();
    await _watch?.close();
    _watch = null;
  }
}

typedef _ChmodNative = Int32 Function(Pointer<Utf8>, Uint32);
typedef _ChmodDart = int Function(Pointer<Utf8>, int);
_ChmodDart? _chmod;

/// Restricts [path] to the current user (0700 directories, 0600 files) on
/// POSIX platforms. Windows app-support directories are already per user.
Future<void> restrictRemoteAccessPath(
  String path, {
  required bool directory,
}) async {
  if (Platform.isWindows) return;
  final chmod = _chmod ??= DynamicLibrary.process()
      .lookupFunction<_ChmodNative, _ChmodDart>('chmod');
  final native = path.toNativeUtf8();
  try {
    if (chmod(native, directory ? 0x1c0 : 0x180) != 0) {
      throw FileSystemException('Could not restrict permissions.', path);
    }
  } finally {
    calloc.free(native);
  }
}
