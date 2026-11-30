import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/mcp/mcp_bind.dart';
import 'package:aterm_client/mcp/mcp_protocol.dart';
import 'package:aterm_client/mcp/mcp_shared_desktop.dart';
import 'package:aterm_client/mcp/mcp_shared_desktop_io.dart';
import 'package:flutter_test/flutter_test.dart';

const _token = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _nextToken = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

void main() {
  late Directory directory;
  late HttpClient client;
  final members = <SharedDesktopMcpListener>[];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('mcp-shared-test-');
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    for (final member in members.reversed) {
      await member.close();
    }
    members.clear();
    await directory.delete(recursive: true);
  });

  Future<SharedDesktopMcpListener> join(
    String id, {
    String scope = 'one',
    int Function()? focus,
  }) async {
    final listener = await joinDesktopMcp(
      directory: directory,
      port: 0,
      bind: const McpBind.loopback(),
      token: _token,
      scope: scope,
      interval: const Duration(milliseconds: 50),
      targets: (runId) => (sessions: {id}, ownsRun: runId == 'run-$id'),
      listSessions: (hostId) async => [
        if (hostId == null || hostId == 'host-$id')
          {'id': id, 'host_id': 'host-$id'},
      ],
      lastFocused: focus ?? () => 0,
      onChanged: () {},
      handler: (body, {headers = const {}}) async {
        final call = body as Map;
        final params = call['params'] as Map;
        final name = params['name'];
        final args = params['arguments'] as Map;
        final output = {
          'window': id,
          if (name == 'ui_snapshot')
            'items': [
              {'ref': 's1e2'},
            ],
          if (args['ref'] != null) 'received_ref': args['ref'],
        };
        return McpReply(200, {
          'id': call['id'],
          'result': {'structuredContent': output, 'isError': false},
        });
      },
    );
    members.add(listener);
    return listener;
  }

  Future<({int status, Map? output})> call(
    Uri endpoint,
    String name, {
    Map<String, Object?> arguments = const {},
    String token = _token,
  }) async {
    final request = await client.postUrl(endpoint);
    request.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
      ..set(HttpHeaders.acceptHeader, 'application/json, text/event-stream')
      ..contentType = ContentType.json;
    request.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {'name': name, 'arguments': arguments},
      }),
    );
    final response = await request.close();
    final body = await utf8.decoder.bind(response).join();
    final result = body.isEmpty ? null : (jsonDecode(body) as Map)['result'];
    return (
      status: response.statusCode,
      output: result is Map ? result['structuredContent'] as Map? : null,
    );
  }

  test(
    'one address routes session and run IDs, and pages the shared list',
    () async {
      final first = await join('a', focus: () => 1);
      final second = await join('b');
      expect(first.ownsEndpoint, isTrue);
      expect(second.ownsEndpoint, isFalse);
      expect(second.endpoint, first.endpoint);

      final request = await call(
        first.endpoint,
        'terminal_read',
        arguments: {'session_id': 'b'},
      );
      expect(request.output?['window'], 'b');
      final run = await call(
        first.endpoint,
        'ssh_run_output',
        arguments: {'run_id': 'run-b'},
      );
      expect(run.output?['window'], 'b');

      final listing = await call(
        first.endpoint,
        'sessions_list',
        arguments: {'offset': 1, 'limit': 1},
      );
      expect(listing.output, {
        'items': [
          {'id': 'b', 'host_id': 'host-b'},
        ],
        'total': 2,
      });
    },
  );

  test(
    'focus chooses the workspace and refs stay in the issuing window',
    () async {
      var focusA = 1, focusB = 2, focusC = 0;
      final first = await join('a', focus: () => focusA);
      await join('b', focus: () => focusB);
      await join('c', scope: 'two', focus: () => focusC);
      final endpoint = first.endpoint;

      final snapshot = await call(endpoint, 'ui_snapshot');
      expect(snapshot.output?['window'], 'b');
      final ref = (snapshot.output?['items'] as List).single['ref'] as String;
      expect(ref, matches(r'^s1e2@[0-9a-f]{16}$'));
      focusA = 3;
      final issued = await call(endpoint, 'ui_click', arguments: {'ref': ref});
      expect(issued.output?['window'], 'b');
      expect(issued.output?['received_ref'], 's1e2');

      focusC = 4;
      final rejected = await call(
        endpoint,
        'ui_click',
        arguments: {'ref': ref},
      );
      expect(rejected.status, 503);
      final sessions = await call(endpoint, 'sessions_list');
      expect(sessions.output, {
        'items': [
          {'id': 'c', 'host_id': 'host-c'},
        ],
        'total': 1,
      });
      focusB = 5;
      expect((await call(endpoint, 'ui_snapshot')).output?['window'], 'b');
    },
  );

  test('a window that does not answer is not taken for a missing session', () async {
    final first = await join('a');
    // Another window of the same workspace whose process hangs: its record
    // is fresh and its port accepts, but nothing ever answers.
    final record = directory
        .listSync()
        .whereType<File>()
        .firstWhere((file) => file.uri.pathSegments.last.startsWith('window-'));
    final self = jsonDecode(record.readAsStringSync()) as Map<String, dynamic>;
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final held = <Socket>[];
    silent.listen(held.add);
    addTearDown(() async {
      for (final socket in held) {
        socket.destroy();
      }
      await silent.close();
    });
    File('${directory.path}/window-00000000000000ff.json').writeAsStringSync(
      jsonEncode({
        ...self,
        'id': '00000000000000ff',
        'port': silent.port,
        'key': _nextToken,
      }),
    );

    // Not "no such session": it may be in the window that did not answer.
    final elsewhere = await call(
      first.endpoint,
      'terminal_read',
      arguments: {'session_id': 'somewhere-else'},
    );
    expect(elsewhere.status, 503);
    expect(elsewhere.output, isNull);
    // What this window has itself is still served.
    final own = await call(
      first.endpoint,
      'terminal_read',
      arguments: {'session_id': 'a'},
    );
    expect(own.status, 200);
    expect(own.output?['window'], 'a');
    final listing = await call(first.endpoint, 'sessions_list');
    expect(listing.output?['total'], 1);
  });

  test('a port saved elsewhere first is still moved to', () async {
    final first = await join('a');
    final previous = first.endpoint;
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    // The saved settings reach every window within a second, before the
    // listener was asked to move.
    first.rememberConfiguration(
      port: port,
      bind: const McpBind.loopback(),
      token: null,
    );
    expect(first.endpoint, previous);
    await first.reconfigure(port: port, bind: const McpBind.loopback());
    expect(first.endpoint.port, port);
    expect((await call(first.endpoint, 'workspace_status')).status, 200);
  });

  test('a second window moves the shared listener to a new port', () async {
    final first = await join('a');
    final second = await join('b');
    final previous = first.endpoint;
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    await second.reconfigure(port: port, bind: const McpBind.loopback());
    expect(first.endpoint.port, port);
    expect(second.endpoint, first.endpoint);
    expect(second.ownsEndpoint, isFalse);
    expect((await call(first.endpoint, 'workspace_status')).status, 200);
    await expectLater(
      call(previous, 'workspace_status'),
      throwsA(isA<SocketException>()),
    );
  });

  test(
    'a second window can rekey and takes over the same port after exit',
    () async {
      final first = await join('a');
      final second = await join('b');
      final endpoint = first.endpoint;

      await second.rekey(_nextToken);
      expect((await call(endpoint, 'workspace_status')).status, 401);
      expect(
        (await call(endpoint, 'workspace_status', token: _nextToken)).status,
        200,
      );

      await first.close();
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (!second.ownsEndpoint && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(second.ownsEndpoint, isTrue);
      expect(second.endpoint, endpoint);
      final response = await call(
        endpoint,
        'workspace_status',
        token: _nextToken,
      );
      expect(response.output?['window'], 'b');
    },
  );
}
