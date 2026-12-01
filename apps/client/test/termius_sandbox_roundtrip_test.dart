// Opt-in manual transport check. The Termius half runs in the official client,
// with just this run's synthetic address in a private Vault.
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/domain/models.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:uuid/uuid.dart';

import 'support/cloud_real_server.dart';

void main() {
  final exchange = Platform.environment['ATERMIUS_TERMIUS_TEST_EXCHANGE'];
  test(
    'a synthetic SSH host survives both Vault writes',
    () async {
      final dir = Directory(exchange!);
      final outbound = File('${dir.path}/outbound.json');
      final inbound = File('${dir.path}/inbound.json');
      expect(outbound.existsSync() || inbound.existsSync(), isFalse);
      FlutterSecureStorage.setMockInitialValues({});
      final server = await TestServer.start(encryptedDatabase: true);
      addTearDown(server.stop);
      final device = await party(
        await SodiumSumoInit.init(),
        server.baseUrl,
        username: 'fixture@example.test',
        bootstrap: server.bootstrapToken(),
      );
      final app = device.app;
      addTearDown(app.closeWorkspace);
      final id = const Uuid().v4();
      final address = 'at-test-${id.substring(0, 8)}.invalid';
      final host = HostRecord(
        id: id,
        name: address,
        address: address,
        port: 22,
        protocol: HostProtocol.ssh,
        username: 'fixture',
      );
      await app.saveHost(host);
      await app.synchronize();
      await idle(app);
      final saved = app.hosts.singleWhere((item) => item.id == id);
      expect(app.pendingCount, 0);
      await outbound.writeAsString(
        jsonEncode({'address': saved.address, 'port': saved.port}),
      );
      final deadline = DateTime.now().add(const Duration(minutes: 20));
      while (!inbound.existsSync() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      final actual = jsonDecode(await inbound.readAsString()) as Map;
      expect(actual['address'], saved.address);
      expect(actual['port'], 2222);
      await app.saveHostFromEditor(
        original: saved,
        edited: saved.copyWith(port: actual['port'] as int),
      );
      await app.synchronize();
      await idle(app);
      await app.reloadRecords();
      expect(app.hosts.singleWhere((item) => item.id == id).port, 2222);
      expect(app.pendingCount, 0);
    },
    skip: exchange == null || realServerBinary == null,
    timeout: const Timeout(Duration(minutes: 22)),
  );
}
