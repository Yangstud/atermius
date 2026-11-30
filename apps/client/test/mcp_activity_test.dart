import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_access_policy.dart';
import 'package:aterm_client/mcp/mcp_activity.dart';
import 'package:aterm_client/mcp/mcp_protocol.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

Map<String, Object?> _call(
  String tool, [
  Map<String, Object?> args = const {},
]) => {
  'jsonrpc': '2.0',
  'id': 1,
  'method': 'tools/call',
  'params': {'name': tool, 'arguments': args},
};

Map<String, dynamic> _content(McpReply reply) =>
    ((reply.body!['result'] as Map)['structuredContent'] as Map)
        .cast<String, dynamic>();

/// The rainbow colours of the first [length] characters an AI entered.
List<int> _rainbow(int length) => [
  for (var i = 0; i < length; i++) McpActivity.tintAt(i),
];

class _Connection implements SshConnection {
  String stdout = 'one\ntwo\n', stderr = '';
  int? exitCode = 0;
  final commands = <String>[];
  @override
  Future<SshExecResult> executeRemoteCommand(
    String command, {
    required SshExecCancellation cancellation,
    List<int>? stdinData,
    Duration timeout = const Duration(minutes: 2),
    int maxOutputBytes = 65536,
    String bashUnavailableMarker = '__ATERMIUS_BASH_UNAVAILABLE__',
  }) async {
    commands.add(command);
    return SshExecResult(
      stdout: stdout,
      stderr: stderr,
      exitCode: exitCode,
      exitSignal: null,
      cancelled: false,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Harness {
  _Harness({int columns = 80}) : terminal = Terminal(maxLines: 4000) {
    terminal.resize(columns, 24);
  }

  bool write = true;
  final input = <String>[];
  final notices = <String>[];
  final Terminal terminal;
  final connection = _Connection();

  /// What the "remote" writes back when it receives input; null echoes
  /// nothing (a password prompt).
  String Function(String text)? remote = (text) => text.replaceAll('\r', '\r\n');

  late final workspace = McpWorkspace(
    scope: () => 'fixture:one',
    describe: () => {'mode': 'fixture'},
    hosts: () => const [
      HostRecord(id: 'h1', name: 'test', address: 'fixture.example'),
      HostRecord(
        id: 'h2',
        name: 'desk',
        address: 'desk.example',
        protocol: HostProtocol.rdp,
      ),
    ],
    sessions: () => [
      McpSession(
        id: 's1',
        name: 'test',
        kind: 'ssh',
        hostId: 'h1',
        state: 'connected',
        isAlive: () => true,
        focus: () {},
        close: () async {},
        input: (text) {
          input.add(text);
          final back = remote?.call(text);
          if (back != null) terminal.write(back);
        },
        terminal: terminal,
        connection: connection,
      ),
      McpSession(
        id: 'desk',
        name: 'desk',
        kind: 'rdp',
        hostId: 'h2',
        state: 'connected',
        isAlive: () => true,
        focus: () {},
        close: () async {},
        input: (_) {},
        notice: notices.add,
      ),
    ],
    connect: (_) async {},
    openConsole: () async {},
  );
  late final protocol = McpProtocol(
    workspace: workspace,
    validateAccess: () {},
    access: (host) => host == null
        ? McpAccessMode.denied
        : write
        ? McpAccessMode.readWrite
        : McpAccessMode.readOnly,
  );

  BufferLine row(int index) => terminal.buffer.lines[index];

  /// Non-empty lines of the terminal scrollback.
  List<String> get screen => [
    for (var i = 0; i < terminal.buffer.lines.length; i++)
      row(i).getText().trimRight(),
  ].where((line) => line.isNotEmpty).toList();

  /// The columns of [index] whose text is tinted as AI input.
  String tinted(int index) {
    final line = row(index);
    final text = StringBuffer();
    for (var column = 0; column < line.length; column++) {
      if (McpActivity.isTint(line.getForeground(column)) &&
          line.getCodePoint(column) != 0) {
        text.writeCharCode(line.getCodePoint(column));
      }
    }
    return text.toString();
  }

  /// The colours (0xRRGGBB) of those columns, left to right. Every one of
  /// them must be marked to adapt to the terminal's theme, whichever way it
  /// got there (typed and echoed, or drawn after ssh_run).
  List<int> tints(int index) {
    final line = row(index);
    return [
      for (var column = 0; column < line.length; column++)
        if (McpActivity.isTint(line.getForeground(column)) &&
            line.getCodePoint(column) != 0)
          line.getForeground(column) & CellColor.adaptive != 0
              ? line.getForeground(column) & CellColor.valueMask
              : throw StateError('column $column of row $index is not adaptive'),
    ];
  }
}

void main() {
  test('a typed command looks like the user typed it, in rainbow colours',
      () async {
    final h = _Harness();
    h.terminal.write('user@host:~\$ ');
    h.remote = (text) => '${text.replaceAll('\r', '\r\n')}total 0\r\nuser@host:~\$ ';

    final run = _content(
      await h.protocol.handle(
        _call('terminal_run', {
          'session_id': 's1',
          'command': 'ls -la',
          'idle_ms': 100,
        }),
      ),
    );
    expect(h.input, ['ls -la\r']);
    // Nothing but what the shell itself wrote.
    expect(h.screen, [r'user@host:~$ ls -la', 'total 0', r'user@host:~$']);
    expect(run['output'], contains('total 0'));
    // The command is tinted; the prompt and the output are not.
    expect(h.tinted(0), 'ls -la');
    expect(h.tinted(1), isEmpty);
    expect(h.tinted(2), isEmpty);
    // Each character has the colour of its place in what was typed.
    expect(h.tints(0), _rainbow('ls -la'.length));
    expect(h.tints(0).toSet(), hasLength('ls -la'.length));
  });

  test('the rainbow has 24 colours and comes round again', () {
    expect(McpActivity.rainbow, hasLength(24));
    expect(McpActivity.rainbow.toSet(), hasLength(24));
    for (final colour in McpActivity.rainbow) {
      expect(colour, inInclusiveRange(0, 0xffffff));
      expect(McpActivity.isTint(CellColor.rgb | colour), isTrue);
      // As cells store it: marked to adapt to the terminal's theme.
      expect(
        McpActivity.isTint(CellColor.rgb | CellColor.adaptive | colour),
        isTrue,
      );
      // The same number under another kind of colour is not it.
      expect(McpActivity.isTint(CellColor.palette | colour), isFalse);
      expect(McpActivity.isTint(colour), isFalse);
    }
    expect(McpActivity.tintAt(0), McpActivity.rainbow.first);
    expect(McpActivity.tintAt(23), McpActivity.rainbow.last);
    expect(McpActivity.tintAt(24), McpActivity.rainbow.first);
    expect(McpActivity.tintAt(50), McpActivity.rainbow[2]);
    expect(
      McpActivity.tintCell(50),
      CellColor.rgb | CellColor.adaptive | McpActivity.rainbow[2],
    );
    // The colour it replaced, and colours a program may use itself.
    expect(McpActivity.isTint(CellColor.rgb | 0xD97757), isFalse);
    expect(McpActivity.isTint(CellColor.rgb | 0xFFFFFF), isFalse);
    expect(McpActivity.isTint(CellColor.normal), isFalse);
  });

  test('typed text is tinted as it is echoed, also across a wrapped line', () async {
    final h = _Harness(columns: 20);
    h.terminal.write(r'$ ');
    const command = 'echo abcdefghijklmnopqrstuvwxyz';
    await h.protocol.handle(
      _call('terminal_write', {'session_id': 's1', 'text': command}),
    );
    expect(h.input, [command]);
    expect(h.row(1).isWrapped, isTrue);
    expect(h.tinted(0) + h.tinted(1), command);
    // The colours run on over the wrap and start again after 24 characters.
    expect(h.tints(0), hasLength(18));
    expect(h.tints(0) + h.tints(1), _rainbow(command.length));
    expect(h.tints(1)[24 - 18], McpActivity.tintAt(0));
  });

  test('a wide glyph has one colour over both its cells', () async {
    final h = _Harness();
    h.terminal.write(r'$ ');
    await h.protocol.handle(
      _call('terminal_write', {'session_id': 's1', 'text': 'cat 日本.txt'}),
    );
    expect(h.tinted(0), 'cat 日本.txt');
    // Colours go by character, not by column.
    expect(h.tints(0), _rainbow('cat 日本.txt'.length));
    final line = h.row(0);
    const first = 2 + 4;
    expect(line.getWidth(first), 2);
    for (final (column, character) in [(first, 4), (first + 2, 5)]) {
      final colour = McpActivity.tintCell(character);
      expect(line.getForeground(column), colour);
      expect(line.getCodePoint(column + 1), 0);
      expect(line.getForeground(column + 1), colour);
    }
    expect(
      line.getForeground(first + 4),
      McpActivity.tintCell(6),
    );
  });

  test('input that is not echoed tints nothing', () async {
    final h = _Harness();
    h.terminal.write('Password: ');
    h.remote = null;
    await h.protocol.handle(
      _call('terminal_write', {'session_id': 's1', 'text': 'hunter2\n'}),
    );
    expect(h.input, ['hunter2\n']);
    expect(h.screen, ['Password:']);
    // Output that arrives later on the same row is not AI input.
    h.terminal.write('\r\nLast login: today\r\n');
    for (var i = 0; i < 3; i++) {
      expect(h.tinted(i), isEmpty);
    }
  });

  test('only the part the shell really echoed is tinted', () async {
    final h = _Harness();
    h.terminal.write(r'$ ');
    // The remote shows something else after the first word.
    h.remote = (_) => 'make XXXX';
    await h.protocol.handle(
      _call('terminal_write', {'session_id': 's1', 'text': 'make test'}),
    );
    expect(h.tinted(0), 'make ');
  });

  test('a shell that redraws the line keeps the tint', () async {
    final h = _Harness();
    h.terminal.write(r'$ ');
    await h.protocol.handle(
      _call('terminal_write', {'session_id': 's1', 'text': 'git status'}),
    );
    expect(h.tinted(0), 'git status');
    expect(h.tints(0), _rainbow('git status'.length));
    // Syntax highlighting: the shell paints the line again in its own
    // colours.
    h.terminal.write('\r\x1b[K\$ \x1b[32mgit\x1b[0m status');
    expect(h.tinted(0), 'git status');
    // Every character has the colour it had.
    expect(h.tints(0), _rainbow('git status'.length));
  });

  test('full-screen programs are left alone', () async {
    final h = _Harness();
    h.terminal.write('\x1b[?1049h');
    await h.protocol.handle(
      _call('terminal_write', {'session_id': 's1', 'text': ':wq'}),
    );
    expect(h.input, [':wq']);
    expect(h.tinted(0), isEmpty);
  });

  test('a command on its own channel is shown as the shell would show it',
      () async {
    final h = _Harness();
    h.terminal.write('\x1b[32muser@host\x1b[0m:~\$ ');
    final promptColour = h.row(0).getForeground(0);

    final exec = _content(
      await h.protocol.handle(
        _call('ssh_exec', {'session_id': 's1', 'command': 'uname -a'}),
      ),
    );
    expect(exec['stdout'], 'one\ntwo\n');
    expect(h.screen, [
      r'user@host:~$ uname -a',
      'one',
      'two',
      r'user@host:~$',
    ]);
    expect(h.tinted(0), 'uname -a');
    expect(h.tinted(1), isEmpty);
    // The command's characters take the rainbow's colours in order; the
    // output and the prompt underneath have none of them.
    expect(h.tints(0), _rainbow('uname -a'.length));
    expect(h.tinted(2), isEmpty);
    expect(h.tinted(3), isEmpty);
    // The prompt is drawn again as it was and the cursor is back after it,
    // where the shell believes it is.
    expect(h.row(3).getForeground(0), promptColour);
    expect(h.terminal.buffer.cursorX, r'user@host:~$ '.length);
    expect(h.terminal.buffer.absoluteCursorY, 3);
    // Later output of the shell is not tinted.
    h.terminal.write('ls\r\n');
    expect(h.tinted(3), isEmpty);
    expect(h.input, isEmpty);
  });

  test('a script of several lines runs on through the rainbow', () {
    final h = _Harness(columns: 20);
    h.terminal.write('\x1b[1;34m~\x1b[0m \$ ');
    const script =
        'for f in *.log; do gzip "\$f"; done\n'
        '\tls -la /var/log\n'
        'echo 完了';
    McpActivity.ran(h.workspace.sessions().first, script, output: 'ok\n');

    expect(h.screen, [
      r'~ $ for f in *.log;',
      r'do gzip "$f"; done',
      'ls -la /var/',
      'log',
      'echo 完了',
      'ok',
      r'~ $',
    ]);
    // A tab moves the cursor and is not a cell of its own.
    expect(h.row(2).getCodePoint(7), 0);
    expect(h.row(2).getCodePoint(8), 0x6c);
    final shown = [for (var i = 0; i < 5; i++) h.tinted(i)].join();
    expect(shown, script.replaceAll(RegExp(r'[\n\t]'), ''));
    // Line breaks take no colour; every other character, the tab included,
    // takes the next one.
    final expected = <int>[];
    var index = 0;
    for (final rune in script.runes) {
      if (rune == 0x0a) continue;
      if (rune != 0x09) expected.add(McpActivity.tintAt(index));
      index++;
    }
    expect([for (var i = 0; i < 5; i++) ...h.tints(i)], expected);
    expect(h.tinted(5), isEmpty);
    expect(h.tinted(6), isEmpty);
    // The prompt keeps its own colours and the pen is what it was.
    expect(h.row(6).getForeground(0), h.row(0).getForeground(0));
    expect(h.row(6).getForeground(2), h.row(0).getForeground(2));
    h.terminal.write('next');
    expect(h.tinted(6), isEmpty);
  });

  test('nothing a command printed can drive the terminal', () async {
    final h = _Harness();
    h.terminal.write(r'$ ');
    h.connection.stdout = 'ok\x1b[2J\x1b]52;c;AAAA\x07\rgone\n';
    await h.protocol.handle(
      _call('ssh_exec', {
        'session_id': 's1',
        'command': 'printf "\x1b[2J"; cat /tmp/x',
      }),
    );
    expect(h.screen.first, r'$ printf "\e[2J"; cat /tmp/x');
    expect(h.screen[1], r'ok\e[2J\e]52;c;AAAA\x07gone');
    expect(h.screen.last, r'$');
  });

  test('long output is shown in part and says how much is left out', () async {
    final h = _Harness();
    h.terminal.write(r'$ ');
    h.connection.stdout = [for (var i = 0; i < 500; i++) 'line $i'].join('\n');
    final exec = _content(
      await h.protocol.handle(
        _call('ssh_exec', {'session_id': 's1', 'command': 'seq'}),
      ),
    );
    // The client gets everything.
    expect((exec['stdout'] as String).split('\n'), hasLength(500));
    expect(h.screen, hasLength(McpActivity.maxEchoLines + 3));
    expect(h.screen[h.screen.length - 2], '… +300 lines');
  });

  test('a full-screen program is not drawn over; the command appears when it '
      'exits', () async {
    final h = _Harness();
    h.terminal.write(r'$ ');
    h.terminal.write('\x1b[?1049h');
    h.terminal.write('editor');
    await h.protocol.handle(
      _call('ssh_exec', {'session_id': 's1', 'command': 'uptime'}),
    );
    expect(h.screen, ['editor']);
    h.terminal.write('\x1b[?1049l');
    await Future<void>.delayed(Duration.zero);
    expect(h.screen, [r'$ uptime', 'one', 'two', r'$']);
  });

  test('reading, waiting and focusing leave the terminal untouched', () async {
    final h = _Harness();
    h.terminal.write('user@host:~\$ make\r\ndone\r\nuser@host:~\$ ');
    final before = h.screen;
    for (final call in [
      _call('terminal_read', {'session_id': 's1'}),
      _call('terminal_screen', {'session_id': 's1'}),
      _call('terminal_search', {'session_id': 's1', 'pattern': 'done'}),
      _call('terminal_wait', {'session_id': 's1', 'idle_ms': 100}),
      _call('session_focus', {'session_id': 's1'}),
      _call('terminal_send_keys', {
        'session_id': 's1',
        'keys': ['ctrl_c'],
      }),
      _call('ui_notify', {'session_id': 's1', 'message': 'hello'}),
    ]) {
      h.remote = null;
      expect((await h.protocol.handle(call)).status, 200);
    }
    expect(h.screen, before);
    for (var i = 0; i < 3; i++) {
      expect(h.tinted(i), isEmpty);
    }
  });

  test('a refused step writes nothing', () async {
    final h = _Harness()..write = false;
    h.terminal.write(r'$ ');
    final refused = _content(
      await h.protocol.handle(
        _call('terminal_run', {'session_id': 's1', 'command': 'rm -rf /'}),
      ),
    );
    expect(refused['error'], 'read_only');
    expect(h.input, isEmpty);
    expect(h.screen, [r'$']);
  });

  test('a remote desktop shows what MCP does as a notice', () async {
    final h = _Harness();
    await h.protocol.handle(_call('session_focus', {'session_id': 'desk'}));
    expect(h.notices, ['session_focus']);
  });
}
