import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../platform/native_file_drag_arming.dart';
import 'app_notice.dart';
import 'file_drag_out.dart';

/// iOS: rows can be dragged into other apps (iPhone from iOS 15, iPad in
/// Split View, Slide Over and Stage Manager).
bool get iosFileDragOutPlatform =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// The touch-and-hold of a remote file row on iOS.
///
/// Holding the row lifts it (UIKit's own lift, see [NativeFileDragArming]);
/// moving the finger then drags it into another app, which downloads it
/// only when it is dropped there. Releasing without moving opens the entry
/// menu ([onMenu]) where the row was touched, so the menu never comes up
/// under a drag; the row is selected ([onHold]) once the hold is seen.
/// Where nothing can leave (no [outgoing], links, a closed tab, not iOS)
/// the menu opens as soon as the hold is recognized, as it always did.
/// Taps and double taps go to [child] untouched.
class IosFileDragOutHold extends StatefulWidget {
  const IosFileDragOutHold({
    required this.child,
    this.outgoing,
    this.onHold,
    this.onMenu,
    super.key,
  });

  /// The entries a drag takes out; null: the hold only opens the menu.
  final FileDragOutEntries? outgoing;

  /// The hold was recognized while a drag is still possible.
  final VoidCallback? onHold;

  /// Opens the entry menu at a global position; null disables the hold.
  final ValueChanged<Offset>? onMenu;

  final Widget child;

  @override
  State<IosFileDragOutHold> createState() => _IosFileDragOutHoldState();
}

/// One touch on the row, from down to the end of whatever it became.
///
/// UIKit lifts the row after its own hold delay and may or may not cancel
/// Flutter's touch while the row is lifted; Flutter may see the long-press
/// before or after the lift, or a tap. (In the iOS simulator the lift comes
/// at about 330 ms and the touch is cancelled right after it, before
/// Flutter's long-press; the other orders are handled all the same.) The menu is opened once, at the
/// end: by Flutter's long-press end, or by the lift ending without a drag
/// after UIKit took the touch. A drag never opens it; a tap never does.
class _Press {
  _Press(this.pointer, this.position);

  final int pointer;
  final Offset position;
  NativeFileDragArmed? armed;
  bool lifted = false;
  bool began = false;
  bool nativeEnded = false;
  bool longPressed = false;
  bool longEnded = false;
  bool up = false;
  bool cancelled = false;
  bool held = false;
  bool settled = false;

  bool get down => !up && !cancelled;
}

class _IosFileDragOutHoldState extends State<IosFileDragOutHold> {
  /// The platform side this row holds on (and arms rows with), if any.
  NativeFileDragArming? _arming;
  _Press? _press;

  @override
  void initState() {
    super.initState();
    final arming = NativeFileDragArming.instance;
    if (iosFileDragOutPlatform && arming.isSupported) {
      arming.retain();
      _arming = arming;
    }
  }

  @override
  void dispose() {
    _press?.armed?.disarm();
    _press = null;
    _arming?.release();
    super.dispose();
  }

  void _down(PointerDownEvent event) {
    final current = _press;
    // A second finger doesn't start another hold.
    if (current != null && current.down) return;
    _press = null;
    final arming = _arming;
    final outgoing = widget.outgoing;
    final box = context.findRenderObject();
    if (arming == null ||
        widget.onMenu == null ||
        outgoing == null ||
        !outgoing.canLeave ||
        box is! RenderBox ||
        !box.hasSize) {
      return;
    }
    final press = _Press(event.pointer, event.position);
    press.armed = arming.arm(
      box.localToGlobal(Offset.zero) & box.size,
      outgoing.request(AppNotices.of(context)),
      NativeFileDragArmingEvents(
        lifted: () => _lifted(press),
        began: () => _began(press),
        ended: (_, {required began}) => _ended(press),
      ),
    );
    if (press.armed != null) _press = press;
  }

  _Press? _current(int pointer) {
    final press = _press;
    return press != null && press.pointer == pointer ? press : null;
  }

  void _up(PointerUpEvent event) {
    final press = _current(event.pointer);
    if (press == null) return;
    press.up = true;
    if (!press.lifted) press.armed?.disarm();
    _settle(press);
  }

  void _cancel(PointerCancelEvent event) {
    final press = _current(event.pointer);
    if (press == null || !press.down) return;
    press.cancelled = true;
    if (!press.lifted) press.armed?.disarm();
    _settle(press);
  }

  void _longStart(LongPressStartDetails details) {
    final press = _press;
    if (press == null || !press.down) {
      // Nothing can leave: the menu as it always was.
      widget.onMenu?.call(details.globalPosition);
      return;
    }
    press.longPressed = true;
    _hold(press);
  }

  void _longEnd(LongPressEndDetails details) {
    final press = _press;
    if (press == null) return;
    press.longEnded = true;
    _settle(press);
  }

  void _lifted(_Press press) {
    press.lifted = true;
    _hold(press);
  }

  void _began(_Press press) {
    press.began = true;
    // UIKit cancels the touch once the drag runs; make sure Flutter's
    // gestures (tap, long-press, scrolling) let go of it now either way.
    if (press.down) GestureBinding.instance.cancelPointer(press.pointer);
    _settle(press);
  }

  void _ended(_Press press) {
    press.nativeEnded = true;
    _settle(press);
  }

  void _hold(_Press press) {
    if (press.held || !mounted) return;
    press.held = true;
    widget.onHold?.call();
  }

  void _settle(_Press press) {
    if (press.settled || !mounted) return;
    if (press.began) {
      // A drag: no menu.
      press.settled = true;
    } else if (press.longEnded) {
      // Flutter saw the whole hold.
      _menu(press);
    } else if (press.up && !press.longPressed) {
      // Released before the long-press: Flutter took it as a tap.
      press.settled = true;
    } else if (press.cancelled && press.lifted && press.nativeEnded) {
      // UIKit took the touch for the lift, which ended without a drag.
      _menu(press);
    }
    // Otherwise the rest is still to come (the lift's end, or a touch
    // that something else took and that never lifts).
  }

  void _menu(_Press press) {
    press.settled = true;
    widget.onMenu?.call(press.position);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onMenu != null;
    return Listener(
      onPointerDown: _down,
      onPointerUp: _up,
      onPointerCancel: _cancel,
      child: GestureDetector(
        onLongPressStart: enabled ? _longStart : null,
        onLongPressEnd: enabled ? _longEnd : null,
        child: widget.child,
      ),
    );
  }
}
