import 'package:flutter/foundation.dart';

import '../sftp/local_download_target.dart';
import 'native_file_drag_stub.dart'
    if (dart.library.io) 'native_file_drag_io.dart'
    as platform;

/// How an OS drag that left the window ended.
enum NativeFileDragResult {
  /// Released over another application; the data is produced (or already
  /// was) when that application asks for it.
  dropped,

  /// Esc, released where nothing accepts files, or the system ended it.
  cancelled,

  /// The pointer came back into this window with the button still held:
  /// the in-window drag goes on (on macOS the system drag goes on hidden
  /// until the next [NativeFileDragOut.start] takes it back or the button
  /// is released).
  reentered,

  /// No OS drag was started (unsupported, the button was already up, or
  /// another one is running).
  unavailable,
}

/// One remote entry offered to other applications.
@immutable
class NativeFileDragItem {
  const NativeFileDragItem(this.name, {required this.directory, this.size});

  /// Validated remote basename; the local name may differ where this
  /// device forbids characters (see [nativeDragLocalName]).
  final String name;
  final bool directory;

  /// A file's size as listed, told to a receiver that asks before the file
  /// is downloaded (Android); null where unknown and for folders.
  final int? size;
}

/// What leaves the window, and how to produce it.
class NativeFileDragRequest {
  const NativeFileDragRequest({
    required this.items,
    required this.produce,
    this.abandon,
  });

  final List<NativeFileDragItem> items;

  /// Writes every item into [target] (a fresh folder private to this
  /// drag). Called at most once, and only when a receiving application
  /// asks for the files: when they are dropped there, or (Linux) while the
  /// pointer is over a receiver that reads them before it accepts the drop,
  /// such as GNOME Files. Nothing is downloaded for a drag that no receiver
  /// asked. Returns whether every item is complete; a failure has already
  /// been reported to the user.
  final Future<bool> Function(LocalDownloadTarget target) produce;

  /// Called when the drag ended without a drop (Esc, released where
  /// nothing accepts it, or back in the window) while [produce] runs: it
  /// should stop and complete with false, reporting nothing.
  final void Function()? abandon;
}

/// Hands a drag that leaves the window over to the operating system, so a
/// remote file can be dropped into a file manager, the desktop or any
/// application that accepts files.
///
/// Offered on:
/// - Windows (OLE, `CF_HDROP` rendered on request) and Linux (GTK,
///   `text/uri-list`), when the mouse leaves the window mid-drag;
/// - macOS (AppKit file promises, asked for once dropped), the same way;
///   an AppKit drag can't be cancelled, so coming back in hides it and the
///   next [start] takes the same system drag back;
/// - Android (`startDragAndDrop` of `content://` URIs that
///   FileDragOutProvider serves once the receiver opens one; folders as a
///   zip), started by a long-press that moves (file_touch_drag_out.dart).
///
/// iOS drags into other apps too, but UIKit starts those itself: rows are
/// armed ahead of a hold through NativeFileDragArming
/// (native_file_drag_arming.dart, file_drag_out_ios.dart), not with this
/// class. Not offered on the web (Flutter draws into a canvas, which cannot
/// start a browser drag of files that don't exist yet).
abstract class NativeFileDragOut {
  static NativeFileDragOut? _instance;

  static NativeFileDragOut get instance =>
      _instance ??= platform.createNativeFileDragOut();

  /// Replaces the platform's implementation (tests, probes).
  static set debugInstance(NativeFileDragOut? value) => _instance = value;

  bool get isSupported;

  /// Starts an OS drag of [request] with the mouse button that is still
  /// held for the in-window drag. Completes when the OS drag ends; the
  /// files may be produced after that (an application that copies in the
  /// background asks once the drop finished).
  Future<NativeFileDragResult> start(NativeFileDragRequest request);
}

/// The name a validated remote basename gets on this device's disk:
/// characters Windows forbids (and trailing dots or spaces) become `_`, and
/// device names such as `CON` or `com1.txt` get a leading `_`. Other
/// systems take any name the remote side validated.
String nativeDragLocalName(String remote, {bool? windows}) {
  if (!(windows ?? defaultTargetPlatform == TargetPlatform.windows)) {
    return remote;
  }
  var name = remote.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
  name = name.replaceFirstMapped(
    RegExp(r'[. ]+$'),
    (match) => '_' * match[0]!.length,
  );
  final stem = name.split('.').first.toUpperCase().trimRight();
  if (RegExp(r'^(CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³]|CONIN\$|CONOUT\$)$')
      .hasMatch(stem)) {
    name = '_$name';
  }
  return name.isEmpty ? '_' : name;
}
