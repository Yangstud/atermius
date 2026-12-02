import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:xterm/xterm.dart';

import '../desktop/desktop_display.dart';
import '../ssh/file_workspace_controller.dart';
import 'app_motion.dart';

typedef WorkspacePreviewBuilder = Widget? Function(BuildContext, String);

/// Displays a hovered tab in the workspace. Touch-and-hold previews use a
/// cached thumbnail of the committed page as it leaves the viewport.
class WorkspacePreviewViewport extends StatefulWidget {
  const WorkspacePreviewViewport({
    super.key,
    required this.scope,
    required this.selectedId,
    required this.tabIds,
    required this.groups,
    this.child,
    this.pageBuilder,
    this.contentState,
  }) : assert((child == null) != (pageBuilder == null));

  final String? scope;
  final String selectedId;
  final Set<String> tabIds;
  final List<List<String>> groups;
  final Widget? child;

  /// Builds the workspace with a temporary display tab while its menu is open.
  final Widget Function(String? previewId)? pageBuilder;

  /// What a tab shows that can change while it is in the background (see
  /// [workspaceTabPreviewState]). A picture taken when the tab was left is
  /// shown only while this still compares equal; after that the preview is
  /// the tab's live content (the `fallback` of
  /// [WorkspacePreviewViewportState.preview]).
  final Object? Function(String id)? contentState;

  String windowFor(String id) {
    for (final group in groups) {
      if (group.contains(id)) return group.join('\u0000');
    }
    return id;
  }

  @override
  State<WorkspacePreviewViewport> createState() =>
      WorkspacePreviewViewportState();
}

class WorkspacePreviewViewportState extends State<WorkspacePreviewViewport> {
  String? _hoveredId;
  Timer? _hoverTimer;
  String? _lastBuiltPreview;
  String? _motionTarget;

  void hoverTab(String? id) {
    _hoverTimer?.cancel();
    if (id == null && _hoveredId == null) return;
    // A short dwell filters out a sweep over the list. Once previewing,
    // coalesce the exit and enter at a shared row edge into one transition.
    final delay = _hoveredId == null
        ? const Duration(milliseconds: 180)
        : Duration.zero;
    _hoverTimer = Timer(delay, () {
      if (!mounted) return;
      final current = widget.windowFor(widget.selectedId);
      final target =
          id != null &&
              widget.scope != null &&
              widget.tabIds.contains(id) &&
              widget.windowFor(id) != current
          ? id
          : null;
      if (target == _hoveredId) return;
      if (_lastBuiltPreview == null && target != null) _remember(current);
      setState(() => _hoveredId = target);
    });
  }

  final _images = <String, ui.Image>{};
  final _states = <String, List<Object?>>{};
  final _revision = ValueNotifier(0);

  // Pictures replaced or dropped while a preview may still be painting them.
  // The preview lets go of them on the next revision; they are disposed once
  // the frame after it is drawn, never while on screen.
  final _retired = <ui.Image>[];
  bool _refreshScheduled = false;

  // A popup or a sheet can outlive the tab (or unlocked workspace) it shows.
  void _refreshOpenPreview() {
    if (_refreshScheduled) return;
    _refreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refreshScheduled = false;
      if (mounted) _revision.value++;
      _disposeAfterNextFrame(_retired);
    });
  }

  static void _disposeAfterNextFrame(List<ui.Image> images) {
    if (images.isEmpty) return;
    final pending = [...images];
    images.clear();
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        for (final image in pending) {
          image.dispose();
        }
      })
      ..scheduleFrame();
  }

  void _retire(ui.Image? image) {
    if (image == null) return;
    _retired.add(image);
    _refreshOpenPreview();
  }

  List<Object?> _stateOf(String window) => [
    for (final id in window.split('\u0000')) widget.contentState?.call(id),
  ];

  void _remember(String window) {
    final boundary = context.findRenderObject() as _WindowPreviewBoundary?;
    final image = boundary?.thumbnail();
    if (image == null) return;
    _retire(_images.remove(window));
    _images[window] = image;
    _states[window] = _stateOf(window);
    if (_images.length > 24) {
      final oldest = _images.keys.first;
      _states.remove(oldest);
      _retire(_images.remove(oldest));
    }
  }

  @override
  void didUpdateWidget(WorkspacePreviewViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hovered = _hoveredId;
    if (widget.scope != oldWidget.scope ||
        widget.selectedId != oldWidget.selectedId ||
        (hovered != null &&
            (!widget.tabIds.contains(hovered) ||
                widget.windowFor(hovered) != oldWidget.windowFor(hovered)))) {
      _hoverTimer?.cancel();
      _hoveredId = null;
    }
    if (widget.scope == null || widget.scope != oldWidget.scope) {
      _clear();
      if (widget.scope != oldWidget.scope) _refreshOpenPreview();
      return;
    }
    final previous = oldWidget.windowFor(oldWidget.selectedId);
    final current = widget.windowFor(widget.selectedId);
    if (_lastBuiltPreview == null &&
        previous != current &&
        widget.tabIds.contains(oldWidget.selectedId) &&
        widget.windowFor(oldWidget.selectedId) == previous) {
      _remember(previous);
    }
    final cachedCount = _images.length;
    _images.removeWhere((window, image) {
      final id = window.split('\u0000').first;
      if (widget.tabIds.contains(id) && widget.windowFor(id) == window) {
        return false;
      }
      _states.remove(window);
      _retire(image);
      return true;
    });
    if (cachedCount != _images.length ||
        !setEquals(widget.tabIds, oldWidget.tabIds)) {
      _refreshOpenPreview();
    }
  }

  Widget? preview(String id, Widget? Function() fallback) {
    if (widget.scope == null || !widget.tabIds.contains(id)) return null;
    final window = widget.windowFor(id);
    if (_lastBuiltPreview == null &&
        window == widget.windowFor(widget.selectedId)) {
      _remember(window);
    }
    final scope = widget.scope;
    final picture = _images[window];
    // A background tab that changed since its picture was taken (a command
    // finished, the connection came up) shows what it has now.
    final fresh =
        picture != null && listEquals(_states[window], _stateOf(window));
    final live = fresh ? null : fallback();
    final image = live == null ? picture : null;
    final content =
        live ??
        (image == null ? null : RawImage(image: image, fit: BoxFit.contain));
    if (content == null) return null;
    return ValueListenableBuilder<int>(
      valueListenable: _revision,
      child: content,
      builder: (_, _, child) =>
          mounted &&
              scope == widget.scope &&
              widget.tabIds.contains(id) &&
              window == widget.windowFor(id) &&
              (image == null || identical(image, _images[window]))
          ? child!
          : const SizedBox.shrink(),
    );
  }

  void _clear() {
    _images.values.forEach(_retire);
    _images.clear();
    _states.clear();
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    final images = [..._images.values, ..._retired];
    _images.clear();
    _retired.clear();
    final revision = _revision;
    scheduleMicrotask(() {
      revision.value++;
      revision.dispose();
      _disposeAfterNextFrame(images);
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_hoveredId != null || _lastBuiltPreview != null) {
      _motionTarget = widget.windowFor(_hoveredId ?? widget.selectedId);
    }
    _lastBuiltPreview = _hoveredId;
    final builder = widget.pageBuilder;
    if (builder == null) return _PreviewBoundaryWidget(child: widget.child!);
    return _PreviewBoundaryWidget(
      child: MotionEntrance(
        trigger: _motionTarget,
        child: IgnorePointer(
          ignoring: _hoveredId != null,
          child: builder(_hoveredId),
        ),
      ),
    );
  }
}

class _PreviewBoundaryWidget extends SingleChildRenderObjectWidget {
  const _PreviewBoundaryWidget({required super.child});
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _WindowPreviewBoundary();
}

class _WindowPreviewBoundary extends RenderRepaintBoundary {
  ui.Image? thumbnail() {
    final retained = layer;
    if (!hasSize || size.isEmpty || retained is! OffsetLayer) return null;
    // The outgoing page can already be dirty. Its retained layer still
    // contains the last completed paint until the next frame is painted.
    return retained.toImageSync(
      Offset.zero & size,
      pixelRatio: math.min(1.0, 480 / size.longestSide),
    );
  }
}

/// What [unpaintedTabPreview] shows of a terminal, as a value that compares
/// equal while it stays the same: the screen's text and cursor. A remote
/// desktop never compares equal, its live picture is always the newer one.
/// Pass it as [WorkspacePreviewViewport.contentState].
Object? workspaceTabPreviewState({
  Terminal? terminal,
  DesktopDisplay? desktop,
}) {
  if (desktop != null && !desktop.closed) return Object();
  if (terminal == null) return null;
  final buffer = terminal.buffer;
  return (
    buffer,
    buffer.height,
    buffer.cursorX,
    buffer.cursorY,
    Object.hashAll([
      for (var i = buffer.scrollBack; i < buffer.height; i++)
        buffer.lines[i].getText(),
    ]),
  );
}

/// Background duplicates can receive output before they have ever been painted.
Widget? unpaintedTabPreview({
  Terminal? terminal,
  TerminalTheme? theme,
  DesktopDisplay? desktop,
  FileWorkspaceController? files,
}) {
  if (files != null && !files.isClosed) {
    return Padding(
      padding: const EdgeInsets.all(8),
      child: Text(
        [
          files.path,
          for (final entry in files.entries.take(7)) entry.filename,
        ].join('\n'),
        style: const TextStyle(fontSize: 12, height: 1.4),
        overflow: TextOverflow.clip,
      ),
    );
  }
  if (desktop != null && !desktop.closed && desktop.layers.containsKey(0)) {
    return FittedBox(
      child: CustomPaint(
        size: desktop.size,
        painter: _DesktopPreviewPainter(desktop),
      ),
    );
  }
  if (terminal == null || theme == null) return null;
  final buffer = terminal.buffer;
  final text = [
    for (var i = buffer.scrollBack; i < buffer.height; i++)
      buffer.lines[i].getText().trimRight(),
  ].join('\n').trimRight();
  if (text.isEmpty) return null;
  return ColoredBox(
    color: theme.background,
    child: Padding(
      padding: const EdgeInsets.all(6),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.topLeft,
        child: Text(
          text,
          softWrap: false,
          style: TextStyle(
            color: theme.foreground,
            fontFamily: 'monospace',
            fontSize: 11,
            height: 1.2,
          ),
        ),
      ),
    ),
  );
}

class _DesktopPreviewPainter extends CustomPainter {
  _DesktopPreviewPainter(this.display);
  final DesktopDisplay display;
  @override
  void paint(Canvas canvas, Size size) => display.paint(canvas);
  @override
  bool shouldRepaint(_DesktopPreviewPainter old) => old.display != display;
}

/// A transient, input-transparent preview anchored to a switcher row.
class WorkspaceTabPreviewTarget extends StatefulWidget {
  const WorkspaceTabPreviewTarget({
    super.key,
    required this.title,
    required this.preview,
    this.onHover,
    required this.child,
  });
  final String title;
  final WidgetBuilder preview;
  final ValueChanged<bool>? onHover;
  final Widget child;

  @override
  State<WorkspaceTabPreviewTarget> createState() =>
      _WorkspaceTabPreviewTargetState();
}

class _WorkspaceTabPreviewTargetState extends State<WorkspaceTabPreviewTarget> {
  final _portal = OverlayPortalController();
  Timer? _dwell;
  Widget? _content;
  bool _hoveringPage = false;

  void _show() {
    if (_portal.isShowing || ModalRoute.isCurrentOf(context) == false) return;
    _content = widget.preview(context);
    _portal.show();
  }

  void _hide() {
    _dwell?.cancel();
    if (_portal.isShowing) _portal.hide();
    _content = null;
  }

  @override
  void dispose() {
    _dwell?.cancel();
    if (_hoveringPage) widget.onHover?.call(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => OverlayPortal.overlayChildLayoutBuilder(
    controller: _portal,
    overlayChildBuilder: (context, info) {
      final row = MatrixUtils.transformRect(
        info.childPaintTransform,
        Offset.zero & info.childSize,
      );
      final safe = MediaQuery.paddingOf(context);
      final area = EdgeInsets.fromLTRB(
        safe.left + 6,
        safe.top + 6,
        safe.right + 6,
        safe.bottom + 6,
      ).deflateRect(Offset.zero & info.overlaySize);
      if (area.isEmpty) return const SizedBox.shrink();
      final width = math.min(300.0, area.width);
      final height = math.min(192.0, area.height);
      const gap = 6.0;
      final fitsLeft = row.left - gap - width >= area.left;
      final fitsRight = row.right + gap + width <= area.right;
      final x = fitsLeft
          ? row.left - gap - width
          : fitsRight
          ? row.right + gap
          : row.center.dx - width / 2;
      final y = fitsLeft || fitsRight
          ? row.top
          : area.bottom - row.bottom >= height + gap ||
                row.top - area.top < height + gap
          ? row.bottom + gap
          : row.top - gap - height;
      return Positioned(
        left: x.clamp(area.left, area.right - width),
        top: y.clamp(area.top, area.bottom - height),
        width: width,
        height: height,
        child: IgnorePointer(
          child: ExcludeSemantics(
            child: Material(
              key: const ValueKey('workspace-tab-window-preview'),
              elevation: 8,
              borderRadius: BorderRadius.circular(10),
              clipBehavior: Clip.antiAlias,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: _content ?? const SizedBox.shrink()),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    child: Text(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
    child: MouseRegion(
      onEnter: (event) {
        if (widget.onHover case final hover?) {
          if (event.kind == PointerDeviceKind.mouse &&
              ModalRoute.isCurrentOf(context) != false) {
            _hoveringPage = true;
            hover(true);
          }
          return;
        }
        _dwell?.cancel();
        _dwell = Timer(const Duration(milliseconds: 250), _show);
      },
      onExit: (event) {
        if (_hoveringPage && event.kind == PointerDeviceKind.mouse) {
          _hoveringPage = false;
          widget.onHover?.call(false);
        }
        _hide();
      },
      child: GestureDetector(
        supportedDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.stylus,
        },
        onLongPressStart: (_) => _show(),
        onLongPressEnd: (_) => _hide(),
        onLongPressCancel: _hide,
        child: widget.child,
      ),
    ),
  );
}
