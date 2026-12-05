import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../../platform/process_file_lock.dart';
import 'backup_exclusion.dart';
import 'file_watch_native.dart';
import 'scope.dart';
import 'scope_files.dart';

/// Scope files under `<appSupportPath>/remote-access-v1/<scope>/`.
RemoteScopeFiles openRemoteScopeFiles({
  required RemoteAccessScope scope,
  String? appSupportPath,
}) {
  if (appSupportPath == null) return MemoryRemoteScopeFiles();
  return NativeRemoteScopeFiles(scope.directory(appSupportPath));
}

/// Native [RemoteScopeFiles] (design §16): a 0700 directory, 0600 files,
/// atomic temp-file-and-rename writes, and `ProcessFileLock` namespaces.
final class NativeRemoteScopeFiles implements RemoteScopeFiles {
  NativeRemoteScopeFiles(String directory)
    : _directory = Directory(p.normalize(directory)),
      _lock = ProcessFileLock(Directory(p.normalize(directory)));

  final Directory _directory;
  final ProcessFileLock _lock;
  Future<void>? _prepared;
  static final Random _random = Random.secure();

  @override
  String get path => _directory.path;

  Future<void> _prepare() {
    final existing = _prepared;
    if (existing != null) return existing;
    final preparing = _createDirectory();
    _prepared = preparing;
    preparing.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_prepared, preparing)) _prepared = null;
      },
    );
    return preparing;
  }

  Future<void> _createDirectory() async {
    final existed = await _directory.exists();
    await _directory.create(recursive: true);
    await restrictRemoteStoragePermissions(_directory.path, directory: true);
    final root = p.dirname(_directory.path);
    if (!existed) {
      await restrictRemoteStoragePermissions(root, directory: true);
      unawaited(RemoteBackupExclusion.exclude(root));
    }
  }

  @override
  Future<T> locked<T>(String lockName, Future<T> Function() action) async {
    await _prepare();
    return RemoteLocalMutex.run(
      'native:${_directory.path}:$lockName',
      () => _lock.run(lockName, action),
    );
  }

  File _file(String name) {
    final resolved = p.normalize(p.join(_directory.path, name));
    if (!p.isWithin(_directory.path, resolved)) {
      throw ArgumentError.value(name, 'name', 'outside the scope directory');
    }
    return File(resolved);
  }

  @override
  Future<Map<String, Object?>?> readJson(
    String name, {
    int maxBytes = remoteScopeMaxFileBytes,
  }) async {
    final file = _file(name);
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      if (await file.length() > maxBytes) return null;
      return decodeRemoteJsonObject(await file.readAsString());
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<bool> exists(String name) async =>
      await FileSystemEntity.type(_file(name).path, followLinks: false) !=
      FileSystemEntityType.notFound;

  @override
  Future<void> writeJson(String name, Map<String, Object?> value) async {
    await _prepare();
    final destination = _file(name);
    await destination.parent.create(recursive: true);
    final suffix = List<int>.generate(
      8,
      (_) => _random.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final temporary = File('${destination.path}.tmp-$suffix');
    try {
      final handle = await temporary.open(mode: FileMode.writeOnly);
      try {
        await restrictRemoteStoragePermissions(
          temporary.path,
          directory: false,
        );
        await handle.writeFrom(utf8.encode(jsonEncode(value)));
        await handle.flush();
      } finally {
        await handle.close();
      }
      await temporary.rename(destination.path);
    } catch (_) {
      try {
        if (await temporary.exists()) await temporary.delete();
      } on FileSystemException {
        // Best effort.
      }
      rethrow;
    }
  }

  @override
  Future<void> delete(String name) async {
    final file = _file(name);
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await file.delete();
      }
    } on FileSystemException {
      // Already gone.
    }
  }

  @override
  Stream<void> watch(
    String name, {
    Duration interval = const Duration(milliseconds: 500),
  }) {
    final file = _file(name);
    String? last;
    StreamSubscription<void>? triggers;
    late final StreamController<void> controller;
    Future<String> signature() async {
      try {
        final stat = await FileStat.stat(file.path);
        if (stat.type == FileSystemEntityType.notFound) return 'absent';
        return '${stat.type}|${stat.size}|'
            '${stat.modified.microsecondsSinceEpoch}|${stat.changed.microsecondsSinceEpoch}';
      } on FileSystemException {
        return 'error';
      }
    }

    var polling = false;
    var again = false;
    Future<void> poll() async {
      if (polling) {
        again = true;
        return;
      }
      polling = true;
      try {
        do {
          again = false;
          final next = await signature();
          if (last != null && next != last && !controller.isClosed) {
            controller.add(null);
          }
          last = next;
        } while (again && !controller.isClosed);
      } finally {
        polling = false;
      }
    }

    controller = StreamController<void>(
      onListen: () {
        triggers = watchRemoteScopeFile(
          _directory,
          p.basename(file.path),
          pollInterval: interval,
        ).listen((_) => unawaited(poll()));
        unawaited(poll());
      },
      onCancel: () {
        final subscription = triggers;
        triggers = null;
        return subscription?.cancel();
      },
    );
    return controller.stream;
  }
}

typedef _ChmodNative = Int32 Function(Pointer<Utf8>, Uint32);
typedef _ChmodDart = int Function(Pointer<Utf8>, int);

_ChmodDart? _chmodFunction;
bool _chmodLookedUp = false;

_ChmodDart? _chmod() {
  if (_chmodLookedUp) return _chmodFunction;
  _chmodLookedUp = true;
  try {
    _chmodFunction = DynamicLibrary.process()
        .lookupFunction<_ChmodNative, _ChmodDart>('chmod');
  } on Object {
    _chmodFunction = null;
  }
  return _chmodFunction;
}

/// Sets 0700 (directories) or 0600 (files) on POSIX. Windows keeps the
/// per-user ACL of the app-support directory.
Future<void> restrictRemoteStoragePermissions(
  String path, {
  required bool directory,
}) async {
  if (Platform.isWindows) return;
  final mode = directory ? 0x1c0 : 0x180;
  final chmod = _chmod();
  if (chmod != null) {
    final native = path.toNativeUtf8();
    try {
      if (chmod(native, mode) == 0) return;
    } finally {
      calloc.free(native);
    }
  }
  final result = await Process.run('chmod', [directory ? '700' : '600', path]);
  if (result.exitCode != 0) {
    throw FileSystemException('Could not restrict permissions.', path);
  }
}
