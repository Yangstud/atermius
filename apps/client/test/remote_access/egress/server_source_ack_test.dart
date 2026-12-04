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

  test(
    'seeding runs once per vault; later Server hosts need a prompt',
    () async {
      final store = ServerSourceAckStore.memory();
      await store.seed('s', 'vault-1', ['h1', 'h2']);
      expect(await store.isAcknowledged('s', 'h1'), isTrue);
      expect(await store.isAcknowledged('s', 'h2'), isTrue);
      // A second load with a newly synced Server host does not seed it.
      await store.seed('s', 'vault-1', ['h1', 'h2', 'h3']);
      expect(await store.isAcknowledged('s', 'h3'), isFalse);
      // Another Vault seeds its own hosts once.
      await store.seed('s', 'vault-2', ['h9']);
      expect(await store.isAcknowledged('s', 'h9'), isTrue);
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
