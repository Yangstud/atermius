import 'dart:ui' as ui show SemanticsHitTestBehavior;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../mcp/mcp_ui.dart';

/// Marks everything inside [child] as belonging to a pane, a saved host or
/// a protected area, for the MCP `ui_*` tools: what an AI client may see and
/// operate in the interface follows the access the user gave it to that
/// machine (see `McpToolRunner`).
///
/// The marks reach menus and dialogs opened from inside as well: routes
/// carry them along like themes ([InheritedTheme]), and overlay children
/// (menu anchors, tooltips) are linked to their anchor in the accessibility
/// tree. The widget draws nothing and changes no layout; it adds one
/// container to the accessibility tree.
class McpUiScope extends StatelessWidget {
  const McpUiScope({
    required this.tags,
    required this.child,
    this.annotate = true,
    super.key,
  });

  /// A pane, its tab or the dialogs of [id]: a session ID or another frame
  /// the workspace knows.
  McpUiScope.frame(
    String id, {
    required this.child,
    this.annotate = true,
    super.key,
  }) : tags = [McpUiTag.frame(id)];

  /// Something that stands for the saved host [id] (its card, a list row).
  McpUiScope.host(String id, {required this.child, super.key})
    : tags = [McpUiTag.host(id)],
      annotate = true;

  /// A secret field with its controls: the text stays masked for AI and
  /// only the field itself can be used.
  const McpUiScope.secret({required this.child, super.key})
    : tags = const [McpUiTag.secret()],
      annotate = true;

  final List<McpUiTag> tags;
  final Widget child;

  /// False leaves the accessibility tree alone for now (an empty dialog
  /// host) while the marks still reach what is opened from inside.
  final bool annotate;

  /// All marks around [context], outermost first.
  static List<McpUiTag> of(BuildContext? context) =>
      context == null || !context.mounted
      ? const []
      : context.getInheritedWidgetOfExactType<_McpUiScopeMarks>()?.chain ??
            const [];

  @override
  Widget build(BuildContext context) {
    final outer =
        context.dependOnInheritedWidgetOfExactType<_McpUiScopeMarks>()?.chain ??
        const <McpUiTag>[];
    final chain = [
      ...outer,
      for (final tag in tags)
        if (!outer.contains(tag)) tag,
    ];
    return _McpUiScopeMarks(
      chain: chain,
      child: _McpUiMarker(
        tags: annotate ? chain : const [],
        child: child,
      ),
    );
  }
}

/// Carries the marks into routes pushed from inside (menus, dialogs, bottom
/// sheets capture [InheritedTheme]s and wrap their content in them).
class _McpUiScopeMarks extends InheritedTheme {
  const _McpUiScopeMarks({required this.chain, required super.child});

  final List<McpUiTag> chain;

  @override
  Widget wrap(BuildContext context, Widget child) {
    // Flutter's selection magnifiers position themselves directly in the
    // overlay. A captured scope inserts a RenderProxyBox between Positioned
    // and the overlay, which otherwise gives the lens screen-sized bounds.
    // Keep the access marker around the contents and restore the positioning
    // parent when this captured theme is at the root of an overlay entry.
    final overlay = Overlay.maybeOf(context);
    final atOverlayRoot = overlay != null &&
        identical(
          context.findAncestorRenderObjectOfType<RenderObject>(),
          overlay.context.findRenderObject(),
        );
    return McpUiScope(
      tags: chain,
      child: atOverlayRoot
          ? Stack(fit: StackFit.passthrough, children: [child])
          : child,
    );
  }

  @override
  bool updateShouldNotify(_McpUiScopeMarks oldWidget) =>
      !listEquals(chain, oldWidget.chain);
}

class _McpUiMarker extends SingleChildRenderObjectWidget {
  const _McpUiMarker({required this.tags, super.child});

  final List<McpUiTag> tags;

  @override
  RenderMcpUiMarker createRenderObject(BuildContext context) =>
      RenderMcpUiMarker(tags);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderMcpUiMarker renderObject,
  ) => renderObject.tags = tags;
}

/// The marks in the render tree (a pointer's hit test path passes through
/// it) and in the accessibility tree (a container whose identifier encodes
/// them).
class RenderMcpUiMarker extends RenderProxyBox {
  RenderMcpUiMarker(this._tags);

  List<McpUiTag> get tags => _tags;
  List<McpUiTag> _tags;
  set tags(List<McpUiTag> value) {
    if (listEquals(value, _tags)) return;
    _tags = value;
    markNeedsSemanticsUpdate();
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    if (_tags.isEmpty) return;
    // A container of its own: nothing inside may merge into a node outside
    // the marks, and the marks never spread to what is outside. What is
    // inside keeps nodes of its own (a text and a field next to it must not
    // become one element named after both).
    //
    // The container itself never takes the pointer. In a browser with
    // accessibility on, every node is an element over the page, and one
    // without children in the tree (the dialog host of a pane, which covers
    // it) would otherwise swallow the click meant for a text field under it:
    // the field then cannot be focused with the mouse.
    config
      ..isSemanticBoundary = true
      ..explicitChildNodes = true
      ..hitTestBehavior = ui.SemanticsHitTestBehavior.transparent
      ..identifier = McpUiTag.encode(_tags);
  }
}
