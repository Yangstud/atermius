import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'native_file_drag.dart';
import 'native_file_drag_arming.dart';
import 'native_file_drag_io.dart' show DragOutFolderTarget, nativeFileDragKeep;
import 'transfer_foreground.dart';

NativeFileDragArming createNativeFileDragArming() =>
    ChannelNativeFileDragArming();

/// The runner's side: ios/Runner/FileDragOutChannel.swift.
const nativeFileDragArmingChannel = 'atermius/file_drag_out_ios';

/// iOS rows armed over `atermius/file_drag_out_ios`: Dart sends `enable`,
/// `arm` and `disarm`; the runner reports `lift`, `began` and `ended`, asks
/// for the files with `produce` once a receiving app wants them (answered
/// with the local path of every entry, or null) and reports `finished` when
/// the receiver has them. UIKit doesn't always say so (a receiver that
/// cancelled its copy, or went away), so produced files also go after
/// [keep], like the desktop drags'. Every drag that is produced gets its own
/// folder (created owner-only) in the same cache folder the desktop drags
/// use; only folders created there are ever deleted.
class ChannelNativeFileDragArming implements NativeFileDragArming {
  ChannelNativeFileDragArming({
    MethodChannel? channel,
    Future<Directory> Function()? cacheDirectory,
    bool? supported,
    @visibleForTesting this.finishGrace = const Duration(seconds: 15),
    @visibleForTesting this.unclaimedDrop = const Duration(minutes: 10),
    @visibleForTesting this.keep = nativeFileDragKeep,
  }) : _channel = channel ?? const MethodChannel(nativeFileDragArmingChannel),
       _cacheDirectory = cacheDirectory ?? getApplicationCacheDirectory,
       _supported = supported ?? (!kIsWeb && Platform.isIOS) {
    _channel.setMethodCallHandler(_handle);
  }

  final MethodChannel _channel;
  final Future<Directory> Function() _cacheDirectory;
  final bool _supported;

  /// How long a folder stays after the receiver reported the end of its
  /// transfer.
  final Duration finishGrace;

  /// How long a drop may wait for the receiver to ask for the files.
  final Duration unclaimedDrop;

  /// How long produced files stay when the runner never reports that the
  /// receiver has them ([nativeFileDragKeep]).
  final Duration keep;

  bool _missing = false;
  int _holders = 0;
  int _nextId = 0;
  _ArmedDrag? _armed;
  final _drags = <int, _ArmedDrag>{};
  Future<Directory>? _root;

  @override
  bool get isSupported => _supported && !_missing;

  @override
  void retain() {
    _holders++;
    if (_holders == 1 && isSupported) unawaited(_enable(true));
  }

  @override
  void release() {
    if (_holders == 0) return;
    _holders--;
    if (_holders > 0) return;
    _dropArmed();
    if (isSupported) unawaited(_enable(false));
  }

  Future<void> _enable(bool enabled) async {
    // The first file list of a run also clears what an earlier run left.
    if (enabled) _root ??= _openRoot();
    await _invoke('enable', {'enabled': enabled});
  }

  @override
  NativeFileDragArmed? arm(
    Rect rect,
    NativeFileDragRequest request,
    NativeFileDragArmingEvents events,
  ) {
    if (!isSupported ||
        _holders == 0 ||
        request.items.isEmpty ||
        rect.isEmpty ||
        !rect.isFinite) {
      return null;
    }
    // The runner keeps one armed row; a new touch replaces it.
    _dropArmed();
    final drag = _ArmedDrag(this, ++_nextId, request, events);
    _armed = drag;
    _drags[drag.id] = drag;
    unawaited(
      _invoke('arm', {
        'id': drag.id,
        'rect': [rect.left, rect.top, rect.width, rect.height],
        'items': [
          for (final item in request.items)
            {'name': item.name, 'directory': item.directory},
        ],
      }),
    );
    return drag;
  }

  void _dropArmed() {
    final armed = _armed;
    _armed = null;
    if (armed != null && !armed.lifted) _drags.remove(armed.id);
  }

  void _disarm(_ArmedDrag drag) {
    if (drag.lifted) return;
    if (identical(_armed, drag)) _armed = null;
    if (_drags.remove(drag.id) == null) return;
    unawaited(_invoke('disarm', {'id': drag.id}));
  }

  Future<void> _invoke(String method, Map<String, Object?> arguments) async {
    try {
      await _channel.invokeMethod<Object?>(method, arguments);
    } on MissingPluginException {
      _missing = true;
    } on PlatformException {
      // The row just isn't armed; the hold opens the menu as before.
    }
  }

  Future<Object?> _handle(MethodCall call) async {
    final arguments = call.arguments;
    final id = arguments is Map ? arguments['id'] : null;
    final drag = id is int ? _drags[id] : null;
    switch (call.method) {
      case 'lift':
        if (drag != null && identical(_armed, drag)) _armed = null;
        drag?.lift();
        return null;
      case 'began':
        drag?.begin();
        return null;
      case 'ended':
        final result = arguments is Map && arguments['result'] == 'dropped'
            ? NativeFileDragResult.dropped
            : NativeFileDragResult.cancelled;
        final began = arguments is Map && arguments['began'] == true;
        drag?.end(result, began: began);
        return null;
      case 'produce':
        return drag == null ? null : await drag.produce();
      case 'finished':
        drag?.finish();
        return null;
    }
    throw MissingPluginException(call.method);
  }

  Future<Directory> _openRoot() async {
    final root = Directory(p.join((await _cacheDirectory()).path, 'drag-out'));
    await root.create(recursive: true);
    unawaited(_sweep(root));
    return root;
  }

  /// Removes this class's own old drag folders: `drag-*` folders (never
  /// links) directly in its cache folder that no running drag uses. A drag
  /// whose files were produced only waits for its receiver: its folder goes
  /// like any other once old enough (its timer may have been held up while
  /// the app was suspended).
  Future<void> _sweep(Directory root) async {
    final live = <String>{};
    final settled = <String, _ArmedDrag>{};
    for (final drag in _drags.values) {
      final path = drag.folder?.path;
      if (path == null) continue;
      if (drag.settled) {
        settled[path] = drag;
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
            final drag = settled[entity.path];
            if (drag != null) {
              await drag.discard();
            } else {
              await entity.delete(recursive: true);
            }
          }
        } on FileSystemException {
          // Tried again next time.
        }
      }
    } on FileSystemException {
      // Nothing to clear, or not readable: no drag depends on it.
    }
  }
}

class _ArmedDrag implements NativeFileDragArmed {
  _ArmedDrag(this.owner, this.id, NativeFileDragRequest request, this.events)
    : _request = request;

  final ChannelNativeFileDragArming owner;
  @override
  final int id;

  /// Dropped once the files are complete or the drag is gone: it holds the
  /// tab's controller (and its connection) through its callbacks.
  NativeFileDragRequest? _request;
  final NativeFileDragArmingEvents events;
  bool lifted = false;
  bool _ended = false;
  Directory? folder;
  Future<List<String>?>? _produced;
  Timer? _expiry;
  bool _gone = false;
  bool _complete = false;
  bool _finished = false;

  /// The drag is over and its files are complete: only the receiver is
  /// left to wait for.
  bool get settled => _complete && !_gone && _ended;

  @override
  void disarm() => owner._disarm(this);

  void lift() {
    if (lifted) return;
    lifted = true;
    events.lifted?.call();
  }

  void begin() => events.began?.call();

  void end(NativeFileDragResult result, {required bool began}) {
    if (_ended) return;
    _ended = true;
    events.ended?.call(result, began: began);
    if (result == NativeFileDragResult.dropped || _produced != null) {
      _awaitClaim();
    } else {
      unawaited(discard());
    }
  }

  Future<List<String>?> produce() => _produced ??= _produce();

  Future<List<String>?> _produce() async {
    _expiry?.cancel();
    _expiry = null;
    try {
      final request = _request;
      if (_gone || request == null) return null;
      final root = await (owner._root ??= owner._openRoot());
      final folder = this.folder = await root.createTemp('drag-');
      unawaited(owner._sweep(root));
      final target = DragOutFolderTarget(folder);
      final paths = [
        for (final item in request.items)
          p.joinAll([
            folder.path,
            ...target.resolve([item.name]),
          ]),
      ];
      if (!_gone &&
          await _keepingAlive(() => request.produce(target)) &&
          !_gone) {
        _complete = true;
        _request = null;
        // Kept until the runner reports that the receiver has them (see
        // [finish]), or for [ChannelNativeFileDragArming.keep].
        if (!_finished) {
          _expiry = Timer(owner.keep, () => unawaited(discard()));
        }
        return paths;
      }
    } catch (_) {
      // Reported by the request where the user can see it.
    }
    await discard();
    return null;
  }

  /// On iPhone the drop lands in another app, so this one is usually in
  /// the background by now: the download runs under a background-time lease
  /// like other transfers (and without one if none can be had).
  static Future<bool> _keepingAlive(Future<bool> Function() action) async {
    var started = false;
    try {
      return await transferForeground.run('download', () {
        started = true;
        return action();
      });
    } catch (_) {
      if (started) rethrow;
      return action();
    }
  }

  /// After a drop: a receiver that never asks for the files within
  /// [ChannelNativeFileDragArming.unclaimedDrop] gets nothing.
  void _awaitClaim() {
    if (_produced != null) return;
    _expiry?.cancel();
    _expiry = Timer(owner.unclaimedDrop, () {
      if (_produced == null) unawaited(discard());
    });
  }

  void finish() {
    _finished = true;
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
    if (identical(owner._drags[id], this)) owner._drags.remove(id);
    final folder = this.folder;
    if (folder == null) return;
    try {
      await folder.delete(recursive: true);
    } on FileSystemException {
      // Left for the next sweep.
    }
  }
}
