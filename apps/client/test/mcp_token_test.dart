import 'dart:convert';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_access_policy_store.dart';
import 'package:aterm_client/mcp/mcp_service.dart';
import 'package:aterm_client/mcp/mcp_token_store.dart';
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

/// Reads "none yet"; by the time this window saves its own token another
/// window has saved [winner].
class _RacingStore implements McpTokenStore {
  _RacingStore(this.winner);
  final String winner;

  @override
  Future<String?> read(String scope) async => null;
  @override
  Future<String> create(String token) async => winner;
  @override
  Future<void> write(String token) async {}
}

void main() {
  late MemoryMcpAccessPolicyStore policies;
  late MemoryMcpTokenStore tokens;
  final services = <McpService>[];

  setUp(() {
    policies = MemoryMcpAccessPolicyStore();
    tokens = MemoryMcpTokenStore();
  });

  tearDown(() async {
    for (final service in services) {
      await service.stop();
      service.dispose();
    }
    services.clear();
  });

  Future<McpService> loaded(String? Function() scope) async {
    final service = McpService(policyStore: policies, tokenStore: tokens)
      ..attach(_workspace(scope));
    services.add(service);
    await service.reloadPermissions();
    return service;
  }

  test('one saved token for the whole device, kept across stops, launches '
      'and workspaces', () async {
    var scope = 'local:one';
    final service = await loaded(() => scope);
    final first = service.token;
    expect(mcpTokenValid(first), isTrue);
    expect(service.tokenSaved, isTrue);
    expect(tokens.value, first);

    await service.start(port: 0);
    expect(_configured(service), 'Bearer $first');
    await service.stop();
    expect(service.token, first);
    await service.start(port: 0);
    expect(_configured(service), 'Bearer $first');
    await service.stop();

    // The next launch reads the same token.
    final again = await loaded(() => 'local:one');
    expect(again.token, first);

    // Another profile, another account, another Vault: still the same.
    for (final other in [
      'local:two',
      'cloud:https://a.example:space:alice:vault-1',
      'cloud:https://a.example:space:alice:vault-2',
      'cloud:https://b.example:space:bob:vault-9',
    ]) {
      scope = other;
      service.workspaceChanged();
      expect(service.token, isNull, reason: 'not shown while loading');
      await service.reloadPermissions();
      expect(service.token, first, reason: other);
      await service.start(port: 0);
      expect(_configured(service), 'Bearer $first', reason: other);
      await service.stop();
    }
    expect(tokens.writes, 1, reason: 'written once, never again');

    // Locked shows none.
    final locked = await loaded(() => null);
    expect(locked.token, isNull);
  });

  test('reset replaces the token for every workspace, also for the running '
      'listener', () async {
    var scope = 'local:one';
    final service = await loaded(() => scope);
    final first = service.token!;
    await service.start(port: 0);
    final port = service.endpoint!.port;

    await service.resetToken();
    final second = service.token!;
    expect(second, isNot(first));
    expect(tokens.value, second);
    expect(service.running, isTrue);
    expect(service.endpoint!.port, port);
    expect(_configured(service), 'Bearer $second');

    // The other workspaces of this device get the new token too.
    scope = 'cloud:https://a.example:space:alice:vault-1';
    service.workspaceChanged();
    await service.reloadPermissions();
    expect(service.token, second);
    final relaunched = await loaded(() => 'local:two');
    expect(relaunched.token, second);
  });

  test('an unreadable store never overwrites the saved token', () async {
    tokens.value = 'S' * 43;
    tokens.readError = StateError('disk error');
    final service = await loaded(() => 'local:one');
    final temporary = service.token;
    expect(mcpTokenValid(temporary), isTrue);
    expect(temporary, isNot('S' * 43));
    expect(service.tokenSaved, isFalse);
    expect(tokens.value, 'S' * 43);
    expect(tokens.writes, 0);
    // MCP still works for this run.
    await service.start(port: 0);
    expect(_configured(service), 'Bearer ${service.token}');
    await service.stop();

    // Once it can be read again, the saved token is back.
    tokens.readError = null;
    await service.reloadPermissions();
    expect(service.token, 'S' * 43);
    expect(service.tokenSaved, isTrue);
    expect(tokens.writes, 0);
  });

  test('a store that turns unreadable keeps the token of this run', () async {
    var scope = 'local:one';
    final service = await loaded(() => scope);
    final first = service.token;
    tokens.readError = StateError('disk error');
    scope = 'local:two';
    service.workspaceChanged();
    await service.reloadPermissions();
    expect(service.token, first, reason: 'no new token in the middle of a run');
    expect(service.tokenSaved, isTrue);
    expect(tokens.value, first);
    expect(tokens.writes, 1);
  });

  test('a malformed stored value is replaced', () async {
    tokens.value = 'short';
    final service = await loaded(() => 'local:one');
    expect(mcpTokenValid(service.token), isTrue);
    expect(tokens.value, service.token);
  });

  test('a token another window saved first is the one used', () async {
    final racing = _RacingStore('W' * 43);
    final service = McpService(policyStore: policies, tokenStore: racing)
      ..attach(_workspace(() => 'local:one'));
    services.add(service);
    await service.reloadPermissions();
    expect(service.token, 'W' * 43);
    expect(service.tokenSaved, isTrue);
  });

  test('a reset that cannot be saved keeps the saved token', () async {
    final service = await loaded(() => 'local:one');
    final first = service.token;
    tokens.writeError = StateError('disk full');
    await expectLater(service.resetToken(), throwsStateError);
    expect(service.token, first);
    expect(tokens.value, first);
  });

  test(
    'without a usable store a reset still changes this run\'s token',
    () async {
      tokens.writeError = StateError('read-only disk');
      var scope = 'local:one';
      final service = await loaded(() => scope);
      final first = service.token;
      expect(service.tokenSaved, isFalse);
      await service.resetToken();
      final second = service.token;
      expect(second, allOf(isNotNull, isNot(first)));
      expect(service.tokenSaved, isFalse);
      // Even unsaved, it is one token for every workspace of this run.
      scope = 'local:two';
      service.workspaceChanged();
      await service.reloadPermissions();
      expect(service.token, second);
    },
  );

  test('resume listens again only for the same workspace', () async {
    var scope = 'local:one';
    final service = await loaded(() => scope);
    await service.start(port: 0);
    final port = service.endpoint!.port;
    final auth = _configured(service);

    await service.stop();
    await service.resume();
    expect(service.running, isTrue);
    expect(service.endpoint!.port, port);
    expect(_configured(service), auth);

    await service.stop();
    scope = 'local:two';
    service.workspaceChanged();
    await service.reloadPermissions();
    await service.resume();
    expect(service.running, isFalse);
  });
}
