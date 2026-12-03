import 'dart:ui' show Rect;

import 'native_file_drag.dart';
import 'native_file_drag_arming_stub.dart'
    if (dart.library.io) 'native_file_drag_arming_io.dart'
    as platform;

/// What the system did with an armed row.
class NativeFileDragArmingEvents {
  const NativeFileDragArmingEvents({this.lifted, this.began, this.ended});

  /// The row lifted under the finger after a hold: the system took over the
  /// touch (or will, once the finger moves).
  final void Function()? lifted;

  /// The finger moved: the drag runs and the row's touch is over.
  final void Function()? began;

  /// The drag (or a lift that ended without moving, [began] false) is over.
  final void Function(NativeFileDragResult result, {required bool began})?
  ended;
}

/// One armed row; [disarm] when its touch ended without a lift.
abstract class NativeFileDragArmed {
  int get id;
  void disarm();
}

/// iOS: drags into other apps that the system starts itself.
///
/// UIKit can't start a drag from code. A UIDragInteraction on the Flutter
/// view recognizes a touch-and-hold and asks for the items right away,
/// without waiting for Dart. So every touch on a row that can leave arms that
/// row at once ([arm]: where it is and what it offers); if the hold lifts it,
/// the system runs the drag, and the request's `produce` downloads the
/// entries only when the receiving app asks for them after a drop. Touches
/// anywhere else are never taken. The interaction is on while a file list
/// holds it ([retain] / [release]).
///
/// Not offered elsewhere: desktops and Android start their drags with
/// [NativeFileDragOut.start].
abstract class NativeFileDragArming {
  static NativeFileDragArming? _instance;

  static NativeFileDragArming get instance =>
      _instance ??= platform.createNativeFileDragArming();

  /// Replaces the platform's implementation (tests).
  static set debugInstance(NativeFileDragArming? value) => _instance = value;

  bool get isSupported;

  /// A file list that can arm rows is on screen; balanced by [release].
  void retain();
  void release();

  /// Arms the row at [rect] (global logical pixels) for the touch that just
  /// went down on it, replacing any other armed row. Null when nothing can be
  /// armed (unsupported, no file list holds the interaction, no items).
  NativeFileDragArmed? arm(
    Rect rect,
    NativeFileDragRequest request,
    NativeFileDragArmingEvents events,
  );
}
