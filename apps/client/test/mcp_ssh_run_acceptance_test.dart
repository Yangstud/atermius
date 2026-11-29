// End-to-end check of ssh_run / ssh_exec / terminal_run against a real SSH
// server, through the real exec channel code. Skipped unless a server is
// named:
//
//   flutter test test/mcp_ssh_run_acceptance_test.dart \
//     --dart-define=SSH_ACCEPTANCE=127.0.0.1:22922:user:/path/to/private_key
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_access_policy.dart';
import 'package:aterm_client/mcp/mcp_activity.dart';
import 'package:aterm_client/mcp/mcp_protocol.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

const _target = String.fromEnvironment('SSH_ACCEPTANCE');

void main() {
  test(
    'ssh_run, ssh_exec and terminal_run on a real SSH server',
    () async {
      final parts = _target.split(':');
      final client = SSHClient(
        await SSHSocket.connect(parts[0], int.parse(parts[1])),
        username: parts[2],
        identities: SSHKeyPair.fromPem(await File(parts[3]).readAsString()),
      );
      addTearDown(client.close);
      final shell = await client.shell(
        pty: const SSHPtyConfig(width: 120, height: 30),
      );
      final connection = SshConnection(client: client, session: shell);
      final terminal = Terminal(maxLines: 4000)..resize(120, 30);
      final subscription = connection.output.listen(terminal.write);
      addTearDown(subscription.cancel);

      var id = 0;
      final protocol = McpProtocol(
        workspace: McpWorkspace(
          scope: () => 'e2e',
          describe: () => {'mode': 'e2e'},
          hosts: () => [
            HostRecord(
              id: 'h1',
              name: 'Fixture',
              address: parts[0],
              port: int.parse(parts[1]),
              username: parts[2],
            ),
          ],
          sessions: () => [
            McpSession(
              id: 's1',
              name: 'Fixture',
              kind: 'ssh',
              hostId: 'h1',
              state: 'connected',
              isAlive: () => true,
              focus: () {},
              close: () async {},
              input: connection.input,
              terminal: terminal,
              connection: connection,
            ),
          ],
          connect: (_) async {},
          openConsole: () async {},
        ),
        validateAccess: () {},
        access: (host) =>
            host == 'h1' ? McpAccessMode.readWrite : McpAccessMode.denied,
      );
      addTearDown(protocol.close);
      Future<Map> call(String name, Map<String, Object?> args) async {
        final reply = await protocol.handle({
          'jsonrpc': '2.0',
          'id': ++id,
          'method': 'tools/call',
          'params': {'name': name, 'arguments': args},
        });
        final result = reply.body!['result'] as Map;
        expect(result['isError'], isFalse, reason: '$name: $result');
        return result['structuredContent'] as Map;
      }

      List<String> screen() => [
        for (var i = 0; i < terminal.buffer.lines.length; i++)
          terminal.buffer.lines[i].getText().trimRight(),
      ].where((line) => line.isNotEmpty).toList();
      String tinted(BufferLine line) => String.fromCharCodes([
        for (var column = 0; column < line.length; column++)
          if (line.getForeground(column) == (CellColor.rgb | McpActivity.tint) &&
              line.getCodePoint(column) != 0)
            line.getCodePoint(column),
      ]);

      // The login shell prints its prompt.
      await call('terminal_wait', {
        'session_id': 's1',
        'idle_ms': 500,
        'timeout_seconds': 10,
      });
      final prompt = screen().last;
      expect(prompt, isNotEmpty);

      // By name, like `ssh fixture 'command'`: both streams, the exit code.
      final quick = await call('ssh_run', {
        'host': 'fixture',
        'command': 'echo to-out; echo to-err >&2; exit 3',
      });
      expect(quick['running'], isFalse);
      expect(quick['exit_code'], 3);
      expect(quick['output'], allOf(contains('to-out'), contains('to-err')));
      // Shown as the shell would have shown it, the prompt drawn again.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final shown = screen();
      expect(shown[shown.length - 4], endsWith('echo to-out; echo to-err >&2; exit 3'));
      expect(shown.sublist(shown.length - 3, shown.length - 1),
          unorderedEquals(['to-out', 'to-err']));
      expect(shown.last, prompt);

      // A script with stdin, by address.
      final script = await call('ssh_run', {
        'host': '${parts[2]}@${parts[0]}:${parts[1]}',
        'command': 'read first\nprintf "got %s\\n" "\$first"\ncat | wc -l',
        'stdin': 'alpha\nbeta\ngamma\n',
      });
      expect(script['exit_code'], 0);
      expect(script['output'], contains('got alpha'));
      expect((script['output'] as String).trim().split('\n').last.trim(), '2');

      // A long command: returns, streams, ends.
      final started = await call('ssh_run', {
        'host': 'fixture',
        'command':
            'for i in 1 2 3 4; do echo tick-\$i; sleep 0.4; done; echo finished',
        'wait_seconds': 0,
      });
      expect(started['running'], isTrue);
      final runId = started['run_id'];
      var output = started['output'] as String;
      var polls = 0;
      Map last = started;
      while (last['running'] == true && polls < 20) {
        last = await call('ssh_run_output', {'run_id': runId, 'wait_seconds': 1});
        output += last['output'] as String;
        polls++;
      }
      expect(last['exit_code'], 0);
      expect(output.trim().split('\n'), [
        'tick-1',
        'tick-2',
        'tick-3',
        'tick-4',
        'finished',
      ]);
      // It was read while it ran, not only at the end.
      expect(polls, greaterThan(1));

      // Several at once, and one stopped.
      final parallel = await Future.wait([
        for (final n in [1, 2, 3])
          call('ssh_run', {'host': 'fixture', 'command': 'sleep 0.5; echo p$n'}),
        call('ssh_exec', {'session_id': 's1', 'command': 'echo exec-ok'}),
      ]);
      expect(parallel.take(3).map((r) => (r['output'] as String).trim()), [
        'p1',
        'p2',
        'p3',
      ]);
      expect(parallel.last['stdout'], 'exec-ok\n');
      final endless = await call('ssh_run', {
        'host': 'fixture',
        'command': 'echo begun; sleep 600',
        'wait_seconds': 1,
      });
      expect(endless['running'], isTrue);
      final stopped = await call('ssh_run_kill', {'run_id': endless['run_id']});
      expect(stopped['stopped'], isTrue);
      expect(stopped['running'], isFalse);

      // Typed into the interactive shell: echoed by the remote, tinted here.
      await call('terminal_wait', {
        'session_id': 's1',
        'idle_ms': 400,
        'timeout_seconds': 10,
      });
      final run = await call('terminal_run', {
        'session_id': 's1',
        'command': 'echo typed-\$((40+2))',
        'until': 'typed-42',
        'timeout_seconds': 10,
      });
      expect(run['matched'], isTrue);
      expect(run['output'], startsWith('echo typed-'));
      final lines = terminal.buffer.lines;
      final typed = [
        for (var i = 0; i < lines.length; i++)
          if (lines[i].getText().contains(r'echo typed-$((40+2))')) lines[i],
      ].last;
      expect(tinted(typed), r'echo typed-$((40+2))');
      expect(screen(), isNot(contains(startsWith('[MCP]'))));
    },
    skip: _target.isEmpty,
    timeout: const Timeout(Duration(seconds: 120)),
  );
}
