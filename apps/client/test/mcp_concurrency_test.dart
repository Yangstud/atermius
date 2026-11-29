import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_access_policy.dart';
import 'package:aterm_client/mcp/mcp_protocol.dart';
import 'package:aterm_client/mcp/mcp_tools.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

Map<String, Object?> _call(
  String tool,
  Map<String, Object?> args, {
  Object id = 1,
}) => {
  'jsonrpc': '2.0',
  'id': id,
  'method': 'tools/call',
  'params': {'name': tool, 'arguments': args},
};

Map<String, dynamic> _content(McpReply reply) =>
    ((reply.body!['result'] as Map)['structuredContent'] as Map)
        .cast<String, dynamic>();

class _Harness {
  final input = <String, List<String>>{'s1': [], 's2': []};
  final terminals = {'s1': Terminal(), 's2': Terminal()};

  McpSession _session(String id, String host) => McpSession(
    id: id,
    name: id,
    kind: 'ssh',
    hostId: host,
    state: 'connected',
    isAlive: () => true,
    focus: () {},
    close: () async {},
    input: input[id]!.add,
    terminal: terminals[id],
  );

  late final protocol = McpProtocol(
    workspace: McpWorkspace(
      scope: () => 'fixture:one',
      describe: () => {'mode': 'fixture'},
      hosts: () => const [
        HostRecord(id: 'h1', name: 'one', address: 'one.example'),
        HostRecord(id: 'h2', name: 'two', address: 'two.example'),
      ],
      sessions: () => [_session('s1', 'h1'), _session('s2', 'h2')],
      connect: (_) async {},
      openConsole: () async {},
    ),
    validateAccess: () {},
    access: (host) =>
        host == null ? McpAccessMode.denied : McpAccessMode.readWrite,
  );

  /// A `terminal_run` on [session] that keeps waiting (nothing answers).
  Future<McpReply> waitingRun(
    String session, {
    Object id = 'run',
    Map<String, String> headers = const {},
  }) => protocol.handle(
    _call('terminal_run', {
      'session_id': session,
      'command': 'make',
      'until': 'NEVER',
      'timeout_seconds': 20,
    }, id: id),
    headers: headers,
  );

  Future<void> cancel(Object id, {Map<String, String> headers = const {}}) =>
      protocol.handle({
        'jsonrpc': '2.0',
        'method': 'notifications/cancelled',
        'params': {'requestId': id},
      }, headers: headers);
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  test('only calls that change the same target wait for each other', () async {
    final h = _Harness();
    final running = h.waitingRun('s1');
    await _settle();
    expect(h.protocol.runningCalls, 1);

    // Typing into the terminal that is being typed into: refused, and the
    // message says what is in the way.
    final busy = _content(
      await h.protocol.handle(
        _call('terminal_write', {'session_id': 's1', 'text': 'x'}, id: 2),
      ),
    );
    expect(busy['error'], 'busy');
    expect(busy['message'], contains('terminal_run'));
    expect(h.input['s1'], ['make\r']);

    // Reading the same terminal, listing, and working on another session
    // all go ahead.
    for (final call in [
      _call('terminal_read', {'session_id': 's1'}, id: 3),
      _call('terminal_screen', {'session_id': 's1'}, id: 4),
      _call('sessions_list', {}, id: 5),
      _call('hosts_list', {}, id: 6),
      _call('terminal_write', {'session_id': 's2', 'text': 'y'}, id: 7),
    ]) {
      final reply = _content(await h.protocol.handle(call));
      expect(reply, isNot(contains('error')), reason: '$call');
    }
    expect(h.input['s2'], ['y']);

    await h.cancel('run');
    expect(_content(await running)['error'], 'cancelled');
    // Free again.
    expect(
      _content(
        await h.protocol.handle(
          _call('terminal_write', {'session_id': 's1', 'text': 'x'}, id: 8),
        ),
      )['sent'],
      true,
    );
  });

  test('what a tool call must not overlap with', () {
    McpToolDefinition tool(String name) =>
        mcpTools.firstWhere((t) => t.name == name);
    expect(mcpCallLock(tool('terminal_read'), {'session_id': 'a'}), isNull);
    expect(mcpCallLock(tool('ssh_exec'), {'session_id': 'a'}), isNull);
    expect(mcpCallLock(tool('ssh_run'), {'host': 'a'}), isNull);
    expect(mcpCallLock(tool('ui_notify'), {'message': 'm'}), isNull);
    expect(
      mcpCallLock(tool('terminal_run'), {'session_id': 'a'}),
      mcpCallLock(tool('session_close'), {'session_id': 'a'}),
    );
    expect(
      mcpCallLock(tool('terminal_run'), {'session_id': 'a'}),
      isNot(mcpCallLock(tool('terminal_run'), {'session_id': 'b'})),
    );
    // Files and the terminal of one session are independent of each other.
    expect(
      mcpCallLock(tool('sftp_remove'), {'session_id': 'a'}),
      isNot(mcpCallLock(tool('terminal_run'), {'session_id': 'a'})),
    );
    expect(
      mcpCallLock(tool('host_connect'), {'host_id': 'h'}),
      isNot(mcpCallLock(tool('host_connect'), {'host_id': 'i'})),
    );
    expect(mcpCallLock(tool('console_open'), {}), isNotNull);
    // Looking at the window and acting on it take turns, whatever they
    // name; waiting for a session and answering its question do not clash
    // with opening it.
    expect(mcpCallLock(tool('ui_snapshot'), {}), 'ui');
    expect(mcpCallLock(tool('ui_click'), {'ref': 's1e2'}), 'ui');
    expect(mcpCallLock(tool('ui_set_text'), {'session_id': 'a'}), 'ui');
    expect(mcpCallLock(tool('session_wait'), {'session_id': 'a'}), isNull);
    expect(
      mcpCallLock(tool('session_answer_prompt'), {'session_id': 'a'}),
      isNot(mcpCallLock(tool('host_connect'), {'host_id': 'a'})),
    );
  });

  test('request IDs of different clients do not collide', () async {
    final h = _Harness();
    final first = (await h.protocol.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {
        'protocolVersion': '2025-03-26',
        'capabilities': <String, Object?>{},
        'clientInfo': {'name': 'a', 'version': '1'},
      },
    })).headers['Mcp-Session-Id']!;
    final second = (await h.protocol.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {
        'protocolVersion': '2025-03-26',
        'capabilities': <String, Object?>{},
        'clientInfo': {'name': 'b', 'version': '1'},
      },
    })).headers['Mcp-Session-Id']!;
    expect(first, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(second, isNot(first));

    // Both clients use request ID 2 at the same time.
    final a = h.waitingRun('s1', id: 2, headers: {'mcp-session-id': first});
    final b = h.waitingRun('s2', id: 2, headers: {'mcp-session-id': second});
    await _settle();
    expect(h.protocol.runningCalls, 2);
    // A client without a session uses the same ID for a read: no clash.
    expect(
      (await h.protocol.handle(_call('sessions_list', {}, id: 2))).status,
      200,
    );

    // Each cancellation reaches only its own client's call.
    await h.cancel(2, headers: {'mcp-session-id': second});
    expect(_content(await b)['error'], 'cancelled');
    await _settle();
    expect(h.protocol.runningCalls, 1);
    await h.cancel(2, headers: {'mcp-session-id': first});
    expect(_content(await a)['error'], 'cancelled');
  });

  test('a rejected argument is named', () async {
    final h = _Harness();
    Future<String> rejected(String tool, Map<String, Object?> args) async {
      final reply = await h.protocol.handle(_call(tool, args));
      expect(reply.status, 400);
      return ((reply.body!['error'] as Map)['message']) as String;
    }

    expect(
      await rejected('terminal_read', {'session': 's1'}),
      allOf(contains('no argument session'), contains('session_id')),
    );
    expect(
      await rejected('terminal_run', {'session_id': 's1'}),
      contains('requires command'),
    );
    expect(
      await rejected('terminal_read', {'session_id': 's1', 'lines': 0}),
      contains('lines must be between'),
    );
    expect(
      await rejected('terminal_send_keys', {
        'session_id': 's1',
        'keys': ['nope'],
      }),
      contains('keys items: each must be one of'),
    );
    expect(
      await rejected('ssh_run', {'host': 'one', 'command': 1}),
      contains('command must be a string'),
    );
    // The value itself is never repeated back.
    expect(
      await rejected('terminal_write', {'session_id': 's1', 'text': 5}),
      isNot(contains('5')),
    );
  });
}
