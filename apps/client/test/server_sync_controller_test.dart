import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/platform/server_hosted.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

const _room = '11111111-1111-4111-8111-111111111111';
const _host = HostRecord(
  id: 'host',
  name: 'Shared shell',
  address: 'server.test',
);
const _ticket = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

class _Server {
  _Server(this.server) {
    server.listen((request) async {
      requests.add('${request.method} ${request.uri.path}');
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((message) {
          if (message == _ticket) {
            sockets.add(socket);
            socket.add(
              jsonEncode({
                'type': 'snapshot',
                'sequence': sequence,
                'columns': 80,
                'rows': 24,
                'data': base64Encode(utf8.encode(history)),
              }),
            );
          } else {
            final frame = jsonDecode(message as String) as Map;
            if (frame['type'] == 'input') {
              final text = utf8.decode(base64Decode(frame['data'] as String));
              history += text;
              sequence++;
              for (final peer in sockets.toList()) {
                peer.add(
                  jsonEncode({
                    'type': 'output',
                    'sequence': sequence,
                    'data': frame['data'],
                  }),
                );
              }
            }
          }
        }, onDone: () => sockets.remove(socket));
        return;
      }
      request.response.headers.contentType = ContentType.json;
      if (request.method == 'DELETE') {
        running = false;
        for (final socket in sockets.toList()) {
          socket.add('{"type":"ended"}');
        }
        request.response.write('{"ended":true}');
      } else if (request.uri.path.endsWith('/ticket')) {
        request.response.write(jsonEncode({'ticket': _ticket}));
      } else {
        request.response.write(
          jsonEncode({
            'sessions': [
              if (running)
                {
                  'session_id': _room,
                  'host_id': _host.id,
                  'host_name': _host.name,
                  'window_name': 'Shared shell',
                  'state': 'running',
                  'attached_devices': sockets.length,
                },
            ],
          }),
        );
      }
      await request.response.close();
    });
  }

  final HttpServer server;
  final requests = <String>[];
  final sockets = <WebSocket>{};
  var sequence = 0;
  var history = 'shared shell\r\n';
  var running = true;

  Future<void> close() async {
    for (final socket in sockets.toList()) {
      await socket.close();
    }
    await server.close(force: true);
  }
}

Future<void> _until(bool Function() check) async {
  final end = DateTime.now().add(const Duration(seconds: 3));
  while (!check()) {
    if (DateTime.now().isAfter(end))
      fail('Server Sync output was not delivered.');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Web views reuse the server SSH session and only explicit End SSH stops it',
    () async {
      final previousHttp = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousHttp);
      debugServerHostedOverride = true;
      addTearDown(() => debugServerHostedOverride = null);
      final server = _Server(await HttpServer.bind('127.0.0.1', 0));
      addTearDown(server.close);
      final sodium = await SodiumSumoInit.init();
      Future<AppController> client() async {
        final database = ClientDatabase.forTesting(NativeDatabase.memory());
        final app =
            AppController(
                sodium: sodium,
                database: database,
                secureStore: ClientSecureStore(),
              )
              ..stage = ClientStage.workspace
              ..api = (ApiClient(
                baseUrl: 'http://127.0.0.1:${server.server.port}',
              )..accessToken = 'test')
              ..session = const AuthSession(
                accountId: 'account',
                deviceId: 'device',
                accessToken: 'test',
                refreshToken: 'refresh',
                expiresIn: 600,
                vaults: [],
              )
              ..instance = const InstanceInfo(
                instanceId: 'instance',
                serverSpaceId: 'space',
                generation: '1',
                protocolVersion: 1,
                setupRequired: false,
                capabilities: ['cloud_ssh'],
              )
              ..activeVault = const VaultDescriptor(
                id: 'vault',
                role: 'owner',
                activeKeyEpoch: '1',
                membershipVersion: '1',
              );
        app.hosts.add(_host);
        addTearDown(() async {
          await app.disconnectAllTerminalTabs();
          app.dispose();
          await database.close();
        });
        return app;
      }

      final first = await client();
      final second = await client();
      await first.openTerminalTab(_host);
      await second.openTerminalTab(_host);
      final a = first.activeTerminalTab!;
      final b = second.activeTerminalTab!;
      expect(a.cloudSession?.id, _room);
      expect(b.cloudSession?.id, _room);
      expect(a.id, isNot(b.id));
      first.sendTerminalInputFor(a.id, 'from first\r\n');
      await _until(() => b.terminal.buffer.getText().contains('from first'));
      second.sendTerminalInputFor(b.id, 'from second\r\n');
      await _until(() => a.terminal.buffer.getText().contains('from second'));
      await first.closeTerminalTab(a.id);
      expect(server.running, isTrue);
      expect(server.requests.where((r) => r.startsWith('DELETE')), isEmpty);
      second.sendTerminalInputFor(b.id, 'after closing first\r\n');
      await _until(
        () => b.terminal.buffer.getText().contains('after closing first'),
      );
      await first.openServerSyncTab(_host, resumeSessionId: _room);
      final rejoined = first.activeTerminalTab!;
      await _until(
        () =>
            rejoined.terminal.buffer.getText().contains('after closing first'),
      );
      expect(
        server.requests.where(
          (r) => r == 'POST /api/v1/vaults/vault/cloud-ssh',
        ),
        isEmpty,
      );
      await second.endCloudSshTab(b.id);
      await _until(() => rejoined.cloudEnded);
      expect(server.running, isFalse);
      expect(
        server.requests.where((r) => r.startsWith('DELETE')),
        hasLength(1),
      );
    },
  );
}
