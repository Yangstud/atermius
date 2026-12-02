@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/mcp/app_mcp_workspace.dart';
import 'package:aterm_client/mcp/mcp_access_policy.dart';
import 'package:aterm_client/mcp/mcp_listener_io.dart' as listener;
import 'package:aterm_client/mcp/mcp_protocol.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support/cloud_real_server.dart';

void main() {
  test(
    'publish a synced host through MCP to a Termius Bridge HTTP fixture',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final server = await TestServer.start(encryptedDatabase: true);
      addTearDown(server.stop);
      final device = await party(
        await SodiumSumoInit.init(),
        server.baseUrl,
        username: 'bridge@example.test',
        bootstrap: server.bootstrapToken(),
      );
      final app = device.app;
      addTearDown(app.closeWorkspace);
      final host = testHost('outbound');
      await app.saveHost(host);
      await app.saveHost(testHost('hidden'));
      await app.synchronize();
      await idle(app);
      expect(app.pendingCount, 0);
      await app.reloadRecords();

      final protocol = McpProtocol(
        workspace: appMcpWorkspace(app),
        validateAccess: () => expect(app.workspaceLocked, isFalse),
        access: (id) =>
            id == host.id ? McpAccessMode.readOnly : McpAccessMode.denied,
      );
      addTearDown(protocol.close);
      const token = 'test-only-bridge-publisher-access-token';
      final mcp = await listener.start(
        port: 0,
        token: token,
        handler: protocol.handle,
      );
      addTearDown(mcp.close);
      final receiver = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => receiver.close(force: true));
      final bodies = <Map<String, dynamic>>[];
      receiver.listen((request) async {
        expect(request.method, 'POST');
        expect(
          request.uri.path,
          matches(RegExp(r'^/v1/host/atermius-[0-9a-f]{64}/$')),
        );
        expect(request.headers.value('Authorization'), isNull);
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>,
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write('{}');
        await request.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('termius-bridge-test-');
      addTearDown(() => dir.delete(recursive: true));
      final args = [
        '-B',
        '-m',
        'tools.termius_sync.publish',
        '--bridge-url',
        'http://127.0.0.1:${receiver.port}',
        '--state',
        '${dir.path}/receipts.db',
        '--termius-vault',
        'Team',
        '--atermius-vault',
        app.currentVaultId,
        '--mcp-url',
        mcp.endpoint.toString(),
      ];
      for (final action in ['created', 'already_created']) {
        final process = await Process.run(
          'python3',
          args,
          workingDirectory: '../..',
          environment: {'ATERMIUS_MCP_TOKEN': token},
        );
        expect(
          process.exitCode,
          0,
          reason: '${process.stderr} ${process.stdout}',
        );
        final report = jsonDecode(process.stdout as String) as List;
        expect(report.single['action'], action);
      }
      expect(bodies.single, {
        'vault': 'Team',
        'label': host.name,
        'address': host.address,
        'tags': [],
        'ssh': {
          'port': 22,
          'credentials': {'username': 'ops'},
        },
      });
    },
    skip: realServerBinary == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
