import 'dart:async';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../mcp/mcp_ui.dart';
import '../mcp/mcp_workspace.dart';
import 'mcp_ui_scope.dart';

/// The MCP `ui_*` tools' view of this process's window: the Flutter
/// accessibility (semantics) tree, read and operated in-process.
///
/// Semantics are switched on only while the tools are in use: the first call
/// takes a [SemanticsHandle] and it is given back after [idleRelease]
/// without calls. Only this window is reachable; a tab moved to its own
/// window is another process.
///
/// This class is mechanism only. What may be seen and done is decided by the
/// tool runner from the marks ([McpUiTag]) each element carries.
class McpSemanticsUi implements McpUiDriver {
  McpSemanticsUi._();

  static final instance = McpSemanticsUi._();

  /// Semantics are released this long after the last UI call.
  static const idleRelease = Duration(seconds: 90);

  /// Snapshots whose refs are still accepted.
  static const keptGenerations = 4;

  SemanticsHandle? _handle;
  Timer? _release;
  int _generation = 0;
  final _tables = <int, Map<int, String>>{};

  /// Fields seen hiding their text: they stay masked when a "show" button
  /// later reveals it (same element, or the same place and name).
  final _secretNodes = <int, String>{};
  final _secretPlaces = <(Rect, String)>[];

  /// What [resolve] found, for the action that follows in the same call.
  final _resolved = <int, SemanticsNode>{};
  List<_Region> _regions = const [];
  List<McpUiElement> _elements = const [];
  int _pointers = 0x4d430000;

  /// Whether semantics are currently held on by the UI tools.
  @visibleForTesting
  bool get holdsSemantics => _handle != null;

  /// Gives semantics back now (tests; the timer does it otherwise).
  @visibleForTesting
  void release() {
    _release?.cancel();
    _release = null;
    _handle?.dispose();
    _handle = null;
    _tables.clear();
    _secretNodes.clear();
    _secretPlaces.clear();
    _resolved.clear();
    _regions = const [];
    _elements = const [];
  }

  void _hold() {
    _handle ??= SemanticsBinding.instance.ensureSemantics();
    _release?.cancel();
    _release = Timer(idleRelease, () {
      _handle?.dispose();
      _handle = null;
      _release = null;
    });
  }

  RenderView? get _view {
    final views = RendererBinding.instance.renderViews;
    return views.isEmpty ? null : views.first;
  }

  SemanticsOwner? get _owner => _view?.owner?.semanticsOwner;

  /// One frame, also while the window is hidden. False when none came.
  Future<bool> _frame() async {
    final binding = SchedulerBinding.instance;
    final done = binding.endOfFrame;
    if (!binding.framesEnabled) binding.scheduleForcedFrame();
    var arrived = true;
    await done.timeout(
      const Duration(milliseconds: 800),
      onTimeout: () => arrived = false,
    );
    if (arrived) return true;
    // No vsync (a minimized window): build one frame without it.
    binding.scheduleWarmUpFrame();
    arrived = true;
    await done.timeout(
      const Duration(milliseconds: 1500),
      onTimeout: () => arrived = false,
    );
    return arrived;
  }

  /// The root of an up-to-date semantics tree.
  Future<SemanticsNode> _root(McpCallContext context) async {
    _hold();
    if (_owner?.rootSemanticsNode == null ||
        SchedulerBinding.instance.hasScheduledFrame) {
      await _frame();
      context.check();
    }
    final root = _owner?.rootSemanticsNode;
    if (root == null) throw mcpUiUnavailable;
    return root;
  }

  @override
  Future<void> settle(McpCallContext context) async {
    final binding = SchedulerBinding.instance;
    final deadline = clock.now().add(const Duration(milliseconds: 1500));
    // At least one frame, so the effect of an action is laid out.
    await _frame();
    while ((binding.hasScheduledFrame || binding.transientCallbackCount > 0) &&
        clock.now().isBefore(deadline)) {
      context.check();
      if (!await _frame()) break;
    }
  }

  // -------------------------------------------------------------------
  // Reading.

  @override
  Future<McpUiTree> snapshot(McpCallContext context) async {
    final root = await _root(context);
    final read = _read(root);
    final generation = ++_generation;
    _tables[generation] = {
      for (final element in read.elements) element.node: element.fingerprint,
    };
    while (_tables.length > keptGenerations) {
      _tables.remove(_tables.keys.reduce((a, b) => a < b ? a : b));
    }
    final size = _view!.size;
    return McpUiTree(
      generation: generation,
      width: size.width,
      height: size.height,
      elements: read.elements,
    );
  }

  @override
  Future<McpUiElement> resolve(
    McpCallContext context, {
    required int generation,
    required int node,
  }) async {
    final expected = _tables[generation]?[node];
    if (expected == null) throw mcpUiStaleRef;
    final root = await _root(context);
    final read = _read(root);
    final element = read.elements.where((e) => e.node == node).firstOrNull;
    final live = read.nodes[node];
    if (element == null || live == null || element.fingerprint != expected) {
      throw mcpUiStaleRef;
    }
    _resolved
      ..clear()
      ..[node] = live;
    _regions = read.regions;
    _elements = read.elements;
    return element;
  }

  SemanticsNode _live(McpUiElement element) {
    final node = _resolved[element.node];
    if (node == null || !node.attached) throw mcpUiStaleRef;
    return node;
  }

  ({
    List<McpUiElement> elements,
    Map<int, SemanticsNode> nodes,
    List<_Region> regions,
  })
  _read(SemanticsNode root) {
    final scale = _view?.flutterView.devicePixelRatio ?? 1.0;
    // An overlay child (a menu, a tooltip) hangs under the Overlay in the
    // tree; its anchor names it.
    final anchors = <Object, SemanticsNode>{};
    void findAnchors(SemanticsNode node) {
      final anchor = node.traversalParentIdentifier;
      if (anchor != null) anchors[anchor] = node;
      node.visitChildren((child) {
        findAnchors(child);
        return true;
      });
    }

    findAnchors(root);

    final elements = <McpUiElement>[];
    final nodes = <int, SemanticsNode>{};
    final regions = <_Region>[];
    final secretNow = <int, String>{};

    List<McpUiTag> merge(List<McpUiTag> outer, Iterable<McpUiTag> inner) => [
      ...outer,
      for (final tag in inner)
        if (!outer.contains(tag)) tag,
    ];

    /// The marks an overlay child inherits from its anchor.
    List<McpUiTag> anchorMarks(SemanticsNode node, int hops) {
      final tags = <McpUiTag>[];
      for (SemanticsNode? at = node; at != null; at = at.parent) {
        final own = McpUiTag.decode(at.identifier);
        if (own != null) tags.insertAll(0, own);
        final portal = at.traversalChildIdentifier;
        if (portal != null) {
          final anchor = anchors[portal];
          // An anchor that is not in the tree cannot vouch for its menu.
          tags.insertAll(
            0,
            anchor == null || hops > 8
                ? const [McpUiTag.protected()]
                : anchorMarks(anchor, hops + 1),
          );
        }
      }
      return merge(const [], tags);
    }

    void visit(
      SemanticsNode node,
      Matrix4 transform,
      List<McpUiTag> marks,
      int depth,
      List<String> path,
      List<String> siblings,
      int index,
    ) {
      if (node.isMergedIntoParent) return;
      final data = node.getSemanticsData();
      final matrix = node.transform == null
          ? transform
          : transform.multiplied(node.transform!);
      final physical = MatrixUtils.transformRect(matrix, node.rect);
      final rect = Rect.fromLTRB(
        physical.left / scale,
        physical.top / scale,
        physical.right / scale,
        physical.bottom / scale,
      );
      var tags = marks;
      final portal = node.traversalChildIdentifier;
      if (portal != null) {
        final anchor = anchors[portal];
        tags = merge(
          tags,
          anchor == null
              ? const [McpUiTag.protected()]
              : anchorMarks(anchor, 0),
        );
      }
      var own = McpUiTag.decode(data.identifier);
      if (node.mergeAllDescendantsIntoThisNode) {
        // One element stands for everything inside: it carries every mark
        // found there (the merged data keeps only the first identifier).
        void inside(SemanticsNode at) => at.visitChildren((child) {
          final marks = McpUiTag.decode(child.identifier);
          if (marks != null) own = merge(own ?? const [], marks);
          inside(child);
          return true;
        });
        inside(node);
      }
      if (own != null) tags = merge(tags, own!);
      if (tags.isNotEmpty && (own != null || portal != null)) {
        regions.add(_Region(rect, tags));
      }

      final flags = data.flagsCollection;
      final role = _role(data);
      final actions = _actions(data);
      // A field takes text once it has the focus; ui_set_text gives it.
      if (flags.isTextField &&
          !flags.isReadOnly &&
          flags.isEnabled != ui.Tristate.isFalse) {
        actions.add('set_text');
      }
      final named =
          data.label.isNotEmpty ||
          data.value.isNotEmpty ||
          data.hint.isNotEmpty ||
          data.tooltip.isNotEmpty;
      final shown =
          !node.isInvisible && (named || actions.isNotEmpty || role != 'group');
      var nextDepth = depth;
      var nextPath = path;
      if (shown) {
        var obscured = flags.isObscured;
        if (flags.isTextField) {
          if (obscured) {
            secretNow[node.id] = data.label;
          } else if (_secretNodes[node.id] == data.label ||
              _secretPlaces.any(
                (place) =>
                    place.$2 == data.label &&
                    place.$1.overlaps(rect) &&
                    (place.$1.center - rect.center).distance < 4,
              )) {
            obscured = true;
          }
        }
        final name = '$role:${_clip(data.label)}';
        final around = [
          for (var i = index - 2; i <= index + 2; i++)
            if (i != index && i >= 0 && i < siblings.length) siblings[i],
        ];
        elements.add(
          McpUiElement(
            node: node.id,
            role: role,
            label: data.label,
            // The framework already draws bullets; the real text is never
            // taken for a field that hides it.
            value: obscured ? '' : data.value,
            hint: data.hint,
            tooltip: data.tooltip,
            tags: tags,
            depth: depth,
            x: rect.left,
            y: rect.top,
            width: rect.width,
            height: rect.height,
            actions: actions,
            textField: flags.isTextField,
            obscured: obscured,
            hidden: flags.isHidden,
            enabled: _tristate(flags.isEnabled),
            checked: switch (flags.isChecked) {
              ui.CheckedState.isTrue => true,
              ui.CheckedState.isFalse => false,
              ui.CheckedState.mixed => 'mixed',
              ui.CheckedState.none => null,
            },
            selected: _tristate(flags.isSelected),
            toggled: _tristate(flags.isToggled),
            expanded: _tristate(flags.isExpanded),
            focused: _tristate(flags.isFocused),
            fingerprint: [
              name,
              _clip(data.hint),
              _clip(data.tooltip),
              tags.join(','),
              path.join('>'),
              around.join('~'),
            ].join('|'),
          ),
        );
        nodes[node.id] = node;
        nextDepth = depth + 1;
        nextPath = [...path, name];
      }
      if (node.mergeAllDescendantsIntoThisNode) return;
      final children = <SemanticsNode>[];
      node.visitChildren((child) {
        children.add(child);
        return true;
      });
      final names = [
        for (final child in children)
          child.isMergedIntoParent ? '' : _clip(child.label),
      ];
      for (final (at, child) in children.indexed) {
        visit(child, matrix, tags, nextDepth, nextPath, names, at);
      }
    }

    visit(root, Matrix4.identity(), const [], 0, const [], const [], 0);

    // Remember what hides its text now, bounded.
    for (final entry in secretNow.entries) {
      _secretNodes[entry.key] = entry.value;
    }
    for (final element in elements) {
      if (!secretNow.containsKey(element.node)) continue;
      final place = (
        Rect.fromLTWH(element.x, element.y, element.width, element.height),
        element.label,
      );
      if (!_secretPlaces.contains(place)) _secretPlaces.add(place);
    }
    if (_secretPlaces.length > 200) {
      _secretPlaces.removeRange(0, _secretPlaces.length - 200);
    }
    if (_secretNodes.length > 400) {
      for (final id in _secretNodes.keys.take(_secretNodes.length - 400).toList()) {
        _secretNodes.remove(id);
      }
    }
    return (elements: elements, nodes: nodes, regions: regions);
  }

  static String _clip(String text) =>
      text.length <= 80 ? text : text.substring(0, 80);

  static bool? _tristate(ui.Tristate value) => switch (value) {
    ui.Tristate.isTrue => true,
    ui.Tristate.isFalse => false,
    ui.Tristate.none => null,
  };

  static String _role(SemanticsData data) {
    final flags = data.flagsCollection;
    switch (data.role) {
      case ui.SemanticsRole.none:
        break;
      case ui.SemanticsRole.dialog || ui.SemanticsRole.alertDialog:
        return 'dialog';
      case ui.SemanticsRole.menuItem ||
          ui.SemanticsRole.menuItemCheckbox ||
          ui.SemanticsRole.menuItemRadio:
        return 'menu_item';
      case ui.SemanticsRole.loadingSpinner || ui.SemanticsRole.progressBar:
        return 'progress';
      case ui.SemanticsRole.alert || ui.SemanticsRole.status:
        return 'status';
      case final other:
        // tabBar → tab_bar, listItem → list_item, …
        return other.name.replaceAllMapped(
          RegExp('[A-Z]'),
          (m) => '_${m[0]!.toLowerCase()}',
        );
    }
    if (flags.isTextField) return 'textbox';
    if (flags.isSlider) return 'slider';
    if (flags.isChecked != ui.CheckedState.none) {
      return flags.isInMutuallyExclusiveGroup ? 'radio' : 'checkbox';
    }
    if (flags.isToggled != ui.Tristate.none) return 'switch';
    if (flags.isLink) return 'link';
    if (flags.isButton) return 'button';
    if (flags.isHeader) return 'heading';
    if (flags.isImage) return 'image';
    if (flags.scopesRoute && flags.namesRoute) return 'dialog';
    if (data.hasAction(SemanticsAction.tap)) return 'button';
    if (data.hasAction(SemanticsAction.scrollUp) ||
        data.hasAction(SemanticsAction.scrollDown) ||
        data.hasAction(SemanticsAction.scrollLeft) ||
        data.hasAction(SemanticsAction.scrollRight)) {
      return 'scrollable';
    }
    return data.label.isNotEmpty || data.value.isNotEmpty ? 'text' : 'group';
  }

  /// Named for what the user sees happen: `scroll_down` shows later
  /// content (the accessibility action is called "scroll up").
  static const _actionNames = <SemanticsAction, String>{
    SemanticsAction.tap: 'click',
    SemanticsAction.longPress: 'long_press',
    SemanticsAction.setText: 'set_text',
    SemanticsAction.scrollUp: 'scroll_down',
    SemanticsAction.scrollDown: 'scroll_up',
    SemanticsAction.scrollLeft: 'scroll_right',
    SemanticsAction.scrollRight: 'scroll_left',
    SemanticsAction.increase: 'increase',
    SemanticsAction.decrease: 'decrease',
    SemanticsAction.focus: 'focus',
    SemanticsAction.dismiss: 'dismiss',
    SemanticsAction.expand: 'expand',
    SemanticsAction.collapse: 'collapse',
    SemanticsAction.showOnScreen: 'show',
  };

  static Set<String> _actions(SemanticsData data) => {
    for (final entry in _actionNames.entries)
      if (data.hasAction(entry.key)) entry.value,
  };

  // -------------------------------------------------------------------
  // Acting.

  void _perform(SemanticsNode node, SemanticsAction action, [Object? args]) {
    final owner = _owner;
    if (owner == null || !node.attached) throw mcpUiStaleRef;
    McpUiGuard.run(() => owner.performAction(node.id, action, args));
  }

  /// A point of [element] a pointer can press: on screen, not on a control
  /// inside it (a card's own buttons) and not under anything that comes
  /// later in the tree (a menu or sheet above it). Null when there is none.
  Offset? _clearPoint(McpUiElement element) {
    final view = _view;
    if (view == null || element.hidden) return null;
    final rect = Rect.fromLTWH(
      element.x,
      element.y,
      element.width,
      element.height,
    ).intersect(Offset.zero & view.size);
    if (rect.width < 2 || rect.height < 2) return null;
    final at = _elements.indexWhere((e) => e.node == element.node);
    if (at < 0) return null;
    final blocked = <Rect>[];
    var inside = true;
    for (final other in _elements.skip(at + 1)) {
      if (other.depth <= element.depth) inside = false;
      if (other.hidden) continue;
      // Inside the element: texts and groups let a press through to it, and
      // something as large as the element is the element itself (a card and
      // the ink surface that fills it). Only its smaller controls are not.
      if (inside &&
          (other.actions.isEmpty ||
              other.width * other.height >= .8 * rect.width * rect.height)) {
        continue;
      }
      blocked.add(Rect.fromLTWH(other.x, other.y, other.width, other.height));
    }
    for (final (dx, dy) in const [
      (.5, .5),
      (.25, .5),
      (.75, .5),
      (.5, .25),
      (.5, .75),
      (.1, .5),
      (.9, .5),
      (.1, .15),
      (.9, .85),
    ]) {
      final point = Offset(
        rect.left + rect.width * dx,
        rect.top + rect.height * dy,
      );
      if (!blocked.any((other) => other.contains(point))) return point;
    }
    return null;
  }

  /// Checks what a pointer at [position] would reach: every mark on the hit
  /// test path, and every marked region drawn there.
  void _authorizePoint(Offset position, McpUiAuthorize authorize) {
    final view = _view;
    if (view == null) throw mcpUiUnavailable;
    if (!(Offset.zero & view.size).contains(position)) throw mcpUiObscured;
    final result = HitTestResult();
    RendererBinding.instance.hitTestInView(
      result,
      position,
      view.flutterView.viewId,
    );
    final tags = <McpUiTag>[];
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderMcpUiMarker) {
        for (final tag in target.tags.reversed) {
          if (!tags.contains(tag)) tags.insert(0, tag);
        }
      }
    }
    authorize(tags);
    for (final region in _regions) {
      if (region.rect.contains(position)) authorize(region.tags);
    }
  }

  Duration get _now => SchedulerBinding.instance.currentSystemFrameTimeStamp;

  Future<void> _pointer(
    Offset position, {
    required int buttons,
    required PointerDeviceKind kind,
    int presses = 1,
    Duration hold = const Duration(milliseconds: 60),
  }) async {
    final binding = GestureBinding.instance;
    final view = _view!.flutterView.viewId;
    const device = 0x4d4350;
    final mouse = kind == PointerDeviceKind.mouse;
    void send(PointerEvent event) => McpUiGuard.run(
      () => binding.handlePointerEvent(event),
    );
    if (mouse) {
      send(
        PointerAddedEvent(
          viewId: view,
          timeStamp: _now,
          kind: kind,
          device: device,
          position: position,
        ),
      );
      send(
        PointerHoverEvent(
          viewId: view,
          timeStamp: _now,
          kind: kind,
          device: device,
          position: position,
        ),
      );
    }
    for (var press = 0; press < presses; press++) {
      final pointer = ++_pointers;
      send(
        PointerDownEvent(
          viewId: view,
          timeStamp: _now,
          pointer: pointer,
          kind: kind,
          device: device,
          position: position,
          buttons: buttons,
        ),
      );
      await Future<void>.delayed(hold);
      send(
        PointerUpEvent(
          viewId: view,
          timeStamp: _now,
          pointer: pointer,
          kind: kind,
          device: device,
          position: position,
        ),
      );
      if (press + 1 < presses) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    }
    if (mouse) {
      send(
        PointerRemovedEvent(
          viewId: view,
          timeStamp: _now,
          kind: kind,
          device: device,
          position: position,
        ),
      );
    }
  }

  static bool get _touchPlatform => switch (defaultTargetPlatform) {
    TargetPlatform.android || TargetPlatform.iOS => true,
    _ => false,
  };

  @override
  Future<String> click(
    McpCallContext context,
    McpUiElement element,
    McpUiGesture gesture, {
    required McpUiAuthorize authorize,
  }) async {
    final node = _live(element);
    // A real press where the element can be pressed: it does exactly what
    // the user's click does. Otherwise its accessibility action.
    final position = _clearPoint(element);
    McpToolException? refused;
    if (position != null) {
      try {
        _authorizePoint(position, authorize);
      } on McpToolException catch (error) {
        refused = error;
      }
      if (refused == null) {
        final touch = _touchPlatform && gesture != McpUiGesture.rightClick;
        await _pointer(
          position,
          kind: touch ? PointerDeviceKind.touch : PointerDeviceKind.mouse,
          buttons: gesture == McpUiGesture.rightClick
              ? kSecondaryMouseButton
              : kPrimaryButton,
          presses: gesture == McpUiGesture.doubleClick ? 2 : 1,
          hold: gesture == McpUiGesture.longPress
              ? const Duration(milliseconds: 700)
              : const Duration(milliseconds: 60),
        );
        return 'pointer';
      }
    }
    final action = switch (gesture) {
      McpUiGesture.click => SemanticsAction.tap,
      McpUiGesture.longPress => SemanticsAction.longPress,
      _ => null,
    };
    if (action != null && node.getSemanticsData().hasAction(action)) {
      _perform(node, action);
      return 'accessibility';
    }
    if (refused != null) throw refused;
    throw const McpToolException(
      'ui_action_unavailable',
      'The element is not on screen (or is covered) and has no accessibility action for this gesture. Scroll it into view first (ui_scroll with direction into_view).',
    );
  }

  @override
  Future<void> setText(
    McpCallContext context,
    McpUiElement element,
    String text, {
    required bool submit,
    required McpUiAuthorize authorize,
  }) async {
    final node = _live(element);
    if (!node.getSemanticsData().hasAction(SemanticsAction.setText)) {
      // Like a person: the field is entered first.
      await _focus(context, element, node);
      if (!node.attached ||
          !node.getSemanticsData().hasAction(SemanticsAction.setText)) {
        throw const McpToolException(
          'ui_action_unavailable',
          'The field does not take text right now. Nothing was typed.',
        );
      }
    }
    _perform(node, SemanticsAction.setText, text);
    if (!submit) return;
    await _focus(context, element, node);
    final field = _focusedField();
    if (field == null || !_sameField(field, element)) {
      throw const McpToolException(
        'ui_action_unavailable',
        'The text was set, but the field could not be submitted with Enter. Use the button of its form instead.',
      );
    }
    authorize(McpUiScope.of(FocusManager.instance.primaryFocus?.context));
    McpUiGuard.run(() => field.performAction(_submitAction(field)));
  }

  static TextInputAction _submitAction(EditableTextState field) =>
      field.widget.textInputAction ??
      (field.widget.maxLines == 1
          ? TextInputAction.done
          : TextInputAction.newline);

  EditableTextState? _focusedField() => FocusManager
      .instance
      .primaryFocus
      ?.context
      ?.findAncestorStateOfType<EditableTextState>();

  bool _sameField(EditableTextState field, McpUiElement element) {
    final box = field.context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return false;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    return rect
        .inflate(8)
        .overlaps(
          Rect.fromLTWH(element.x, element.y, element.width, element.height),
        );
  }

  /// Gives [element] the keyboard focus.
  Future<void> _focus(
    McpCallContext context,
    McpUiElement element,
    SemanticsNode node,
  ) async {
    final data = node.getSemanticsData();
    if (data.flagsCollection.isFocused == ui.Tristate.isTrue) return;
    if (data.hasAction(SemanticsAction.focus)) {
      _perform(node, SemanticsAction.focus);
    } else if (element.textField && data.hasAction(SemanticsAction.tap)) {
      _perform(node, SemanticsAction.tap);
    } else {
      throw const McpToolException(
        'ui_action_unavailable',
        'The element cannot take the keyboard focus.',
      );
    }
    await _frame();
    context.check();
  }

  @override
  Future<String> scroll(
    McpCallContext context,
    McpUiElement element,
    McpUiScroll direction, {
    required McpUiAuthorize authorize,
  }) async {
    final node = _live(element);
    final action = switch (direction) {
      McpUiScroll.down => SemanticsAction.scrollUp,
      McpUiScroll.up => SemanticsAction.scrollDown,
      McpUiScroll.right => SemanticsAction.scrollLeft,
      McpUiScroll.left => SemanticsAction.scrollRight,
      McpUiScroll.intoView => SemanticsAction.showOnScreen,
    };
    // The element itself or the list it is in.
    for (SemanticsNode? at = node; at != null; at = at.parent) {
      if (at.getSemanticsData().hasAction(action)) {
        _perform(at, action);
        return 'accessibility';
      }
    }
    if (direction == McpUiScroll.intoView) {
      throw const McpToolException(
        'ui_action_unavailable',
        'Nothing can bring this element into view; it is not inside a scrolling list.',
      );
    }
    // A mouse wheel over the element: also what a terminal scrolls with.
    final position = _clearPoint(element);
    if (position == null) throw mcpUiObscured;
    _authorizePoint(position, authorize);
    final vertical =
        direction == McpUiScroll.up || direction == McpUiScroll.down;
    final distance = ((vertical ? element.height : element.width) * .8).clamp(
      120.0,
      1200.0,
    );
    final sign =
        direction == McpUiScroll.down || direction == McpUiScroll.right
        ? 1.0
        : -1.0;
    final binding = GestureBinding.instance;
    final view = _view!.flutterView.viewId;
    const device = 0x4d4350;
    void send(PointerEvent event) =>
        McpUiGuard.run(() => binding.handlePointerEvent(event));
    send(
      PointerAddedEvent(
        viewId: view,
        timeStamp: _now,
        kind: PointerDeviceKind.mouse,
        device: device,
        position: position,
      ),
    );
    send(
      PointerScrollEvent(
        viewId: view,
        timeStamp: _now,
        kind: PointerDeviceKind.mouse,
        device: device,
        position: position,
        scrollDelta: vertical
            ? Offset(0, sign * distance)
            : Offset(sign * distance, 0),
      ),
    );
    send(
      PointerRemovedEvent(
        viewId: view,
        timeStamp: _now,
        kind: PointerDeviceKind.mouse,
        device: device,
        position: position,
      ),
    );
    return 'pointer';
  }

  @override
  Future<int> pressKeys(
    McpCallContext context,
    List<String> chords, {
    McpUiElement? element,
    required McpUiAuthorize authorize,
  }) async {
    final parsed = [for (final chord in chords) _Chord.parse(chord)];
    _hold();
    if (element != null) await _focus(context, element, _live(element));
    var handled = 0;
    for (final chord in parsed) {
      context.check();
      // Where the keys go is decided by the focus at this very moment.
      final focus = FocusManager.instance.primaryFocus?.context;
      // Read just now; McpUiScope.of checks that it is still mounted.
      // ignore: use_build_context_synchronously
      authorize(McpUiScope.of(focus));
      final field = chord.isPlainEnter ? _focusedField() : null;
      if (field != null) {
        McpUiGuard.run(() => field.performAction(_submitAction(field)));
        handled++;
      } else if (McpUiGuard.run(() => _press(chord))) {
        handled++;
      }
      await _frame();
    }
    return handled;
  }

  bool _send(KeyEvent event) {
    try {
      HardwareKeyboard.instance.handleKeyEvent(event);
    } on Object {
      // The keyboard's own bookkeeping (a key the user is holding).
    }
    // The focus manager's own dispatch (focus chain, shortcuts, early and
    // late handlers): the one entry point that behaves like a real key.
    // ignore: deprecated_member_use
    final handler = ServicesBinding.instance.keyEventManager.keyMessageHandler;
    // ignore: deprecated_member_use
    return handler?.call(KeyMessage([event], null)) ?? false;
  }

  bool _press(_Chord chord) {
    final stamp = _now;
    for (final (logical, physical) in chord.modifiers) {
      _send(
        KeyDownEvent(
          logicalKey: logical,
          physicalKey: physical,
          timeStamp: stamp,
        ),
      );
    }
    final handled = _send(
      KeyDownEvent(
        logicalKey: chord.logical,
        physicalKey: chord.physical,
        character: chord.modifiers.isEmpty ? chord.character : null,
        timeStamp: stamp,
      ),
    );
    _send(
      KeyUpEvent(
        logicalKey: chord.logical,
        physicalKey: chord.physical,
        timeStamp: stamp,
      ),
    );
    for (final (logical, physical) in chord.modifiers.reversed) {
      _send(
        KeyUpEvent(logicalKey: logical, physicalKey: physical, timeStamp: stamp),
      );
    }
    return handled;
  }
}

/// A part of the window with marks of its own.
class _Region {
  const _Region(this.rect, this.tags);
  final Rect rect;
  final List<McpUiTag> tags;
}

class _Chord {
  const _Chord(this.logical, this.physical, this.modifiers, this.character);

  final LogicalKeyboardKey logical;
  final PhysicalKeyboardKey physical;
  final List<(LogicalKeyboardKey, PhysicalKeyboardKey)> modifiers;
  final String? character;

  bool get isPlainEnter =>
      modifiers.isEmpty && logical == LogicalKeyboardKey.enter;

  static const _invalid = McpToolException(
    'invalid_arguments',
    'Unknown key. Use names such as escape, enter, tab, space, backspace, delete, arrow_up, arrow_down, arrow_left, arrow_right, home, end, page_up, page_down, insert, f1…f12, a letter or digit, optionally with ctrl+, shift+, alt+ or meta+ in front (ctrl+shift+t).',
  );

  static const _modifiers = {
    'ctrl': (LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft),
    'control': (
      LogicalKeyboardKey.controlLeft,
      PhysicalKeyboardKey.controlLeft,
    ),
    'shift': (LogicalKeyboardKey.shiftLeft, PhysicalKeyboardKey.shiftLeft),
    'alt': (LogicalKeyboardKey.altLeft, PhysicalKeyboardKey.altLeft),
    'option': (LogicalKeyboardKey.altLeft, PhysicalKeyboardKey.altLeft),
    'meta': (LogicalKeyboardKey.metaLeft, PhysicalKeyboardKey.metaLeft),
    'cmd': (LogicalKeyboardKey.metaLeft, PhysicalKeyboardKey.metaLeft),
    'command': (LogicalKeyboardKey.metaLeft, PhysicalKeyboardKey.metaLeft),
    'super': (LogicalKeyboardKey.metaLeft, PhysicalKeyboardKey.metaLeft),
    'win': (LogicalKeyboardKey.metaLeft, PhysicalKeyboardKey.metaLeft),
  };

  static const _named = {
    'escape': (LogicalKeyboardKey.escape, PhysicalKeyboardKey.escape),
    'esc': (LogicalKeyboardKey.escape, PhysicalKeyboardKey.escape),
    'enter': (LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter),
    'return': (LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter),
    'tab': (LogicalKeyboardKey.tab, PhysicalKeyboardKey.tab),
    'space': (LogicalKeyboardKey.space, PhysicalKeyboardKey.space),
    'backspace': (LogicalKeyboardKey.backspace, PhysicalKeyboardKey.backspace),
    'delete': (LogicalKeyboardKey.delete, PhysicalKeyboardKey.delete),
    'insert': (LogicalKeyboardKey.insert, PhysicalKeyboardKey.insert),
    'home': (LogicalKeyboardKey.home, PhysicalKeyboardKey.home),
    'end': (LogicalKeyboardKey.end, PhysicalKeyboardKey.end),
    'page_up': (LogicalKeyboardKey.pageUp, PhysicalKeyboardKey.pageUp),
    'page_down': (LogicalKeyboardKey.pageDown, PhysicalKeyboardKey.pageDown),
    'arrow_up': (LogicalKeyboardKey.arrowUp, PhysicalKeyboardKey.arrowUp),
    'up': (LogicalKeyboardKey.arrowUp, PhysicalKeyboardKey.arrowUp),
    'arrow_down': (LogicalKeyboardKey.arrowDown, PhysicalKeyboardKey.arrowDown),
    'down': (LogicalKeyboardKey.arrowDown, PhysicalKeyboardKey.arrowDown),
    'arrow_left': (LogicalKeyboardKey.arrowLeft, PhysicalKeyboardKey.arrowLeft),
    'left': (LogicalKeyboardKey.arrowLeft, PhysicalKeyboardKey.arrowLeft),
    'arrow_right': (
      LogicalKeyboardKey.arrowRight,
      PhysicalKeyboardKey.arrowRight,
    ),
    'right': (LogicalKeyboardKey.arrowRight, PhysicalKeyboardKey.arrowRight),
  };

  static const _functionLogical = [
    LogicalKeyboardKey.f1,
    LogicalKeyboardKey.f2,
    LogicalKeyboardKey.f3,
    LogicalKeyboardKey.f4,
    LogicalKeyboardKey.f5,
    LogicalKeyboardKey.f6,
    LogicalKeyboardKey.f7,
    LogicalKeyboardKey.f8,
    LogicalKeyboardKey.f9,
    LogicalKeyboardKey.f10,
    LogicalKeyboardKey.f11,
    LogicalKeyboardKey.f12,
  ];
  static const _functionPhysical = [
    PhysicalKeyboardKey.f1,
    PhysicalKeyboardKey.f2,
    PhysicalKeyboardKey.f3,
    PhysicalKeyboardKey.f4,
    PhysicalKeyboardKey.f5,
    PhysicalKeyboardKey.f6,
    PhysicalKeyboardKey.f7,
    PhysicalKeyboardKey.f8,
    PhysicalKeyboardKey.f9,
    PhysicalKeyboardKey.f10,
    PhysicalKeyboardKey.f11,
    PhysicalKeyboardKey.f12,
  ];

  static _Chord parse(String text) {
    final parts = text.trim().toLowerCase().split('+');
    // "ctrl++" presses the plus key.
    if (parts.length >= 2 && parts.last.isEmpty) {
      parts
        ..removeLast()
        ..removeLast()
        ..add('+');
    }
    if (parts.isEmpty || parts.any((part) => part.isEmpty)) throw _invalid;
    final modifiers = <(LogicalKeyboardKey, PhysicalKeyboardKey)>[];
    for (final part in parts.take(parts.length - 1)) {
      final modifier = _modifiers[part.trim()];
      if (modifier == null) throw _invalid;
      if (!modifiers.contains(modifier)) modifiers.add(modifier);
    }
    final key = parts.last.trim();
    if (_named[key] case (final logical, final physical)) {
      return _Chord(
        logical,
        physical,
        modifiers,
        key == 'space' ? ' ' : null,
      );
    }
    final function = RegExp(r'^f([1-9]|1[0-2])$').firstMatch(key);
    if (function != null) {
      final index = int.parse(function.group(1)!) - 1;
      return _Chord(
        _functionLogical[index],
        _functionPhysical[index],
        modifiers,
        null,
      );
    }
    if (key.runes.length != 1) throw _invalid;
    final unit = key.codeUnitAt(0);
    final PhysicalKeyboardKey? physical;
    if (unit >= 0x61 && unit <= 0x7a) {
      physical = PhysicalKeyboardKey.findKeyByCode(0x00070004 + unit - 0x61);
    } else if (unit >= 0x31 && unit <= 0x39) {
      physical = PhysicalKeyboardKey.findKeyByCode(0x0007001e + unit - 0x31);
    } else if (unit == 0x30) {
      physical = PhysicalKeyboardKey.digit0;
    } else {
      physical = const {
        '-': PhysicalKeyboardKey.minus,
        '=': PhysicalKeyboardKey.equal,
        '+': PhysicalKeyboardKey.equal,
        '[': PhysicalKeyboardKey.bracketLeft,
        ']': PhysicalKeyboardKey.bracketRight,
        '\\': PhysicalKeyboardKey.backslash,
        ';': PhysicalKeyboardKey.semicolon,
        "'": PhysicalKeyboardKey.quote,
        '`': PhysicalKeyboardKey.backquote,
        ',': PhysicalKeyboardKey.comma,
        '.': PhysicalKeyboardKey.period,
        '/': PhysicalKeyboardKey.slash,
      }[key];
    }
    if (physical == null || unit > 0x7e || unit < 0x21) throw _invalid;
    final logical =
        LogicalKeyboardKey.findKeyByKeyId(unit) ?? LogicalKeyboardKey(unit);
    return _Chord(logical, physical, modifiers, key);
  }
}
