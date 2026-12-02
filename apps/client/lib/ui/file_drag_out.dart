import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../platform/native_file_drag.dart';
import '../ssh/file_workspace_controller.dart';
import '../ssh/scp_transfer_types.dart' show SshTransferCancelled;
import 'app_notice.dart';

/// Entries of one file tab, captured when their drag started, that can be
/// dragged out of the window and dropped into another application.
class FileDragOutEntries {
  const FileDragOutEntries(this.controller, this.parent, this.entries);

  final FileWorkspaceController controller;
  final String parent;
  final List<SftpName> entries;

  /// Files and folders only; links and special files stay in the window
  /// (a folder holding one is refused when its contents are listed).
  bool get canLeave =>
      !controller.isClosed &&
      entries.isNotEmpty &&
      entries.every(
        (entry) =>
            entry.attr.isDirectory ||
            entry.attr.mode?.type == SftpFileType.regularFile,
      );

  /// Downloads the entries through the tab's own connection when the
  /// receiving application asks for them. Progress shows in the tab's
  /// activity bar (Cancel works there); a failure is reported in [notices].
  /// A drag that ends without a drop cancels its download quietly.
  NativeFileDragRequest request(AppNotices notices) {
    var abandoned = false;
    RemoteFileActivity? running;
    return NativeFileDragRequest(
      items: [
        for (final entry in entries)
          NativeFileDragItem(
            entry.filename,
            directory: entry.attr.isDirectory,
            size: entry.attr.isDirectory ? null : entry.attr.size,
          ),
      ],
      produce: (target) async {
        try {
          await controller.downloadEntries(
            parent,
            entries,
            target,
            onActivity: (activity) {
              running = activity;
              if (abandoned) activity.cancel();
            },
          );
          return !abandoned;
        } catch (error) {
          final cancelled =
              error is SshTransferCancelled ||
              (error is RemoteFileOperationException &&
                  error.error == RemoteFileOperationError.cancelled);
          if (!cancelled && !abandoned) {
            notices.show(
              currentL10n.fileManagerDragOutFailed(
                entries.first.filename,
                fileWorkspaceErrorText(error),
              ),
              tone: AppNoticeTone.error,
            );
          }
          return false;
        }
      },
      abandon: () {
        abandoned = true;
        running?.cancel();
      },
    );
  }
}

/// The in-window [Draggable] of a remote file row that turns into an OS
/// drag when the mouse leaves the window with the button held.
///
/// Inside the window nothing changes: folders, file tabs and the listing
/// take [data] as before. Leaving the window (the platforms keep sending
/// the held pointer's moves there) starts the OS drag of [outgoing] with
/// the same button; the in-window copy of the dragged row is hidden while
/// it runs. Nothing is downloaded unless a receiver asks for the files.
/// Coming back into the window with the button still held returns to the
/// in-window drag; after a drop or Esc the runner releases the in-window
/// drag where no target is.
class FileDragOutDraggable<T extends Object> extends StatefulWidget {
  const FileDragOutDraggable({
    required this.data,
    required this.outgoing,
    required this.feedback,
    required this.child,
    this.childWhenDragging,
    super.key,
  });

  final T data;
  final FileDragOutEntries outgoing;
  final Widget feedback;
  final Widget? childWhenDragging;
  final Widget child;

  @override
  State<FileDragOutDraggable<T>> createState() =>
      _FileDragOutDraggableState<T>();
}

class _FileDragOutDraggableState<T extends Object>
    extends State<FileDragOutDraggable<T>> {
  /// Hides the in-window copy of the row while the OS drag runs.
  final _away = ValueNotifier<bool>(false);
  bool _mouse = false;
  bool _dragging = false;
  bool _handing = false;

  /// False after the pointer came back (or no OS drag could start) until a
  /// move inside the window was seen: one exit, one OS drag.
  bool _armed = true;

  @override
  void dispose() {
    _away.dispose();
    super.dispose();
  }

  void _update(DragUpdateDetails details) {
    if (!_mouse || _handing) return;
    final view = View.of(context);
    final size = view.physicalSize / view.devicePixelRatio;
    if ((Offset.zero & size).contains(details.globalPosition)) {
      _armed = true;
      return;
    }
    if (!_armed || !widget.outgoing.canLeave) return;
    unawaited(_handOff());
  }

  Future<void> _handOff() async {
    _handing = true;
    _armed = false;
    _away.value = true;
    final request = widget.outgoing.request(AppNotices.of(context));
    NativeFileDragResult result;
    try {
      result = await NativeFileDragOut.instance.start(request);
    } catch (_) {
      result = NativeFileDragResult.unavailable;
    }
    _handing = false;
    if (!mounted) return;
    switch (result) {
      case NativeFileDragResult.reentered:
      case NativeFileDragResult.unavailable:
        _away.value = false;
      case NativeFileDragResult.dropped:
      case NativeFileDragResult.cancelled:
        // The runner released the pointer; the in-window drag ends where
        // no target is. Shown again for the next drag.
        if (!_dragging) _away.value = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final outward = NativeFileDragOut.instance.isSupported;
    return Listener(
      onPointerDown: (event) => _mouse = event.kind == PointerDeviceKind.mouse,
      child: Draggable<T>(
        data: widget.data,
        feedback: ValueListenableBuilder<bool>(
          valueListenable: _away,
          builder: (context, away, feedback) =>
              away ? const SizedBox.shrink() : feedback!,
          child: widget.feedback,
        ),
        childWhenDragging: widget.childWhenDragging,
        onDragStarted: () {
          _dragging = true;
          _armed = true;
        },
        onDragUpdate: outward ? _update : null,
        onDragEnd: (_) {
          _dragging = false;
          if (!_handing) _away.value = false;
        },
        child: widget.child,
      ),
    );
  }
}
