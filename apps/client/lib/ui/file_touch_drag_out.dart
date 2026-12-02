import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../platform/native_file_drag.dart';
import 'app_notice.dart';
import 'file_drag_out.dart';

/// Phones and tablets: a long-press on a file row can also take the row out
/// of the app (Android; iOS arms its rows through its own interaction).
bool get touchFileDragOutPlatform =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// The long-press of a remote file row on a touch platform.
///
/// Holding the row selects it ([onHold]); moving the finger while it is
/// still down then hands the row to the system as a drag to another app
/// (a file manager, a chat, the desktop in DeX), which downloads it only
/// when it is dropped there. Releasing without moving opens the entry menu
/// ([onMenu]) where the row was held, so the menu never comes up under a
/// drag. Where nothing can leave (no [outgoing], links, a closed tab,
/// another platform) the menu opens as soon as the hold is recognized, as
/// it always did. Taps and double taps go to [child] untouched.
class FileLongPressDragOut extends StatefulWidget {
  const FileLongPressDragOut({
    required this.child,
    this.outgoing,
    this.onHold,
    this.onMenu,
    super.key,
  });

  /// The entries a drag takes out; null: the long-press only opens the menu.
  final FileDragOutEntries? outgoing;

  /// The hold was recognized while the drag is still possible.
  final VoidCallback? onHold;

  /// Opens the entry menu at a global position; null disables the
  /// long-press altogether.
  final ValueChanged<Offset>? onMenu;

  final Widget child;

  @override
  State<FileLongPressDragOut> createState() => _FileLongPressDragOutState();
}

class _FileLongPressDragOutState extends State<FileLongPressDragOut> {
  /// Where the current hold began, while it may still become a drag.
  Offset? _origin;
  PointerDeviceKind? _kind;
  bool _handing = false;

  bool get _canLeave {
    final outgoing = widget.outgoing;
    return touchFileDragOutPlatform &&
        !_handing &&
        outgoing != null &&
        outgoing.canLeave &&
        NativeFileDragOut.instance.isSupported;
  }

  void _down(PointerDownEvent event) => _kind = event.kind;

  void _start(LongPressStartDetails details) {
    _origin = null;
    if (!_canLeave) {
      widget.onMenu?.call(details.globalPosition);
      return;
    }
    _origin = details.globalPosition;
    unawaited(Feedback.forLongPress(context));
    widget.onHold?.call();
  }

  void _move(LongPressMoveUpdateDetails details) {
    final origin = _origin;
    if (origin == null) return;
    final slop = computeHitSlop(
      _kind ?? PointerDeviceKind.touch,
      MediaQuery.maybeGestureSettingsOf(context),
    );
    if ((details.globalPosition - origin).distance < slop) return;
    _origin = null;
    final outgoing = widget.outgoing;
    if (outgoing == null || !outgoing.canLeave) return;
    unawaited(_handOff(outgoing));
  }

  void _end(LongPressEndDetails details) {
    final origin = _origin;
    _origin = null;
    if (origin != null) widget.onMenu?.call(origin);
  }

  Future<void> _handOff(FileDragOutEntries outgoing) async {
    _handing = true;
    try {
      // The system drag takes over the finger (Flutter sees it cancelled)
      // and the future completes when it is dropped or given up.
      await NativeFileDragOut.instance.start(
        outgoing.request(AppNotices.of(context)),
      );
    } catch (_) {
      // Nothing started; the row stays where it is.
    } finally {
      _handing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onMenu != null;
    return Listener(
      onPointerDown: _down,
      child: GestureDetector(
        onLongPressStart: enabled ? _start : null,
        onLongPressMoveUpdate: enabled ? _move : null,
        onLongPressEnd: enabled ? _end : null,
        onLongPressCancel: enabled ? () => _origin = null : null,
        child: widget.child,
      ),
    );
  }
}
