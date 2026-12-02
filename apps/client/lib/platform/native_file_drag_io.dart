import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../attachments/attachment_file_saver_model.dart';
import '../sftp/local_download_target.dart';
import 'native_file_drag.dart';

NativeFileDragOut createNativeFileDragOut() => ChannelNativeFileDragOut();

/// The runners' side: windows/runner/file_drag_out.cpp and
/// linux/runner/file_drag_out.cc.
const nativeFileDragChannel = 'atermius/file_drag_out';

/// Dragged-out copies older than this are removed when the next drag starts
/// (and on the first drag view of a run). Receivers copy long before; a
/// receiver that copies in the background gives no sign when it is done.
const nativeFileDragKeep = Duration(hours: 1);

/// The OS drag of one request: Dart asks the runner to `start` it with the
/// local paths the items will have; the runner calls back `produce` once
/// the receiving application asks for the files, `ended` when the OS drag
/// is over and `finished` when a receiver that copied in the background
/// reported the end of its copy. Every drag gets its own folder in an
/// owner-only `drag-out` folder of the app's cache; only folders this class
/// created there are ever deleted.
class ChannelNativeFileDragOut implements NativeFileDragOut {
  ChannelNativeFileDragOut({
    MethodChannel? channel,
    Future<Directory> Function()? cacheDirectory,
    bool? supported,
    @visibleForTesting this.finishGrace = const Duration(seconds: 15),
    @visibleForTesting this.unclaimedDrop = const Duration(minutes: 10),
  }) : _channel = channel ?? const MethodChannel(nativeFileDragChannel),
       _cacheDirectory = cacheDirectory ?? getApplicationCacheDirectory,
       _supported =
           supported ??
           (!kIsWeb &&
               (Platform.isWindows || Platform.isLinux || Platform.isAndroid)) {
    _channel.setMethodCallHandler(_handle);
  }

  final MethodChannel _channel;
  final Future<Directory> Function() _cacheDirectory;
  final bool _supported;

  /// How long a folder stays after the receiver reported the end of its
  /// copy.
  final Duration finishGrace;

  /// How long a drop may wait for the receiver to ask for the files.
  final Duration unclaimedDrop;

  bool _missing = false;
  int _nextId = 0;
  _DragSession? _active;
  final _sessions = <int, _DragSession>{};
  Future<Directory>? _root;

  @override
  bool get isSupported {
    if (!_supported || _missing) return false;
    // The first look in a run also clears what an earlier run left behind.
    _root ??= _openRoot();
    return true;
  }

  @override
  Future<NativeFileDragResult> start(NativeFileDragRequest request) async {
    if (!isSupported || _active != null || request.items.isEmpty) {
      return NativeFileDragResult.unavailable;
    }
    final id = ++_nextId;
    final pending = _DragSession(this, id, request);
    _active = pending;
    final Directory folder;
    try {
      final root = await (_root ??= _openRoot());
      folder = await root.createTemp('drag-');
      unawaited(_sweep(root));
    } catch (_) {
      _active = null;
      return NativeFileDragResult.unavailable;
    }
    final session = pending..attach(folder);
    _sessions[id] = session;
    final paths = [
      for (final item in request.items)
        p.joinAll([
          folder.path,
          ...session.target.resolve([item.name]),
        ]),
    ];
    var started = false;
    try {
      started =
          await _channel.invokeMethod<bool>('start', {
            'id': id,
            'paths': paths,
            'directories': [for (final item in request.items) item.directory],
            'sizes': [for (final item in request.items) item.size],
          }) ??
          false;
    } on MissingPluginException {
      _missing = true;
    } on PlatformException {
      started = false;
    }
    if (!started) {
      if (identical(_active, session)) _active = null;
      await session.discard();
      return NativeFileDragResult.unavailable;
    }
    final result = await session.ended.future;
    if (identical(_active, session)) _active = null;
    if (session.gone) {
      // Its download failed before the drag ended.
      await session.discard();
    } else if (result == NativeFileDragResult.dropped) {
      session.awaitClaim();
    } else if (session.producing) {
      // A receiver read the files while the pointer hovered over it, and
      // then nothing was dropped.
      unawaited(session.abandon());
    } else {
      await session.discard();
    }
    return result;
  }

  Future<Object?> _handle(MethodCall call) async {
    final arguments = call.arguments;
    final id = arguments is Map ? arguments['id'] : null;
    final session = id is int ? _sessions[id] : null;
    switch (call.method) {
      case 'produce':
        return session == null ? false : await session.produce();
      case 'ended':
        final result = switch (arguments is Map ? arguments['result'] : null) {
          'dropped' => NativeFileDragResult.dropped,
          'reentered' => NativeFileDragResult.reentered,
          _ => NativeFileDragResult.cancelled,
        };
        session?.end(result);
        return null;
      case 'finished':
        session?.finish();
        return null;
    }
    throw MissingPluginException(call.method);
  }

  Future<Directory> _openRoot() async {
    final root = Directory(p.join((await _cacheDirectory()).path, 'drag-out'));
    await root.create(recursive: true);
    if (!Platform.isWindows) {
      // Downloaded copies are for this user only (dart:io creates folders
      // with the umask's permissions). The Windows cache is the user's own.
      try {
        await Process.run('chmod', ['700', root.path]);
      } on ProcessException {
        // Left as created; the receiver copies the files away at once.
      }
    }
    unawaited(_sweep(root));
    return root;
  }

  /// Removes this class's own old drag folders: `drag-*` folders (never
  /// links) directly in its cache folder that no running drag uses.
  Future<void> _sweep(Directory root) async {
    final live = {for (final session in _sessions.values) session.folder?.path};
    final cutoff = DateTime.now().subtract(nativeFileDragKeep);
    try {
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory ||
            !p.basename(entity.path).startsWith('drag-') ||
            live.contains(entity.path)) {
          continue;
        }
        try {
          final stat = await entity.stat();
          if (stat.type == FileSystemEntityType.directory &&
              stat.modified.isBefore(cutoff)) {
            await entity.delete(recursive: true);
          }
        } on FileSystemException {
          // A copy still open elsewhere is tried again next time.
        }
      }
    } on FileSystemException {
      // Nothing to clear, or not readable: no drag depends on it.
    }
  }
}

class _DragSession {
  _DragSession(this.owner, this.id, this.request);

  final ChannelNativeFileDragOut owner;
  final int id;
  final NativeFileDragRequest request;
  final ended = Completer<NativeFileDragResult>();
  Directory? folder;
  late final DragOutFolderTarget target;
  Future<bool>? _produced;
  Timer? _expiry;
  bool _gone = false;

  bool get producing => _produced != null;
  bool get gone => _gone;

  void attach(Directory folder) {
    this.folder = folder;
    target = DragOutFolderTarget(folder);
  }

  void end(NativeFileDragResult result) {
    if (!ended.isCompleted) ended.complete(result);
  }

  Future<bool> produce() => _produced ??= _produce();

  Future<bool> _produce() async {
    var complete = false;
    try {
      complete = !_gone && await request.produce(target);
    } catch (_) {
      complete = false;
    }
    if (!complete) {
      await discard();
    } else {
      // Kept until the receiver says it copied, or until the next sweep.
      _expiry?.cancel();
      _expiry = null;
    }
    return complete;
  }

  /// After a drop: a receiver that never asks for the files within
  /// [ChannelNativeFileDragOut.unclaimedDrop] gets nothing.
  void awaitClaim() {
    if (_produced != null) return;
    _expiry?.cancel();
    _expiry = Timer(owner.unclaimedDrop, () {
      if (_produced == null) unawaited(discard());
    });
  }

  /// Stops a download nothing was dropped for, then removes the folder.
  Future<void> abandon() async {
    final produced = _produced;
    _gone = true;
    if (produced != null) {
      request.abandon?.call();
      await produced;
    }
    await discard();
  }

  void finish() {
    _expiry?.cancel();
    final produced = _produced;
    if (produced == null) {
      unawaited(discard());
      return;
    }
    _expiry = Timer(owner.finishGrace, () {
      unawaited(produced.then((_) => discard()));
    });
  }

  Future<void> discard() async {
    _gone = true;
    _expiry?.cancel();
    // Until then the runner's "ended" still has to reach [start].
    if (ended.isCompleted) owner._sessions.remove(id);
    final folder = this.folder;
    if (folder == null) return;
    try {
      await folder.delete(recursive: true);
    } on FileSystemException {
      // Left for the next sweep.
    }
  }
}

/// A drag's own folder as a [LocalDownloadTarget]. Remote names are mapped
/// once with [nativeDragLocalName]; names that collide on this device get
/// " (2)", " (3)"… before the extension.
class DragOutFolderTarget implements LocalDownloadTarget {
  DragOutFolderTarget(this.folder, {bool? windows})
    : _windows = windows ?? Platform.isWindows;

  final Directory folder;
  final bool _windows;
  final _local = <String, List<String>>{};
  final _taken = <String, Set<String>>{};

  /// Local path segments (below [folder]) of remote [segments].
  List<String> resolve(List<String> segments) {
    if (segments.isEmpty) throw ArgumentError.value(segments, 'segments');
    final key = segments.join('/');
    final known = _local[key];
    if (known != null) return known;
    final parent = segments.length == 1
        ? const <String>[]
        : resolve(segments.sublist(0, segments.length - 1));
    final taken = _taken.putIfAbsent(parent.join('/'), () => <String>{});
    final wanted = nativeDragLocalName(segments.last, windows: _windows);
    var name = wanted;
    for (var index = 2; taken.contains(_fold(name)); index++) {
      final dot = wanted.lastIndexOf('.');
      name = dot > 0
          ? '${wanted.substring(0, dot)} ($index)${wanted.substring(dot)}'
          : '$wanted ($index)';
    }
    taken.add(_fold(name));
    return _local[key] = [...parent, name];
  }

  String _fold(String name) => _windows ? name.toLowerCase() : name;

  String _path(List<String> segments) {
    final path = p.joinAll([folder.path, ...resolve(segments)]);
    if (!p.isWithin(folder.path, path)) {
      throw FileSystemException('Outside the drag folder', path);
    }
    return path;
  }

  @override
  Future<void> createDirectory(List<String> segments) async {
    final path = _path(segments);
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException('Already exists', path);
    }
    await Directory(path).create();
  }

  @override
  Future<AttachmentStreamingSaveWriter> openFile(List<String> segments) async {
    final file = File(_path(segments));
    await file.create(exclusive: true);
    return _FileWriter(file, await file.open(mode: FileMode.writeOnly));
  }
}

class _FileWriter implements AttachmentStreamingSaveWriter {
  _FileWriter(this._file, this._handle);

  final File _file;
  final RandomAccessFile _handle;
  bool _closed = false;

  @override
  Future<void> write(Uint8List plaintextChunk) async {
    if (_closed) throw StateError('The file is closed.');
    await _handle.writeFrom(plaintextChunk);
  }

  @override
  Future<void> commit() async {
    if (_closed) throw StateError('The file is closed.');
    _closed = true;
    await _handle.flush();
    await _handle.close();
  }

  @override
  Future<void> abort() async {
    if (_closed) return;
    _closed = true;
    try {
      await _handle.close();
    } on FileSystemException {
      // Removed below either way.
    }
    try {
      await _file.delete();
    } on FileSystemException {
      // The whole drag folder goes with the failed drag.
    }
  }
}
