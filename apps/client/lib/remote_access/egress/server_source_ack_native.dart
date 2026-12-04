import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../../platform/process_file_lock.dart';
import '../storage/scope_files.dart' show RemoteLocalMutex;
import '../storage/scope_files_native.dart'
    show restrictRemoteStoragePermissions;
import 'server_source_ack.dart';

ServerSourceAckBackend serverSourceAckBackend(
  Future<String?> Function() appSupportPath,
) => _LazyBackend(appSupportPath);

/// Resolves the app-support path on first use; memory when there is none.
class _LazyBackend implements ServerSourceAckBackend {
  _LazyBackend(this._path);

  final Future<String?> Function() _path;
  Future<ServerSourceAckBackend>? _backend;

  Future<ServerSourceAckBackend> _resolve() => _backend ??= () async {
    String? directory;
    try {
      directory = await _path();
    } on Object {
      directory = null;
    }
    if (directory == null || directory.isEmpty) {
      return MemoryServerSourceAckBackend();
    }
    return FileServerSourceAckBackend(directory);
  }();

  @override
  Future<Map<String, Object?>?> read() async => (await _resolve()).read();

  @override
  Future<void> update(
    Map<String, Object?>? Function(Map<String, Object?> current) update,
  ) async => (await _resolve()).update(update);
}

/// `<directory>/connection-source-ack-v1.json`, shared by every window. The
/// process lock lives in the app's `coordination` folder.
class FileServerSourceAckBackend implements ServerSourceAckBackend {
  FileServerSourceAckBackend(String directory)
    : _directory = Directory(p.normalize(directory)),
      _lockDirectory = Directory(
        p.join(p.normalize(directory), 'coordination'),
      );

  final Directory _directory;
  final Directory _lockDirectory;
  late final ProcessFileLock _lock = ProcessFileLock(_lockDirectory);
  static final Random _random = Random.secure();

  File get _file => File(p.join(_directory.path, serverSourceAckFileName));

  @override
  Future<Map<String, Object?>?> read() async {
    try {
      final file = _file;
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      if (await file.length() > 4 * 1024 * 1024) return null;
      return decodeServerSourceAcks(await file.readAsString());
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<void> update(
    Map<String, Object?>? Function(Map<String, Object?> current) update,
  ) async {
    await _lockDirectory.create(recursive: true);
    await RemoteLocalMutex.run(
      'source-ack:${_directory.path}',
      () => _lock.run('connection-source-ack', () async {
        final changed = update(await read() ?? <String, Object?>{});
        if (changed != null) await _write(changed);
      }),
    );
  }

  Future<void> _write(Map<String, Object?> value) async {
    final destination = _file;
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
}
