import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:xterm/xterm.dart';

import 'terminal_font_zoom.dart';
import 'paste_safety_dialog.dart';
import 'clipboard_paste.dart';
import 'touch_keybar.dart';
import 'visual_platform.dart';

export 'touch_keybar.dart' show TerminalKeybarPreferences;

/// Soft Ctrl/Alt/Shift state reported by [TerminalKeybar.onModifiersChanged].
///
/// [ctrl]/[alt] are true while the modifier applies to the next key, either
/// armed for one key or locked; [ctrlLocked]/[altLocked] distinguish a lock.
@immutable
class TerminalKeyModifiers {
  const TerminalKeyModifiers({
    this.ctrl = false,
    this.alt = false,
    this.shift = false,
    this.ctrlLocked = false,
    this.altLocked = false,
    this.shiftLocked = false,
  });

  final bool ctrl;
  final bool alt;
  final bool shift;
  final bool ctrlLocked;
  final bool altLocked;
  final bool shiftLocked;

  @override
  bool operator ==(Object other) =>
      other is TerminalKeyModifiers &&
      other.ctrl == ctrl &&
      other.alt == alt &&
      other.shift == shift &&
      other.ctrlLocked == ctrlLocked &&
      other.altLocked == altLocked &&
      other.shiftLocked == shiftLocked;

  @override
  int get hashCode =>
      Object.hash(ctrl, alt, shift, ctrlLocked, altLocked, shiftLocked);

  @override
  String toString() =>
      'TerminalKeyModifiers(ctrl: $ctrl${ctrlLocked ? ' locked' : ''}, '
      'alt: $alt${altLocked ? ' locked' : ''}, shift: $shift${shiftLocked ? ' locked' : ''})';
}

/// Whether touching a terminal only focuses it and leaves the software
/// keyboard to the keybar's keyboard button.
///
/// Native Android and iOS: once the user hides the keyboard, a tap (to scroll,
/// select or read) must not bring it back. Pass the negation to
/// [TerminalView.showKeyboardOnTap] for every terminal that has a keybar.
bool get terminalTouchKeyboardOnDemand =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// Terminal keys that keep the terminal's input connection and selection alive.
///
/// Ctrl, Alt and Shift are sticky modifiers:
/// * a single tap arms the modifier for the next key only; it is released as
///   soon as a non-modifier key reaches the terminal input handler, whether
///   that key comes from this bar, a hardware keyboard or IME-committed ASCII;
/// * a second tap within [kDoubleTapTimeout] locks it until it is tapped again
///   or Reset is tapped (the button then shows a lock icon). Assistive
///   technologies get the same lock as a custom semantics action.
///
/// Arming never waits for a possible second tap, so a single tap applies
/// immediately. Modifier-only and lock key presses, IME composition, Unicode
/// text that has no terminal key and clipboard paste neither use nor release
/// an armed modifier. The bar is hidden on every desktop (Windows, macOS and
/// Linux, native or in a browser), where physical keyboards are used directly
/// and the terminal's input handler is left untouched.
///
/// Where [terminalTouchKeyboardOnDemand] applies, a keyboard button beside
/// More shows the software keyboard (or hides it while it is shown), and the
/// bar's keys focus the terminal without opening it.
///
/// The keys, their look and layout are the shared [TouchKeybar], which remote
/// desktops use as well.
class TerminalKeybar extends StatefulWidget {
  const TerminalKeybar({
    super.key,
    required this.terminal,
    this.terminalBackground,
    this.focusNode,
    this.readOnly = false,
    this.availablePaneHeight,
    this.onModifiersChanged,
  });

  final Terminal terminal;

  /// Background of the terminal driven by this bar. A whole-window wallpaper
  /// uses the same overlay as that terminal and its workspace tab bar.
  final Color? terminalBackground;
  final FocusNode? focusNode;
  final bool readOnly;

  /// Bounded height of the containing terminal pane, including this keybar.
  /// Short panes keep fewer, horizontally scrollable key rows so the terminal
  /// retains room for input and output. Defaults to the screen height.
  final double? availablePaneHeight;
  final ValueChanged<TerminalKeyModifiers>? onModifiersChanged;

  @override
  State<TerminalKeybar> createState() => _TerminalKeybarState();
}

class _TerminalKeybarState extends State<TerminalKeybar> {
  _ModifierInputHandler? _handler;
  KeybarModifierLatches? _latches;
  // Touch devices only, native or in a browser. The device decides, not the
  // look: the bar stands in for keys a touch keyboard lacks.
  bool get _visible => !isDesktopClassPlatform(defaultTargetPlatform);

  bool get _keyboardOnDemand => terminalTouchKeyboardOnDemand;

  @override
  void initState() {
    super.initState();
    if (!_visible) return;
    _latches = KeybarModifierLatches()..addListener(_latchesChanged);
    _attach();
  }

  TerminalKeyModifiers get _modifiers {
    final latches = _latches!;
    return TerminalKeyModifiers(
      ctrl: latches.isActive(KeybarModifier.ctrl),
      alt: latches.isActive(KeybarModifier.alt),
      shift: latches.isActive(KeybarModifier.shift),
      ctrlLocked: latches[KeybarModifier.ctrl] == KeybarLatch.locked,
      altLocked: latches[KeybarModifier.alt] == KeybarLatch.locked,
      shiftLocked: latches[KeybarModifier.shift] == KeybarLatch.locked,
    );
  }

  /// Reports the new state, after the current build when input or a widget
  /// update changed it during one (the callback may set state there).
  void _latchesChanged() {
    final modifiers = _modifiers;
    void notify() {
      if (!mounted || _modifiers != modifiers) return;
      widget.onModifiersChanged?.call(modifiers);
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => notify());
    } else {
      notify();
    }
  }

  void _attach() {
    if (!_visible) return;
    _handler = _ModifierInputHandler(
      widget.terminal.inputHandler,
      () => _modifiers,
      () {
        if (mounted) _latches!.consumeArmed();
      },
    );
    widget.terminal.inputHandler = _handler!;
  }

  void _detach(Terminal terminal) {
    // Another owner may replace the handler while the view is mounted.
    if (_handler != null && identical(terminal.inputHandler, _handler)) {
      terminal.inputHandler = _handler!.delegate;
    }
    _handler?.detached = true;
    _handler = null;
  }

  @override
  void didUpdateWidget(covariant TerminalKeybar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_visible) return;
    if (!identical(oldWidget.terminal, widget.terminal)) {
      _detach(oldWidget.terminal);
      _latches!.releaseAll();
      _attach();
    } else if (widget.readOnly && !oldWidget.readOnly) {
      _latches!.releaseAll();
    }
  }

  @override
  void dispose() {
    _detach(widget.terminal);
    _latches
      ?..removeListener(_latchesChanged)
      ..dispose();
    super.dispose();
  }

  /// The view whose input [TerminalKeybar.focusNode] drives.
  TerminalViewState? get _terminalView =>
      widget.focusNode?.context?.findAncestorStateOfType<TerminalViewState>();

  void _focusTerminal() {
    final view = _keyboardOnDemand ? _terminalView : null;
    if (view != null) {
      // Keys keep the terminal focused but leave the keyboard as it is.
      view.requestFocusWithoutKeyboard();
    } else {
      widget.focusNode?.requestFocus();
    }
  }

  void _toggleSoftKeyboard(bool shown) {
    final view = _terminalView;
    if (view == null) {
      widget.focusNode?.requestFocus();
    } else if (shown) {
      view.closeKeyboard();
    } else {
      view.requestKeyboard();
    }
  }

  Future<void> _paste() async {
    final terminal = widget.terminal;
    // Says why when there is nothing to paste (empty, not text, refused).
    final text = await readClipboardForPaste(
      context,
      maxBytes: terminalPasteMaxBytes,
    );
    if (!mounted || widget.readOnly || !identical(terminal, widget.terminal)) {
      return;
    }
    if (text != null) {
      final approved = await confirmTerminalPaste(
        context,
        text,
        bracketedPasteActive: terminal.bracketedPasteMode,
      );
      if (!mounted ||
          widget.readOnly ||
          !identical(terminal, widget.terminal) ||
          approved == null) {
        return;
      }
      terminal.paste(approved);
    }
    _focusTerminal();
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    return TouchKeybar(
      modifiers: _latches!,
      readOnly: widget.readOnly,
      terminalBackground: widget.terminalBackground,
      availablePaneHeight: widget.availablePaneHeight,
      textScale: TerminalFontZoom.enabled
          ? TerminalFontZoom.scaleFor(widget.terminal)
          : null,
      onKey: widget.terminal.keyInput,
      onPaste: _paste,
      onFocusTarget: _focusTerminal,
      onToggleKeyboard: _keyboardOnDemand ? _toggleSoftKeyboard : null,
    );
  }
}

/// Keys that only change modifier or lock state and so never use up an armed
/// soft modifier.
const _modifierOnlyKeys = <TerminalKey>{
  TerminalKey.shift,
  TerminalKey.shiftLeft,
  TerminalKey.shiftRight,
  TerminalKey.control,
  TerminalKey.controlLeft,
  TerminalKey.controlRight,
  TerminalKey.alt,
  TerminalKey.altLeft,
  TerminalKey.altRight,
  TerminalKey.meta,
  TerminalKey.metaLeft,
  TerminalKey.metaRight,
  TerminalKey.hyper,
  TerminalKey.superKey,
  TerminalKey.fn,
  TerminalKey.fnLock,
  TerminalKey.capsLock,
  TerminalKey.numLock,
  TerminalKey.scrollLock,
};

class _ModifierInputHandler implements TerminalInputHandler {
  _ModifierInputHandler(this.delegate, this.modifiers, this.onEffectiveKey);

  final TerminalInputHandler? delegate;
  final TerminalKeyModifiers Function() modifiers;
  final VoidCallback onEffectiveKey;

  String? _shiftedPrintable(TerminalKeyboardEvent event) {
    final index = event.key.index - TerminalKey.keyA.index;
    if (index >= 0 && index < 26) {
      if (event.ctrl) return String.fromCharCode(index + 1);
      return '${event.alt ? "\x1b" : ""}${String.fromCharCode(65 + index)}';
    }
    if (event.ctrl || event.alt) return null;
    return const {
      TerminalKey.digit1: '!',
      TerminalKey.digit2: '@',
      TerminalKey.digit3: '#',
      TerminalKey.digit4: r'$',
      TerminalKey.digit5: '%',
      TerminalKey.digit6: '^',
      TerminalKey.digit7: '&',
      TerminalKey.digit8: '*',
      TerminalKey.digit9: '(',
      TerminalKey.digit0: ')',
      TerminalKey.minus: '_',
      TerminalKey.equal: '+',
      TerminalKey.bracketLeft: '{',
      TerminalKey.bracketRight: '}',
      TerminalKey.backslash: '|',
      TerminalKey.semicolon: ':',
      TerminalKey.quote: '"',
      TerminalKey.backquote: '~',
      TerminalKey.comma: '<',
      TerminalKey.period: '>',
      TerminalKey.slash: '?',
      TerminalKey.space: ' ',
    }[event.key];
  }

  /// Set once the owning keybar lets go, so a stale wrapper retained by some
  /// other handler chain neither applies nor consumes soft modifiers.
  bool detached = false;

  @override
  String? call(TerminalKeyboardEvent event) {
    if (detached) return delegate?.call(event);
    final soft = modifiers();
    final modified = event.copyWith(
      ctrl: event.ctrl || soft.ctrl,
      alt: event.alt || soft.alt,
      shift: event.shift || soft.shift,
    );
    final result =
        delegate?.call(modified) ??
        (soft.shift ? _shiftedPrintable(modified) : null);
    // Every non-modifier key reaching the handler is the "next key", even when
    // the combination has no mapping and TerminalView falls back to plain
    // text, so an armed modifier cannot linger onto a later key.
    if ((soft.ctrl || soft.alt || soft.shift) &&
        !_modifierOnlyKeys.contains(event.key)) {
      onEffectiveKey();
    }
    return result;
  }
}
