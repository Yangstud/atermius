import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_access_policy_store.dart';
import 'package:aterm_client/mcp/mcp_service.dart';
import 'package:aterm_client/mcp/mcp_token_store.dart';
import 'package:aterm_client/mcp/mcp_token_store_io.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:flutter_test/flutter_test.dart';

McpWorkspace _workspace(String? Function() scope) => McpWorkspace(
  scope: scope,
  describe: () => {'mode': 'fixture'},
  hosts: () => const <HostRecord>[],
  sessions: () => const <McpSession>[],
  connect: (_) async {},
  openConsole: () async {},
);

String _configured(McpService service) =>
    ((jsonDecode(service.connectionConfiguration()) as Map)['mcpServers']
            as Map)['atermius']['headers']['Authorization']
        as String;

/// The per-workspace entries of the earlier protected storage.
class _Legacy {
  final entries = <String, String>{};
  final reads = <String>[];
  Object? error;
  Duration delay = Duration.zero;

  Future<String?> read(String scope) async {
    reads.add(scope);
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    if (error case final error?) throw error;
    return entries[scope];
  }
}

void main() {
  late Directory directory;
  final services = <McpService>[];

  File tokenFile() => File('${directory.path}/$mcpTokenFileName');
  FileMcpTokenStore store({_Legacy? legacy}) => FileMcpTokenStore(
    directory: () async => directory,
    legacy: legacy?.read,
    legacyTimeout: const Duration(milliseconds: 200),
  );
  String? saved() {
    if (!tokenFile().existsSync()) return null;
    final decoded = jsonDecode(tokenFile().readAsStringSync()) as Map;
    expect(decoded.keys, unorderedEquals(['v', 'token']));
    expect(decoded['v'], 1);
    return decoded['token'] as String;
  }

  Future<McpService> launched(
    String? Function() scope, {
    McpTokenStore? tokens,
  }) async {
    final service = McpService(
      policyStore: MemoryMcpAccessPolicyStore(),
      tokenStore: tokens ?? store(),
    )..attach(_workspace(scope));
    services.add(service);
    await service.reloadPermissions();
    return service;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('mcp-token-');
  });

  tearDown(() async {
    for (final service in services) {
      await service.stop();
      service.dispose();
    }
    services.clear();
    await directory.delete(recursive: true);
  });

  test(
    'one token in its own file for every workspace and every launch',
    () async {
      var scope = 'local:one';
      final service = await launched(() => scope);
      final token = service.token!;
      expect(mcpTokenValid(token), isTrue);
      expect(service.tokenSaved, isTrue);
      expect(saved(), token);

      // Switching profile, account or Vault shows the same token.
      for (final other in [
        'local:two',
        'cloud:https://a.example:team:alice:vault-1',
        'cloud:https://a.example:team:alice:vault-2',
      ]) {
        scope = other;
        service.workspaceChanged();
        await service.reloadPermissions();
        expect(service.token, token, reason: other);
      }

      // Closing and starting Atermius again, in any workspace.
      for (final next in ['local:one', 'cloud:https://b.example:x:bob:v']) {
        final again = await launched(() => next);
        expect(again.token, token, reason: next);
        await again.start(port: 0);
        expect(_configured(again), 'Bearer $token');
        await again.stop();
      }
      expect(saved(), token);
      // Nothing but the token file and its lock is left behind.
      expect(
        directory.listSync().map((entry) => entry.path.split('/').last).toSet(),
        {mcpTokenFileName, 'mcp-token-v1.lock'},
      );
    },
  );

  test('the file is readable by its owner only', () async {
    await store().write('A' * 43);
    final mode = tokenFile().statSync().mode & 0x1ff;
    expect(mode.toRadixString(8), '600');
  }, testOn: 'linux || mac-os');

  test(
    'reset changes it for all workspaces and re-keys a running listener',
    () async {
      var scope = 'local:one';
      final service = await launched(() => scope);
      final first = service.token!;
      await service.start(port: 0);
      final port = service.endpoint!.port;

      await service.resetToken();
      final second = service.token!;
      expect(second, isNot(first));
      expect(saved(), second);
      expect(service.running, isTrue);
      expect(service.endpoint!.port, port);
      expect(_configured(service), 'Bearer $second');

      scope = 'local:two';
      service.workspaceChanged();
      await service.reloadPermissions();
      expect(service.token, second);
      expect((await launched(() => 'cloud:a:b:c:d')).token, second);
      expect(saved(), second);
    },
  );

  test(
    'the token an earlier version saved for the workspace is kept',
    () async {
      final legacy = _Legacy()
        ..entries['local:one'] = 'L' * 43
        ..entries['local:two'] = 'M' * 43;
      final tokens = store(legacy: legacy);

      // The workspace unlocked first decides: its client keeps working.
      final service = await launched(() => 'local:one', tokens: tokens);
      expect(service.token, 'L' * 43);
      expect(service.tokenSaved, isTrue);
      expect(saved(), 'L' * 43);
      expect(legacy.reads, ['local:one']);

      // From then on the file counts; the old entries are not consulted and
      // were never written or removed.
      final other = await launched(() => 'local:two', tokens: tokens);
      expect(other.token, 'L' * 43);
      expect(legacy.reads, ['local:one']);
      expect(legacy.entries, {'local:one': 'L' * 43, 'local:two': 'M' * 43});
    },
  );

  test(
    'nothing usable in the earlier storage: a new token, saved once',
    () async {
      for (final prepare in <void Function(_Legacy)>[
        (legacy) {},
        (legacy) => legacy.entries['local:one'] = 'not a token',
        (legacy) => legacy.error = StateError('no keyring'),
        (legacy) => legacy
          ..entries['local:one'] = 'L' * 43
          ..delay = const Duration(seconds: 2),
      ]) {
        if (tokenFile().existsSync()) tokenFile().deleteSync();
        final legacy = _Legacy();
        prepare(legacy);
        final service = await launched(
          () => 'local:one',
          tokens: store(legacy: legacy),
        );
        final token = service.token;
        expect(mcpTokenValid(token), isTrue);
        expect(token, isNot('L' * 43));
        expect(service.tokenSaved, isTrue);
        expect(saved(), token);
        expect((await launched(() => 'local:one')).token, token);
      }
    },
  );

  test('a malformed file gets a new token once, which then stays', () async {
    for (final content in [
      '',
      '{"v":1,"token":"AAAA',
      '{"v":2,"token":"${'A' * 43}"}',
      '{"v":1,"token":"too short"}',
      '[]',
      'x' * 5000,
    ]) {
      tokenFile().writeAsStringSync(content);
      // A token from the earlier storage is only for a missing file.
      final legacy = _Legacy()..entries['local:one'] = 'L' * 43;
      final service = await launched(
        () => 'local:one',
        tokens: store(legacy: legacy),
      );
      final token = service.token;
      expect(mcpTokenValid(token), isTrue, reason: content);
      expect(token, isNot('L' * 43));
      expect(saved(), token, reason: content);
      for (var launch = 0; launch < 3; launch++) {
        expect((await launched(() => 'local:two')).token, token);
      }
      expect(saved(), token);
    }
  });

  test('a file that cannot be read is never overwritten', () async {
    // Something that is there but is not a readable file.
    Directory(tokenFile().path).createSync();
    File('${tokenFile().path}/keep').writeAsStringSync('precious');
    final tokens = store(legacy: _Legacy()..entries['local:one'] = 'L' * 43);

    await expectLater(
      tokens.read('local:one'),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      tokens.create('A' * 43),
      throwsA(isA<FileSystemException>()),
    );

    final service = await launched(() => 'local:one', tokens: tokens);
    expect(mcpTokenValid(service.token), isTrue, reason: 'MCP still works');
    expect(service.tokenSaved, isFalse);
    expect(File('${tokenFile().path}/keep').readAsStringSync(), 'precious');
    expect(FileSystemEntity.isDirectorySync(tokenFile().path), isTrue);
  });

  test('create never replaces a token that is already saved', () async {
    final tokens = store();
    expect(await tokens.create('A' * 43), 'A' * 43);
    expect(await tokens.create('B' * 43), 'A' * 43);
    expect(await store().create('C' * 43), 'A' * 43);
    expect(saved(), 'A' * 43);
    await expectLater(tokens.write('short'), throwsArgumentError);
    expect(saved(), 'A' * 43);
  });

  test('interleaved writers always leave one valid token', () async {
    final written = <String>[];
    final stores = [store(), store(), store()];
    final work = <Future<void>>[];
    final seen = <String?>[];
    for (var round = 0; round < 12; round++) {
      for (final (index, tokens) in stores.indexed) {
        final token = String.fromCharCode(0x41 + index) * 42 + '${round % 10}';
        written.add(token);
        work
          ..add(tokens.write(token))
          ..add(tokens.read('local:one').then(seen.add))
          ..add(tokens.create('z' * 43).then(seen.add));
      }
    }
    await Future.wait(work);
    // Every reader saw a whole token (or none yet), never half of one.
    for (final token in seen) {
      expect(token == null || mcpTokenValid(token), isTrue, reason: '$token');
    }
    final last = saved();
    expect(written, contains(last));
    expect(await store().read('local:one'), last);
    // No temporary files or directories are left behind.
    expect(
      directory.listSync().map((entry) => entry.path.split('/').last).toSet(),
      {mcpTokenFileName, 'mcp-token-v1.lock'},
    );
  });

  test('the key of the earlier storage is a hash of the scope', () {
    final key = LegacySecureMcpTokens.keyFor('local:one');
    expect(key, startsWith('atermius.mcp-token.v1.'));
    expect(key, isNot(contains('local:one')));
    expect(key.length, 'atermius.mcp-token.v1.'.length + 64);
    expect(() => LegacySecureMcpTokens.keyFor(''), throwsArgumentError);
  });
}
