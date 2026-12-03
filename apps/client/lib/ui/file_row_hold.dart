import 'package:flutter/widgets.dart';

import 'file_drag_out.dart';
import 'file_drag_out_ios.dart';
import 'file_touch_drag_out.dart';

/// The long-press (touch-and-hold) of a remote file row, by the device the
/// app runs on:
/// - Android: a hold that moves hands the row to a system drag into another
///   app, a hold released in place opens the entry menu
///   ([FileLongPressDragOut]);
/// - iOS: every touch arms the row for UIKit's own lift into another app,
///   and a hold that ends without a drag opens the menu
///   ([IosFileDragOutHold]);
/// - elsewhere (desktops, whose rows drag out with the mouse, and the web)
///   the hold opens the menu at once, as it always did.
///
/// Taps, double taps and the [child]'s semantics are left alone; a screen
/// reader's long-press still opens the menu on every platform.
class FileRowHold extends StatelessWidget {
  const FileRowHold({
    required this.child,
    this.outgoing,
    this.onHold,
    this.onMenu,
    super.key,
  });

  /// The entries a drag takes out; null: the hold only opens the menu.
  final FileDragOutEntries? outgoing;

  /// The hold was recognized while a drag is still possible (the row is
  /// selected then; the menu waits for the end of the hold).
  final VoidCallback? onHold;

  /// Opens the entry menu at a global position; null disables the hold.
  final ValueChanged<Offset>? onMenu;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (touchFileDragOutPlatform) {
      return FileLongPressDragOut(
        outgoing: outgoing,
        onHold: onHold,
        onMenu: onMenu,
        child: child,
      );
    }
    if (iosFileDragOutPlatform) {
      return IosFileDragOutHold(
        outgoing: outgoing,
        onHold: onHold,
        onMenu: onMenu,
        child: child,
      );
    }
    final menu = onMenu;
    return GestureDetector(
      onLongPressStart: menu == null
          ? null
          : (details) => menu(details.globalPosition),
      child: child,
    );
  }
}
