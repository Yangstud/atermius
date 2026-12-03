import 'dart:ui' show Rect;

import 'native_file_drag.dart';
import 'native_file_drag_arming.dart';

NativeFileDragArming createNativeFileDragArming() => const _Unsupported();

/// The browser: no system drags out of a Flutter canvas.
class _Unsupported implements NativeFileDragArming {
  const _Unsupported();

  @override
  bool get isSupported => false;

  @override
  void retain() {}

  @override
  void release() {}

  @override
  NativeFileDragArmed? arm(
    Rect rect,
    NativeFileDragRequest request,
    NativeFileDragArmingEvents events,
  ) => null;
}
