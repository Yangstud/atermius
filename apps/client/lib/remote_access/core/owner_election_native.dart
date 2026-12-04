// Held try-lock on <scope>/owner.lock, the MCP owner.lock pattern
// (mcp_shared_desktop_io.dart): open the file as a RandomAccessFile and take
// FileLock.exclusive without blocking; hold it while this instance is the
// primary; retry every interval otherwise. Pure Dart.
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'owner_election.dart';

RemoteOwnerElection createPlatformOwnerElection(
  String scopeDirectory, {
  required Duration retry,
}) => NativeOwnerElection(scopeDirectory, retry: retry);

class NativeOwnerElection implements RemoteOwnerElection {
  NativeOwnerElection(
    this.scopeDirectory, {
    this.retry = const Duration(seconds: 15),
  });

  /// POSIX record locks belong to the process, so a second lock on the same
  /// file from this process would succeed. Holders in this process are
  /// therefore also tracked here.
  static final Set<String> _localHolders = {};

  final String scopeDirectory;
  final Duration retry;
  void Function(bool owner)? _onChanged;
  RandomAccessFile? _file;
  Timer? _timer;
  bool _running = false;
  bool _attempting = false;

  String get _lockPath =>
      p.join(Directory(scopeDirectory).absolute.path, 'owner.lock');

  @override
  bool get isOwner => _file != null;

  @override
  set onChanged(void Function(bool owner)? callback) => _onChanged = callback;

  @override
  void start() {
    if (_running) return;
    _running = true;
    unawaited(_attempt());
    _timer = Timer.periodic(retry, (_) => unawaited(_attempt()));
  }

  Future<void> _attempt() async {
    if (!_running || _file != null || _attempting) return;
    _attempting = true;
    final path = _lockPath;
    if (!_localHolders.add(path)) {
      _attempting = false;
      return;
    }
    RandomAccessFile? file;
    var acquired = false;
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        return;
      }
      await Directory(scopeDirectory).create(recursive: true);
      file = await File(path).open(mode: FileMode.append);
      // Non-blocking: throws at once while another process holds it.
      await file.lock(FileLock.exclusive);
      if (!_running) return;
      _file = file;
      acquired = true;
      _timer?.cancel();
      _timer = null;
    } on FileSystemException {
      // EAGAIN/EACCES (POSIX) or ERROR_LOCK_VIOLATION (Windows): held by
      // another process. Any other I/O failure also leaves this instance a
      // non-owner until the next attempt.
    } finally {
      _attempting = false;
      if (!acquired) {
        await file?.close().catchError((Object _) => file!);
        _localHolders.remove(path);
      }
    }
    if (acquired) _onChanged?.call(true);
  }

  @override
  Future<void> stop() async {
    _running = false;
    _timer?.cancel();
    _timer = null;
    final file = _file;
    if (file == null) return;
    _file = null;
    try {
      await file.unlock();
    } on FileSystemException {
      // Closing releases the lock as well.
    }
    await file.close().catchError((Object _) => file);
    _localHolders.remove(_lockPath);
    _onChanged?.call(false);
  }
}
