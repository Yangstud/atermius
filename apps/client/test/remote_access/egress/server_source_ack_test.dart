// Device-local Server source acknowledgements (design I35).
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/remote_access/egress/server_source_ack.dart';
import 'package:aterm_client/remote_access/egress/server_source_ack_native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('scope is per server space, account and device', () {
    final a = serverSourceAckScope(
      serverSpaceId: 's1',
      accountId: 'a1',
      deviceId: 'd1',
    );
    expect(a, hasLength(32));
    expect(
      a,
      isNot(
        serverSourceAckScope(
          serverSpaceId: 's1',
          accountId: 'a1',
          deviceId: 'd2',
        ),
      ),
    );
    expect(
      a,
      isNot(
        serverSourceAckScope(
          serverSpaceId: 's2',
          accountId: 'a1',
          deviceId: 'd1',
        ),
      ),
    );
  });

  test('acknowledge is per scope and host', () async {
    final store = ServerSourceAckStore.memory();
    expect(await store.isAcknowledged('s', 'h1'), isFalse);
    await store.acknowledge('s', 'h1');
    expect(await store.isAcknowledged('s', 'h1'), isTrue);
    expect(store.isAcknowledgedCached('s', 'h1'), isTrue);
    expect(await store.isAcknowledged('s', 'h2'), isFalse);
    expect(await store.isAcknowledged('other', 'h1'), isFalse);
  });

  test('seeding runs once per scope, at the first run only; later Server '
      'hosts and later Vaults need a prompt', () async {
    final store = ServerSourceAckStore.memory();
    expect(await store.seed('s', 'vault-1', ['h1', 'h2']), isTrue);
    expect(await store.isAcknowledged('s', 'h1'), isTrue);
    expect(await store.isAcknowledged('s', 'h2'), isTrue);
    // A second load with a newly synced Server host does not seed it.
    expect(await store.seed('s', 'vault-1', ['h1', 'h2', 'h3']), isFalse);
    expect(await store.isAcknowledged('s', 'h3'), isFalse);
    // A Vault loaded for the first time after the first run is not seeded:
    // its Server hosts may have been switched since (I35).
    expect(await store.seed('s', 'vault-2', ['h9']), isFalse);
    expect(await store.isAcknowledged('s', 'h9'), isFalse);
    // Another scope (account, server space or device) has its own first run.
    expect(await store.seed('other', 'vault-2', ['h9']), isTrue);
    expect(await store.isAcknowledged('other', 'h9'), isTrue);
  });

  test('a first run with an empty Vault is recorded all the same', () async {
    final store = ServerSourceAckStore.memory();
    expect(await store.seed('s', 'vault-1', const []), isTrue);
    // The first Server host that syncs in later is not acknowledged.
    expect(await store.seed('s', 'vault-1', ['h1']), isFalse);
    expect(await store.isAcknowledged('s', 'h1'), isFalse);
  });

  test(
    'the per-Vault list of earlier builds counts as the first run',
    () async {
      final backend = MemoryServerSourceAckBackend();
      await backend.update(
        (_) => {
          'v': 1,
          'scopes': {
            's': {
              'hosts': <String, Object?>{},
              'seeded': ['vault-1'],
            },
          },
        },
      );
      final store = ServerSourceAckStore(backend);
      expect(await store.seed('s', 'vault-2', ['h9']), isFalse);
      expect(await store.isAcknowledged('s', 'h9'), isFalse);
    },
  );

  group('file backend', () {
    late Directory directory;
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('source-ack-');
    });
    tearDown(() => directory.delete(recursive: true));

    test('shared across store instances (windows), private file', () async {
      final first = ServerSourceAckStore(
        FileServerSourceAckBackend(directory.path),
      );
      final second = ServerSourceAckStore(
        FileServerSourceAckBackend(directory.path),
      );
      await first.acknowledge('s', 'h1');
      expect(second.isAcknowledgedCached('s', 'h1'), isFalse);
      expect(await second.isAcknowledged('s', 'h1'), isTrue);
      final file = File('${directory.path}/$serverSourceAckFileName');
      final document = jsonDecode(await file.readAsString()) as Map;
      expect(document['v'], 1);
      expect(document['scopes']['s']['hosts'], {'h1': 'server'});
      if (!Platform.isWindows) {
        expect(file.statSync().mode & 0x3f, 0, reason: 'no group/other');
      }
    });

    test('the first run is shared by every window', () async {
      final first = ServerSourceAckStore(
        FileServerSourceAckBackend(directory.path),
      );
      final second = ServerSourceAckStore(
        FileServerSourceAckBackend(directory.path),
      );
      expect(await first.seed('s', 'vault-1', const []), isTrue);
      expect(await second.seed('s', 'vault-2', ['h1']), isFalse);
      expect(await second.isAcknowledged('s', 'h1'), isFalse);
      final file = File('${directory.path}/$serverSourceAckFileName');
      final document = jsonDecode(await file.readAsString()) as Map;
      expect(document['scopes']['s']['first_run']['vault'], 'vault-1');
    });

    test('concurrent writers keep every acknowledgement', () async {
      final stores = [
        for (var i = 0; i < 4; i++)
          ServerSourceAckStore(FileServerSourceAckBackend(directory.path)),
      ];
      await Future.wait([
        for (var i = 0; i < 20; i++) stores[i % 4].acknowledge('s', 'h$i'),
      ]);
      final reader = ServerSourceAckStore(
        FileServerSourceAckBackend(directory.path),
      );
      for (var i = 0; i < 20; i++) {
        expect(await reader.isAcknowledged('s', 'h$i'), isTrue, reason: 'h$i');
      }
    });

    test('a corrupt file reads as no acknowledgements', () async {
      await File('${directory.path}/$serverSourceAckFileName')
          .writeAsString('{not json');
      final store = ServerSourceAckStore(
        FileServerSourceAckBackend(directory.path),
      );
      expect(await store.isAcknowledged('s', 'h1'), isFalse);
      await store.acknowledge('s', 'h1');
      expect(await store.isAcknowledged('s', 'h1'), isTrue);
    });
  });

  test('decode ignores foreign formats', () {
    expect(decodeServerSourceAcks(null), isNull);
    expect(decodeServerSourceAcks('[]'), isNull);
    expect(decodeServerSourceAcks('{"v":2,"scopes":{}}'), isNull);
    expect(decodeServerSourceAcks('{"v":1,"scopes":{}}'), isNotNull);
  });
}
