import 'dart:async';

import 'package:xterm/xterm.dart';

import 'mcp_workspace.dart';

/// How what an external AI client does appears in the session it acts on.
///
/// It looks like the user's own work. A command the client types
/// (`terminal_run`, `terminal_write`) is typed at the prompt and its output
/// is the shell's. A command it runs on a channel of its own (`ssh_exec`,
/// `ssh_run`) is shown the way the shell would have shown it: the command
/// after the prompt, its output below, the prompt again. The one difference
/// is colour: what the AI entered runs through the [rainbow], a colour per
/// character. Nothing else is written into a terminal; every call is listed
/// in the AI activity panel.
///
/// A remote desktop has no text to blend into, so it keeps a short notice
/// over its view.
abstract final class McpActivity {
  /// Colours of what an AI client entered, as 0xRRGGBB: a rainbow the text
  /// runs through one step per character, from red-orange round to red-orange
  /// again every 24 characters.
  ///
  /// All of them are equally light, so no character reads fainter than its
  /// neighbours: OKLCH with L = 0.74 and hue 25° + 15° per step. Chroma is
  /// 0.16, lowered where sRGB has no such colour until it has one (never by
  /// clipping a channel). On #1E1E1E their contrast is 6.7:1 to 7.8:1.
  ///
  /// These are the colours for a dark terminal. Cells get them through
  /// [tintCell], which lets the view darken them on a light theme.
  static const List<int> rainbow = [
    0xFF7E77, 0xFD8358, 0xF68C36, 0xEA9602, 0xD6A200, 0xC2AC00,
    0xA8B61F, 0x89BE47, 0x61C568, 0x23C987, 0x00C7A6, 0x00C4BD,
    0x00C1D0, 0x00BEE5, 0x00B8FF, 0x60B0FF, 0x81A8FF, 0x9AA0FF,
    0xB296FF, 0xCA8CF5, 0xDD84E2, 0xEC7FCA, 0xF77CB0, 0xFE7B94,
  ];

  /// Colour, as 0xRRGGBB, of the character at [index] of what an AI client
  /// entered. It goes by the character's place in the text, not by where it
  /// is on the screen, so a line the shell draws again keeps its colours.
  static int tintAt(int index) => rainbow[index % rainbow.length];

  /// The foreground a buffer cell gets for the character at [index] of
  /// what an AI client entered: its [tintAt] colour, marked
  /// [CellColor.adaptive]. The table is made for dark terminals; with the
  /// mark the view draws each colour dark enough for a light theme (same
  /// hue, contrast of at least 4.5:1) and follows a change of theme.
  static int tintCell(int index) =>
      CellColor.rgb | CellColor.adaptive | tintAt(index);

  /// Whether [cellForeground], a foreground as a buffer cell stores it, is
  /// one of the [rainbow] colours.
  static bool isTint(int cellForeground) =>
      cellForeground & ~(CellColor.valueMask | CellColor.adaptive) ==
          CellColor.rgb &&
      rainbow.contains(cellForeground & CellColor.valueMask);

  /// Longest argument shown on one line of a remote-desktop notice.
  static const maxValueLength = 240;

  /// Most of a command shown in the terminal; the rest is elided.
  static const maxCommandLength = 4000;

  /// Most command output shown in the terminal after `ssh_exec`/`ssh_run`.
  /// The client always receives its own, larger share.
  static const maxEchoBytes = 16 * 1024;
  static const maxEchoLines = 200;

  /// How long typed input is watched for its echo.
  static const echoWindow = Duration(seconds: 6);

  static final _pending = Expando<List<void Function(Terminal)>>('mcp shown');
  static final _waiting = Expando<bool>('mcp waiting');

  /// [value] on one line: control characters become visible escapes so
  /// nothing an AI client or a remote command produced can drive the
  /// terminal, and long values are cut. [keepLines] leaves line breaks and
  /// tabs to the caller.
  static String printable(
    String value, {
    int max = maxValueLength,
    bool keepLines = false,
  }) {
    final buffer = StringBuffer();
    var length = 0;
    for (final rune in value.runes) {
      if (length >= max) {
        buffer.write('…');
        break;
      }
      final text = switch (rune) {
        0x0a when keepLines => '\n',
        0x09 when keepLines => '\t',
        0x0a => r'\n',
        0x0d => r'\r',
        0x09 => r'\t',
        0x1b => r'\e',
        < 0x20 || 0x7f => '\\x${rune.toRadixString(16).padLeft(2, '0')}',
        >= 0x80 && < 0xa0 => '\\x${rune.toRadixString(16)}',
        _ => String.fromCharCode(rune),
      };
      buffer.write(text);
      length += text.length;
    }
    return buffer.toString();
  }

  /// A step of [tool] in [session] that has no terminal form of its own.
  /// Terminals stay as they are; a remote desktop shows a short notice.
  static void show(
    McpSession session,
    String tool, {
    String detail = '',
    String? output,
  }) {
    if (session.terminal != null) return;
    session.notice?.call(detail.isEmpty ? tool : '$tool $detail');
  }

  /// Call right before [text] is sent to [session] as terminal input: when
  /// the shell echoes it, the echo is tinted, each character with its
  /// [tintAt]. Only text that really comes back is coloured (a password is
  /// not echoed and nothing changes), and only up to the first line break.
  /// Full-screen programs are left alone.
  static void typed(McpSession session, String text) {
    final terminal = session.terminal;
    if (terminal == null || terminal.isUsingAltBuffer) return;
    final end = text.indexOf(RegExp(r'[\r\n]'));
    final line = end < 0 ? text : text.substring(0, end);
    final expected = line.runes
        .where((rune) => rune >= 0x20 && rune != 0x7f)
        .toList(growable: false);
    if (expected.isEmpty) return;
    final buffer = terminal.buffer;
    _EchoTint(
      terminal,
      buffer,
      buffer.createAnchor(buffer.cursorX, buffer.absoluteCursorY),
      expected,
    ).start();
  }

  /// Shows [command], run on a channel of its own, and its [output] in
  /// [session]'s terminal the way the shell would have: the command (tinted,
  /// each character with its [tintAt]) where the cursor is, the output below
  /// it and whatever stood on the cursor's line (the prompt) once more
  /// underneath, so the shell and the screen still agree on where the cursor
  /// is. Nothing is sent to the remote.
  static void ran(McpSession session, String command, {String output = ''}) {
    final terminal = session.terminal;
    if (terminal == null) {
      session.notice?.call(printable(command));
      return;
    }
    (_pending[terminal] ??= []).add(
      (terminal) => _writeTranscript(terminal, command, output),
    );
    flush(terminal);
  }

  /// Writes what is queued for [terminal] unless a full-screen program owns
  /// the screen; then it is written once the normal screen is back.
  static void flush(Terminal terminal) {
    final queue = _pending[terminal];
    if (queue == null || queue.isEmpty) return;
    if (terminal.isUsingAltBuffer) {
      if (_waiting[terminal] == true) return;
      _waiting[terminal] = true;
      late final void Function() retry;
      retry = () {
        if (terminal.isUsingAltBuffer || _waiting[terminal] != true) return;
        _waiting[terminal] = false;
        // Not inside the notification that reported the switch: listeners
        // cannot be removed, nor the terminal written to, from within it.
        scheduleMicrotask(() {
          terminal.removeListener(retry);
          flush(terminal);
        });
      };
      terminal.addListener(retry);
      return;
    }
    final writers = List.of(queue);
    queue.clear();
    // Only the newest are worth showing after a long full-screen session.
    for (final write in writers.skip(writers.length > 20 ? writers.length - 20 : 0)) {
      write(terminal);
    }
  }

  static void _writeTranscript(Terminal terminal, String command, String output) {
    final buffer = terminal.buffer;
    final pen = terminal.cursor;
    final restore = _sgr(pen.foreground, pen.background, pen.attrs);
    final prompt = _lineBeforeCursor(buffer);
    final shown = printable(
      command.trimRight(),
      max: maxCommandLength,
      keepLines: true,
    );
    // The command is entered with the pen itself, character by character:
    // an escape sequence can say a colour but not that it adapts to the
    // theme ([tintCell]). A script of several lines runs on through the
    // rainbow: line breaks take no colour and do not count.
    var index = 0;
    for (final rune in shown.runes) {
      if (rune == 0x0a) {
        terminal
          ..carriageReturn()
          ..lineFeed();
        continue;
      }
      if (rune == 0x09) {
        // Moves the cursor like a tab the shell echoed. It has no cell to
        // colour but takes its step of the rainbow like any character.
        terminal.tab();
        index++;
        continue;
      }
      pen.foreground = tintCell(index++);
      terminal.writeChar(rune);
    }
    final text = StringBuffer('\x1b[0m\r\n');
    final lines = _echo(output);
    for (final line in lines.shown) {
      text
        ..write(line)
        ..write('\r\n');
    }
    if (lines.more > 0) {
      text.write('\x1b[2m… +${lines.more} lines\x1b[0m\r\n');
    }
    text
      ..write(prompt)
      ..write(restore);
    terminal.write(text.toString());
  }

  /// The cursor's logical line up to the cursor, with its colours, as text
  /// that draws it again; empty when the cursor is at the start of a line.
  static String _lineBeforeCursor(Buffer buffer) {
    final lines = buffer.lines;
    final last = buffer.absoluteCursorY;
    if (last < 0 || last >= lines.length) return '';
    var first = last;
    while (first > 0 && lines[first].isWrapped) {
      first--;
    }
    final text = StringBuffer();
    int? shownForeground, shownBackground, shownAttributes;
    for (var row = first; row <= last; row++) {
      final line = lines[row];
      final end = row == last ? buffer.cursorX : line.length;
      for (var column = 0; column < end && column < line.length; column++) {
        final codePoint = line.getCodePoint(column);
        if (codePoint == 0) {
          // The second half of a wide glyph draws nothing of its own.
          if (column > 0 && line.getWidth(column - 1) == 2) continue;
        }
        final foreground = line.getForeground(column);
        final background = line.getBackground(column);
        final attributes = line.getAttributes(column);
        if (foreground != shownForeground ||
            background != shownBackground ||
            attributes != shownAttributes) {
          text.write(_sgr(foreground, background, attributes));
          shownForeground = foreground;
          shownBackground = background;
          shownAttributes = attributes;
        }
        text.writeCharCode(codePoint == 0 ? 0x20 : codePoint);
      }
    }
    if (text.isEmpty) return '';
    return '$text\x1b[0m';
  }


  static String _sgr(int foreground, int background, int attributes) {
    final codes = <Object>[0];
    if (attributes & CellAttr.bold != 0) codes.add(1);
    if (attributes & CellAttr.faint != 0) codes.add(2);
    if (attributes & CellAttr.italic != 0) codes.add(3);
    if (attributes & CellAttr.underline != 0) codes.add(4);
    if (attributes & CellAttr.blink != 0) codes.add(5);
    if (attributes & CellAttr.inverse != 0) codes.add(7);
    if (attributes & CellAttr.invisible != 0) codes.add(8);
    if (attributes & CellAttr.strikethrough != 0) codes.add(9);
    _color(codes, foreground, 30);
    _color(codes, background, 40);
    return '\x1b[${codes.join(';')}m';
  }

  static void _color(List<Object> codes, int color, int base) {
    final value = color & CellColor.valueMask;
    switch (color & CellColor.typeMask) {
      case CellColor.named:
        codes.add(value < 8 ? base + value : base + 60 + (value & 7));
      case CellColor.palette:
        codes.addAll([base + 8, 5, value & 0xff]);
      case CellColor.rgb:
        codes.addAll([
          base + 8,
          2,
          (value >> 16) & 0xff,
          (value >> 8) & 0xff,
          value & 0xff,
        ]);
    }
  }

  static ({List<String> shown, int more}) _echo(String output) {
    if (output.isEmpty) return (shown: const [], more: 0);
    final all = output.replaceAll('\r\n', '\n').split('\n');
    while (all.isNotEmpty && all.last.trim().isEmpty) {
      all.removeLast();
    }
    final shown = <String>[];
    var bytes = 0;
    for (final raw in all) {
      final line = printable(raw.replaceAll('\r', ''), max: 2000, keepLines: true);
      if (shown.length >= maxEchoLines || bytes + line.length > maxEchoBytes) {
        break;
      }
      bytes += line.length + 1;
      shown.add(line);
    }
    return (shown: shown, more: all.length - shown.length);
  }
}

/// Tints the echo of text an AI client typed, as it arrives.
///
/// The cells from where the cursor was are compared with what was sent; the
/// leading part that matches is what the shell echoed and gets the tint,
/// each character the colour of its place in what was sent. Shells that
/// redraw the line while or after it is entered (syntax highlighting) are
/// followed until the window ends.
class _EchoTint {
  _EchoTint(this.terminal, this.buffer, this.anchor, this.expected);

  final Terminal terminal;
  final Buffer buffer;
  final CellAnchor anchor;
  final List<int> expected;
  Timer? _deadline;
  bool _applying = false;
  bool _done = false;

  void start() {
    terminal.addListener(_changed);
    _deadline = Timer(McpActivity.echoWindow, _finish);
  }

  void _finish() {
    if (_done) return;
    _done = true;
    _deadline?.cancel();
    anchor.dispose();
    // Possibly called from within a notification, where the terminal's
    // listeners cannot be changed.
    scheduleMicrotask(() => terminal.removeListener(_changed));
  }

  void _changed() {
    if (_done || _applying) return;
    if (!anchor.attached || !identical(terminal.buffer, buffer)) {
      _finish();
      return;
    }
    _applying = true;
    try {
      if (_apply()) terminal.notifyListeners();
    } finally {
      _applying = false;
    }
  }

  /// Tints the echoed part; true when a cell changed colour.
  bool _apply() {
    final lines = buffer.lines;
    var row = anchor.y;
    var column = anchor.x;
    var matched = 0;
    var changed = false;
    while (matched < expected.length && row < lines.length) {
      final line = lines[row];
      if (column >= line.length) {
        // Continues on the next row only when the terminal wrapped it.
        row++;
        column = 0;
        if (row >= lines.length || !lines[row].isWrapped) break;
        continue;
      }
      final codePoint = line.getCodePoint(column);
      if (codePoint == 0 && column > 0 && line.getWidth(column - 1) == 2) {
        // Second half of the wide glyph just matched: that glyph's colour.
        if (_paint(line, column, matched > 0 ? matched - 1 : 0)) changed = true;
        column++;
        continue;
      }
      if (codePoint != expected[matched]) break;
      if (_paint(line, column, matched)) changed = true;
      matched++;
      column++;
    }
    return changed;
  }

  /// Gives the cell at [column] the colour of character [index] of what was
  /// typed; true when it had another.
  bool _paint(BufferLine line, int column, int index) {
    final colour = McpActivity.tintCell(index);
    if (line.getForeground(column) == colour) return false;
    line.setForeground(column, colour);
    return true;
  }
}
