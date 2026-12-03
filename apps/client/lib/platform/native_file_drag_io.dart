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

/// The runners' side: windows/runner/file_drag_out.cpp,
/// linux/runner/file_drag_out.cc and macos/Runner/FileDragOutChannel.swift.
const nativeFileDragChannel = 'atermius/file_drag_out';

/// How long a dragged-out copy stays after the receiver got it, unless the
/// receiver reports the end of its copy sooner (Windows receivers that copy
/// in the background do, and macOS once every promised item was moved where
/// the receiver wanted it; most others never say). Folders older than this
/// that no running drag uses (an earlier run's, or ones whose timer was held
/// up while the device slept) are removed when the next drag starts and on
/// the first drag view of a run. Receivers copy long before.
const nativeFileDragKeep = Duration(hours: 1);

/// The OS drag of one request: Dart asks the runner to `start` it with the
/// local paths the items will have; the runner calls back `produce` once
/// the receiving application asks for the files, `ended` when the OS drag
/// is over and `finished` when a receiver that copied in the background
/// reported the end of its copy (macOS: when every file promise was
/// answered). On Android, where receivers read the files through a content
/// URI for as long as they like, Dart asks `reading` {id} before it removes
/// produced files the receiver never reported done with. Every drag gets
/// its own folder in an owner-only `drag-out` folder of the app's cache;
/// only folders this class created there are ever deleted.
class ChannelNativeFileDragOut implements NativeFileDragOut {
  ChannelNativeFileDragOut({
    MethodChannel? channel,
    Future<Directory> Function()? cacheDirectory,
    bool? supported,
    @visibleForTesting this.finishGrace = const Duration(seconds: 15),
    @visibleForTesting this.unclaimedDrop = const Duration(minutes: 10),
    @visibleForTesting this.keep = nativeFileDragKeep,
    @visibleForTesting bool? tracksReaders,
  }) : _channel = channel ?? const MethodChannel(nativeFileDragChannel),
       _cacheDirectory = cacheDirectory ?? getApplicationCacheDirectory,
       _supported =
           supported ??
           (!kIsWeb &&
               (Platform.isWindows ||
                   Platform.isLinux ||
                   Platform.isMacOS ||
                   Platform.isAndroid)),
       _tracksReaders = tracksReaders ?? (!kIsWeb && Platform.isAndroid) {
    _channel.setMethodCallHandler(_handle);
  }

  final MethodChannel _channel;
  final Future<Directory> Function() _cacheDirectory;
  final bool _supported;

  /// The runner knows whether a receiver still reads a drag's files
  /// (Android: FileDragOut.kt answers `reading`).
  final bool _tracksReaders;

  /// How long a folder stays after the receiver reported the end of its
  /// copy.
  final Duration finishGrace;

  /// How long a drop may wait for the receiver to ask for the files.
  final Duration unclaimedDrop;

  /// How long produced files stay when the receiver never reports the end
  /// of its copy ([nativeFileDragKeep]); as long again while it still
  /// reads them (Android).
  final Duration keep;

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

  /// Whether a receiver still has drag [id]'s files open: an Android
  /// receiver reads a URI from the folder for as long as it likes (and a
  /// folder is zipped from it while it reads).
  Future<bool> _reading(int id) async {
    if (!_tracksReaders) return false;
    try {
      return await _channel.invokeMethod<bool>('reading', {'id': id}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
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
  /// links) directly in its cache folder that no running drag uses. A drag
  /// whose files were dropped and produced only waits for its receiver to
  /// copy them: its folder goes like any other once old enough, unless the
  /// receiver still reads it.
  Future<void> _sweep(Directory root) async {
    final live = <String>{};
    final settled = <String, _DragSession>{};
    for (final session in _sessions.values) {
      final path = session.folder?.path;
      if (path == null) continue;
      if (session.settled) {
        settled[path] = session;
      } else {
        live.add(path);
      }
    }
    final cutoff = DateTime.now().subtract(keep);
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
            final session = settled[entity.path];
            if (session != null) {
              await session.expire();
            } else {
              await entity.delete(recursive: true);
            }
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
  _DragSession(this.owner, this.id, NativeFileDragRequest request)
    : _request = request;

  final ChannelNativeFileDragOut owner;
  final int id;

  /// Dropped once the files are complete or the drag is gone: it holds the
  /// tab's controller (and its connection) through its callbacks.
  NativeFileDragRequest? _request;
  final ended = Completer<NativeFileDragResult>();
  Directory? folder;
  late final DragOutFolderTarget target;
  Future<bool>? _produced;
  bool _complete = false;
  Timer? _expiry;
  bool _gone = false;

  bool get producing => _produced != null;
  bool get gone => _gone;

  /// The drag is over and its files are complete: only the receiver's copy
  /// is left to wait for.
  bool get settled => _complete && !_gone && ended.isCompleted;

  void attach(Directory folder) {
    this.folder = folder;
    target = DragOutFolderTarget(folder);
  }

  void end(NativeFileDragResult result) {
    if (!ended.isCompleted) ended.complete(result);
  }

  Future<bool> produce() => _produced ??= _produce();

  Future<bool> _produce() async {
    final request = _request;
    var complete = false;
    try {
      complete = !_gone && request != null && await request.produce(target);
    } catch (_) {
      complete = false;
    }
    if (!complete || _gone) {
      await discard();
      return false;
    }
    _complete = true;
    _request = null;
    // Kept until the receiver says it copied (see [finish]), or for
    // [ChannelNativeFileDragOut.keep]: most receivers never say.
    _expiry?.cancel();
    _keep();
    return true;
  }

  void _keep() => _expiry = Timer(owner.keep, () => unawaited(expire()));

  /// The produced files were kept long enough: they go, unless a receiver
  /// still reads them (then they stay as long again).
  Future<void> expire() async {
    if (_gone) return;
    final reading = await owner._reading(id);
    if (_gone) return;
    if (!reading) {
      await discard();
    } else if (!(_expiry?.isActive ?? false)) {
      // Unless [finish] (or the timer the sweep came early for) took over.
      _keep();
    }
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
      _request?.abandon?.call();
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
    _request = null;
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
/// " (2)", " (3)"… before the extension. Names that differ only in case
/// collide where the file system ignores case: Windows, and macOS (whose
/// APFS volumes do by default). A name inside a dragged folder that still
/// finds its place taken (APFS also treats the composed and decomposed
/// forms of an accented name as one) gets the next free one when it is
/// created; the dragged entries themselves keep the paths the runner was
/// given.
class DragOutFolderTarget implements LocalDownloadTarget {
  DragOutFolderTarget(this.folder, {bool? windows, bool? caseInsensitive})
    : _windows = windows ?? Platform.isWindows,
      _caseInsensitive =
          caseInsensitive ??
          ((windows ?? Platform.isWindows) || Platform.isMacOS);

  final Directory folder;
  final bool _windows;
  final bool _caseInsensitive;
  final _local = <String, List<String>>{};
  final _taken = <String, Set<String>>{};

  /// Remote paths (joined with `/`) this target created.
  final _created = <String>{};

  /// How often one entry may move on to a further name.
  static const _maxRenames = 32;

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

  String _fold(String name) => _caseInsensitive ? name.toLowerCase() : name;

  /// [segments] found their local name taken on disk by another remote
  /// entry whose name the file system treats as the same (this folder holds
  /// nothing else): they move on to the next free name, and whatever was
  /// mapped below them with it. False for the dragged entries themselves,
  /// whose paths the runner already has, and for an entry that was itself
  /// created before.
  bool _moveOn(List<String> segments) {
    final key = segments.join('/');
    if (segments.length < 2 || _created.contains(key)) return false;
    _local.remove(key);
    _local.removeWhere((known, _) => known.startsWith('$key/'));
    // The taken name stays taken, so this picks the next one.
    resolve(segments);
    return true;
  }

  String _path(List<String> segments) {
    final path = p.joinAll([folder.path, ...resolve(segments)]);
    if (!p.isWithin(folder.path, path)) {
      throw FileSystemException('Outside the drag folder', path);
    }
    return path;
  }

  static Future<bool> _exists(String path) async =>
      await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.notFound;

  @override
  Future<void> createDirectory(List<String> segments) async {
    for (var attempt = 0; ; attempt++) {
      final path = _path(segments);
      if (!await _exists(path)) {
        await Directory(path).create();
        _created.add(segments.join('/'));
        return;
      }
      if (attempt >= _maxRenames || !_moveOn(segments)) {
        throw FileSystemException('Already exists', path);
      }
    }
  }

  @override
  Future<AttachmentStreamingSaveWriter> openFile(List<String> segments) async {
    for (var attempt = 0; ; attempt++) {
      final file = File(_path(segments));
      try {
        await file.create(exclusive: true);
      } on FileSystemException {
        if (attempt >= _maxRenames ||
            !await _exists(file.path) ||
            !_moveOn(segments)) {
          rethrow;
        }
        continue;
      }
      _created.add(segments.join('/'));
      return _FileWriter(file, await file.open(mode: FileMode.writeOnly));
    }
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
