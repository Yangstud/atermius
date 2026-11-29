import 'dart:async';

import 'package:clock/clock.dart';

import 'mcp_workspace.dart';

/// What part of the application an element of the interface belongs to.
/// The widgets that draw a pane, a tab, a host card or a protected area put
/// these marks on everything inside them (`McpUiScope` in the UI layer); the
/// tool runner turns the marks of an element into the access it needs.
enum McpUiTagKind {
  /// Never shown to, or operated by, an AI client (the AI / MCP settings).
  protected,

  /// Holds a secret (a password field with its show button): the text is
  /// always masked and only the field itself can be used.
  secret,

  /// A pane, its tab or its dialogs: [McpUiTag.id] is a session ID, or
  /// another frame the workspace resolves ([McpWorkspace.uiFrame]).
  frame,

  /// Something that stands for one saved host: [McpUiTag.id] is its ID.
  host,
}

class McpUiTag {
  const McpUiTag(this.kind, [this.id = '']);
  const McpUiTag.protected() : this(McpUiTagKind.protected);
  const McpUiTag.secret() : this(McpUiTagKind.secret);
  const McpUiTag.frame(String id) : this(McpUiTagKind.frame, id);
  const McpUiTag.host(String id) : this(McpUiTagKind.host, id);

  final McpUiTagKind kind;
  final String id;

  /// Start of the semantics identifier that carries a list of tags.
  static const prefix = 'atermius-mcp-ui:';

  /// [tags] as one semantics identifier.
  static String encode(Iterable<McpUiTag> tags) =>
      '$prefix${tags.map((t) => '${t.kind.name}=${Uri.encodeComponent(t.id)}').join(';')}';

  /// The tags [identifier] carries; null when it is not one of ours. An
  /// identifier of ours that cannot be read counts as protected.
  static List<McpUiTag>? decode(String identifier) {
    if (!identifier.startsWith(prefix)) return null;
    final tags = <McpUiTag>[];
    for (final part in identifier.substring(prefix.length).split(';')) {
      if (part.isEmpty) continue;
      final at = part.indexOf('=');
      final kind = McpUiTagKind.values
          .where((k) => k.name == (at < 0 ? part : part.substring(0, at)))
          .firstOrNull;
      if (kind == null) return const [McpUiTag.protected()];
      try {
        tags.add(
          McpUiTag(kind, at < 0 ? '' : Uri.decodeComponent(part.substring(at + 1))),
        );
      } on ArgumentError {
        return const [McpUiTag.protected()];
      }
    }
    return tags;
  }

  @override
  bool operator ==(Object other) =>
      other is McpUiTag && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => id.isEmpty ? kind.name : '${kind.name}:$id';
}

/// One element of the interface as the accessibility tree describes it.
class McpUiElement {
  const McpUiElement({
    required this.node,
    required this.role,
    required this.tags,
    required this.depth,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.fingerprint,
    this.label = '',
    this.value = '',
    this.hint = '',
    this.tooltip = '',
    this.actions = const {},
    this.textField = false,
    this.obscured = false,
    this.hidden = false,
    this.enabled,
    this.checked,
    this.selected,
    this.toggled,
    this.expanded,
    this.focused,
  });

  /// The driver's own number for the element; only meaningful together with
  /// the generation of the snapshot it came from.
  final int node;

  /// `button`, `textbox`, `checkbox`, `text`, `dialog`, …
  final String role;
  final String label, value, hint, tooltip;

  /// Outermost first. Includes the marks of the element that opened a menu
  /// or dialog this element is part of.
  final List<McpUiTag> tags;

  /// How many shown elements enclose this one.
  final int depth;

  /// Logical pixels from the top-left corner of the window.
  final double x, y, width, height;

  /// `click`, `long_press`, `set_text`, `scroll_up`, `scroll_down`,
  /// `scroll_left`, `scroll_right`, `increase`, `decrease`, `focus`,
  /// `dismiss`, `expand`, `collapse`, `show`.
  final Set<String> actions;
  final bool textField;

  /// The field hides its text (or has hidden it before): [value] is never
  /// the real text.
  final bool obscured;

  /// Scrolled out of view.
  final bool hidden;
  final bool? enabled, selected, toggled, expanded, focused;

  /// `true`, `false`, or `'mixed'`; null without a checked state.
  final Object? checked;

  /// Changes when the element stops being what it was: its role and names
  /// and those of what encloses it and stands next to it.
  final String fingerprint;

  bool get isProtected => tags.any((t) => t.kind == McpUiTagKind.protected);
  bool get isSecret => tags.any((t) => t.kind == McpUiTagKind.secret);
}

/// The elements on screen at one moment, in reading order.
class McpUiTree {
  const McpUiTree({
    required this.generation,
    required this.width,
    required this.height,
    required this.elements,
  });

  /// Refs are valid for the generation they were issued in (the driver
  /// keeps the last few).
  final int generation;
  final double width, height;
  final List<McpUiElement> elements;
}

/// How `ui_click` presses an element.
enum McpUiGesture { click, longPress, rightClick, doubleClick }

/// What `ui_scroll` does.
enum McpUiScroll { up, down, left, right, intoView }

/// Says whether an element (or what a pointer or key would reach) may be
/// operated; throws the [McpToolException] to return otherwise. The driver
/// calls it again with what the action will really reach, right before
/// acting.
typedef McpUiAuthorize = void Function(List<McpUiTag> tags);

/// Looks at and operates the interface of this process's window. The
/// implementation lives in the UI layer (Flutter semantics); the tool runner
/// decides what may be seen and done.
abstract interface class McpUiDriver {
  /// Everything on screen, including what the caller may not be shown: the
  /// tool runner filters. Throws `ui_unavailable` when the window cannot be
  /// inspected.
  Future<McpUiTree> snapshot(McpCallContext context);

  /// The element [node] of snapshot [generation] as it is now. Throws
  /// `stale_ref` when the snapshot is too old or the element is gone or no
  /// longer the same.
  Future<McpUiElement> resolve(
    McpCallContext context, {
    required int generation,
    required int node,
  });

  /// Presses [element] (from [resolve], in the same call). Returns how:
  /// `pointer` (a real press on it) or `accessibility` (its action).
  Future<String> click(
    McpCallContext context,
    McpUiElement element,
    McpUiGesture gesture, {
    required McpUiAuthorize authorize,
  });

  /// Replaces the text of a field; with [submit], also presses Enter in it.
  Future<void> setText(
    McpCallContext context,
    McpUiElement element,
    String text, {
    required bool submit,
    required McpUiAuthorize authorize,
  });

  /// Scrolls [element] or the list it is in. Returns how.
  Future<String> scroll(
    McpCallContext context,
    McpUiElement element,
    McpUiScroll direction, {
    required McpUiAuthorize authorize,
  });

  /// Presses key chords (`escape`, `ctrl+shift+t`) where the keyboard focus
  /// is, after moving it to [element] when one is given. [authorize] gets
  /// the marks of what has the focus. Returns how many chords something
  /// handled.
  Future<int> pressKeys(
    McpCallContext context,
    List<String> chords, {
    McpUiElement? element,
    required McpUiAuthorize authorize,
  });

  /// Waits until the interface stops changing (bounded).
  Future<void> settle(McpCallContext context);
}

/// True while code runs because an AI client operated the interface (a
/// `ui_*` tool), and for a moment afterwards. Code that would hand out a
/// secret on a user's click (showing a password, copying sign-in details)
/// checks it and declines.
abstract final class McpUiGuard {
  static const _zoneKey = #atermiusMcpUiAction;

  /// How long after an action its effects still count as AI-driven: a
  /// handler may continue in another zone (the item of a menu the user
  /// opened completes the user's own call).
  static const linger = Duration(milliseconds: 500);
  static DateTime? _last;

  static bool get active {
    if (Zone.current[_zoneKey] == true) return true;
    final last = _last;
    if (last == null) return false;
    final since = clock.now().difference(last);
    return !since.isNegative && since < linger;
  }

  /// Runs [body] as an AI-driven action.
  static T run<T>(T Function() body) {
    _last = clock.now();
    try {
      return runZoned(body, zoneValues: {_zoneKey: true});
    } finally {
      _last = clock.now();
    }
  }

  /// For tests: forget the last action.
  static void reset() => _last = null;
}

const mcpUiUnavailable = McpToolException(
  'ui_unavailable',
  'The interface of this Atermius window cannot be inspected right now (the window is hidden or minimized, or this platform has no interface to inspect). Ask the user to bring the Atermius window to the screen.',
);
const mcpUiStaleRef = McpToolException(
  'stale_ref',
  'No such element: the ref is unknown, from an old snapshot, or the element changed or went away. Nothing was done. Take a new ui_snapshot.',
);
const mcpUiObscured = McpToolException(
  'ui_obscured',
  'Something else is in front of this element, so a pointer would not reach it. Nothing was done. Take a new ui_snapshot.',
);

/// The names of the elements recent snapshots showed a client, so the AI
/// activity panel can say `click "Connect"` instead of a ref. Only what was
/// returned to the client is remembered; never the text of a field.
abstract final class McpUiRefs {
  static final _labels = <String, ({String role, String label, bool secret})>{};
  static final _generations = <int, List<String>>{};

  /// Snapshots whose refs are remembered.
  static const kept = 4;

  static void remember(
    int generation,
    String ref, {
    required String role,
    required String label,
    required bool secret,
  }) {
    (_generations[generation] ??= []).add(ref);
    _labels[ref] = (role: role, label: label, secret: secret);
    while (_generations.length > kept) {
      final oldest = _generations.keys.reduce((a, b) => a < b ? a : b);
      for (final old in _generations.remove(oldest)!) {
        _labels.remove(old);
      }
    }
  }

  static ({String role, String label, bool secret})? of(Object? ref) =>
      ref is String ? _labels[ref] : null;

  static void clear() {
    _labels.clear();
    _generations.clear();
  }
}
