// AppController.openTerminalTab as the single dispatch by Connection Source
// (design §13.3, §7.9a; I27, I28, I30, I35): Local, Server (Server Sync /
// relay, acknowledgement), a remote client (egress) and unavailable sources.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/domain/connection_source.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/app_mcp_workspace.dart';
import 'package:aterm_client/platform/server_hosted.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/egress/egress_tcp_handler.dart';
import 'package:aterm_client/remote_access/egress/server_source_ack.dart';
import 'package:aterm_client/remote_access/egress/source_router.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/sync/sync_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import '../../support/l10n_fixture.dart';
import 'support/egress_fakes.dart';

const _vaultId = '11111111-1111-4111-8111-111111111111';
const _office = '22222222-2222-4222-8222-222222222222';
const _space = '33333333-3333-4333-8333-333333333333';
const _account = '44444444-4444-4444-8444-444444444444';
const _vault = VaultDescriptor(
  id: _vaultId,
  role: 'owner',
  activeKeyEpoch: '1',
  membershipVersion: '1',
);
const _allCapabilities = [
  'relay',
  'cloud_ssh',
  RemoteAccessProtocol.capability,
  RemoteAccessProtocol.serverDesktopGatewayCapability,
];

HostRecord _host(
  String id, {
  HostProtocol protocol = HostProtocol.ssh,
  HostConnectionSource? source,
  String address = 'alpha.example.test',
  int? port,
}) {
  final host = HostRecord(
    id: id,
    name: 'Host $id',
    address: address,
    port: port ?? protocol.defaultPort,
    protocol: protocol,
    username: protocol == HostProtocol.ssh ? 'tester' : '',
    credentialId: protocol == HostProtocol.ssh ? 'cred' : null,
  );
  return source == null ? host : HostConnectionSource.write(host, source);
}

class _Rig {
  _Rig._(this.app, this.database, this.requester, this.acks, this.identity);

  final AppController app;
  final ClientDatabase database;
  final FakeSourceRequester requester;
  final ServerSourceAckStore acks;
  final DeviceIdentity identity;
  final sshAttempts = <(String address, Completer<SshConnection>)>[];
  final telnetDials = <String>[];
  int confirms = 0;

  String get scope => serverSourceAckScope(
    serverSpaceId: _space,
    accountId: _account,
    deviceId: identity.deviceId,
  );

  static Future<_Rig> create({
    List<String> capabilities = _allCapabilities,
    bool sshTestConnector = true,
    Future<List<Map<String, dynamic>>> Function(SyncRepository repository)?
    loadRecords,
  }) async {
    final sodium = await SodiumSumoInit.init();
    final database = ClientDatabase.forTesting(NativeDatabase.memory());
    final identity = DeviceIdentity.create(sodium);
    final requester = FakeSourceRequester();
    final acks = ServerSourceAckStore.memory();
    final api = ApiClient(baseUrl: 'https://server.test');
    late final _Rig rig;
    final app =
        AppController(
            sodium: sodium,
            database: database,
            secureStore: ClientSecureStore(),
            repositoryForTesting: SyncRepository(
              api: api,
              database: database,
              crypto: VaultCrypto(sodium),
              identity: identity,
              serverSpaceId: _space,
              instanceId: '55555555-5555-4555-8555-555555555555',
              vaultId: _vaultId,
              keyEpoch: '1',
              membershipVersion: '1',
              serverGeneration: '66666666-6666-4666-8666-666666666666',
              vaultKey: Uint8List(32),
            ),
            remoteEgressRequesterForTesting: requester,
            serverSourceAckStoreForTesting: acks,
            loadRecordsForTesting: loadRecords,
            sshConnectorWithCancellationForTesting: !sshTestConnector
                ? null
                : ({
                    required host,
                    required credential,
                    required verifyHostKey,
                    required jumpHops,
                    required cancellation,
                    required onUserInfoRequest,
                  }) {
                    final result = Completer<SshConnection>();
                    rig.sshAttempts.add((host.address, result));
                    return result.future;
                  },
          )
          ..api = api
          ..session = AuthSession(
            accountId: _account,
            accessToken: 'test',
            expiresIn: 3600,
            refreshToken: 'test',
            deviceId: identity.deviceId,
            vaults: const [_vault],
          )
          ..identity = identity
          ..stage = ClientStage.workspace
          ..page = WorkspacePage.hosts
          ..activeVault = _vault
          ..instance = InstanceInfo(
            instanceId: '55555555-5555-4555-8555-555555555555',
            serverSpaceId: _space,
            generation: '1',
            protocolVersion: 1,
            setupRequired: false,
            capabilities: capabilities,
          )
          ..credentials.add(
            const CredentialRecord(
              id: 'cred',
              name: 'Credential',
              username: 'tester',
              secret: 'ephemeral-test-secret',
            ),
          );
    app.vaults.add(_vault);
    app.telnetConnectorForTesting = (address, port) async {
      rig.telnetDials.add(address);
      throw const SocketException('test: no telnet');
    };
    rig = _Rig._(app, database, requester, acks, identity);
    return rig;
  }

  void addOffice({
    bool online = true,
    bool remoteAccessEnabled = true,
    bool locked = false,
  }) {
    requester.fakeDirectory.views[_office] = deviceView(
      _office,
      online: online,
      remoteAccessEnabled: remoteAccessEnabled,
      locked: locked,
    );
  }

  /// Opens [host] (saved first). Returns when the open finished or reached
  /// the SSH test connector (whose attempt stays pending); errors of the
  /// attempt are swallowed (the tab shows them).
  Future<void> open(
    HostRecord host, {
    bool userStarted = true,
    HostConnectionSource? sourceOverride,
  }) {
    if (!app.hosts.any((saved) => saved.id == host.id)) app.hosts.add(host);
    return settle(
      () => app.openTerminalTab(
        host,
        userStarted: userStarted,
        sourceOverride: sourceOverride,
      ),
    );
  }

  Future<void> settle(Future<void> Function() action) async {
    final before = sshAttempts.length;
    var finished = false;
    final running = action()
        .catchError((Object _) {})
        .whenComplete(() => finished = true);
    while (!finished && sshAttempts.length == before) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    unawaited(running);
  }

  List<TerminalTabSession> get tabs => app.terminalTabs;

  Future<void> dispose() async {
    for (final (_, attempt) in sshAttempts) {
      if (!attempt.isCompleted) {
        attempt.completeError(const SshConnectCancelledException());
      }
    }
    await app.disconnectAllTerminalTabs().catchError((Object _) {});
    app.dispose();
    await database.close();
  }
}

void main() {
  useAppLocaleFixture('en');
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Rig rig;
  tearDown(() async {
    debugServerHostedOverride = null;
    await rig.dispose();
  });

  group('Local', () {
    test('unset and Local SSH connect on this device', () async {
      rig = await _Rig.create();
      await rig.open(_host('a'));
      await rig.open(_host('b', source: HostConnectionSource.local));
      expect(rig.sshAttempts.map((a) => a.$1), [
        'alpha.example.test',
        'alpha.example.test',
      ]);
      expect(rig.requester.opens, isEmpty);
      expect(rig.tabs.every((tab) => tab.cloudVaultId == null), isTrue);
      expect(rig.tabs.every((tab) => tab.remoteDeviceId == null), isTrue);
    });

    test('device:self connects locally without Remote Access (I28)', () async {
      rig = await _Rig.create(capabilities: const ['relay']);
      await rig.open(
        _host(
          'self',
          source: HostConnectionSource.device(rig.identity.deviceId),
        ),
      );
      expect(rig.sshAttempts, hasLength(1));
      expect(rig.requester.opens, isEmpty);
      expect(rig.tabs.single.sourceErrorCode, isNull);
      expect(rig.tabs.single.remoteDeviceId, isNull);
    });
  });

  group('Server', () {
    test(
      'native Server SSH uses Server Sync from the UI and from MCP',
      () async {
        rig = await _Rig.create();
        final host = _host('srv', source: HostConnectionSource.server);
        await rig.acks.acknowledge(rig.scope, host.id);
        await rig.open(host);
        expect(rig.tabs, hasLength(1));
        expect(rig.tabs.single.cloudVaultId, _vaultId, reason: 'Server Sync');
        // MCP opens with userStarted: false through the same dispatch.
        rig.app.hosts.add(host);
        await appMcpWorkspace(rig.app).connect(host).catchError((Object _) {});
        expect(rig.tabs, hasLength(2));
        expect(rig.tabs.last.cloudVaultId, _vaultId);
        expect(rig.sshAttempts, isEmpty, reason: 'never a local connection');
        expect(rig.requester.opens, isEmpty);
      },
    );

    test('the Files page never gets Server Sync (SFTP/SCP: relay)', () async {
      rig = await _Rig.create();
      final host = _host('srv', source: HostConnectionSource.server);
      await rig.acks.acknowledge(rig.scope, host.id);
      rig.app.hosts.add(host);
      await rig.settle(() => rig.app.openTerminalTabForFiles(host));
      expect(rig.tabs.single.cloudVaultId, isNull);
      expect(rig.tabs.single.sourceErrorCode, isNull);
      expect(rig.sshAttempts, hasLength(1));
    });

    test('Server SSH without Server Sync goes over the relay', () async {
      rig = await _Rig.create(capabilities: const ['relay']);
      final host = _host('srv', source: HostConnectionSource.server);
      await rig.acks.acknowledge(rig.scope, host.id);
      await rig.open(host);
      expect(rig.tabs.single.cloudVaultId, isNull);
      expect(rig.tabs.single.sourceErrorCode, isNull);
      expect(rig.tabs.single.sourceRoute, RemoteSourceRoute.server);
      expect(
        rig.app.remoteSessionReporter.viaOf!(rig.tabs.single.id),
        RemoteSessionVia.server,
      );
      // The test connector stands in for SshService(useRelay: true).
      expect(rig.sshAttempts, hasLength(1));
    });

    test('a Server source the server lacks fails without a fallback', () async {
      rig = await _Rig.create(capabilities: const []);
      final host = _host(
        'tel',
        protocol: HostProtocol.telnet,
        source: HostConnectionSource.server,
      );
      await rig.acks.acknowledge(rig.scope, host.id);
      await rig.open(host);
      expect(
        rig.tabs.single.sourceErrorCode,
        RemoteSourceError.serverUnavailable,
      );
      expect(rig.telnetDials, isEmpty);
      expect(rig.sshAttempts, isEmpty);
    });

    test('unacknowledged: asks once, null callback → '
        'SERVER_SOURCE_UNCONFIRMED, MCP never asks', () async {
      rig = await _Rig.create();
      final host = _host('srv', source: HostConnectionSource.server);
      // No callback installed.
      await rig.open(host);
      final failed = rig.tabs.single;
      expect(failed.sourceErrorCode, RemoteErrorCode.serverSourceUnconfirmed);
      expect(failed.cloudVaultId, isNull);
      expect(failed.connectProgress.error, contains(host.name));
      expect(rig.sshAttempts, isEmpty);

      // Installed: two concurrent connects share one dialog.
      final answer = Completer<bool>();
      rig.app.askServerSourceConfirm = (asked) {
        rig.confirms++;
        expect(asked.id, host.id);
        return answer.future;
      };
      final first = rig.open(host);
      final second = rig.open(host);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.confirms, 1);
      answer.complete(true);
      await Future.wait([first, second]);
      expect(rig.confirms, 1);
      expect(
        rig.tabs.where((tab) => tab.cloudVaultId == _vaultId),
        hasLength(2),
      );
      expect(await rig.app.isServerSourceAcknowledged(host), isTrue);
      // Acknowledged now: no further dialog.
      await rig.open(host);
      expect(rig.confirms, 1);

      // MCP (not user-started) never prompts.
      final other = _host('srv2', source: HostConnectionSource.server);
      await rig.open(other, userStarted: false);
      expect(rig.confirms, 1);
      expect(
        rig.tabs.last.sourceErrorCode,
        RemoteErrorCode.serverSourceUnconfirmed,
      );
      expect(rig.sshAttempts, isEmpty);
    });

    test('declining opens nothing', () async {
      rig = await _Rig.create();
      rig.app.askServerSourceConfirm = (_) async => false;
      await rig.open(_host('srv', source: HostConnectionSource.server));
      expect(rig.tabs, isEmpty);
      expect(rig.sshAttempts, isEmpty);
    });

    test('seeded Server hosts connect without a prompt', () async {
      rig = await _Rig.create();
      final host = _host('seeded', source: HostConnectionSource.server);
      await rig.acks.seed(rig.scope, _vaultId, [host.id]);
      rig.app.askServerSourceConfirm = (_) async {
        rig.confirms++;
        return false;
      };
      await rig.open(host);
      expect(rig.confirms, 0);
      expect(rig.tabs.single.cloudVaultId, _vaultId);
    });

    test(
      'retrying an unconfirmed tab asks, then connects in that tab',
      () async {
        rig = await _Rig.create(capabilities: const ['relay']);
        final host = _host('srv', source: HostConnectionSource.server);
        await rig.open(host, userStarted: false);
        final tab = rig.tabs.single;
        expect(tab.sourceErrorCode, RemoteErrorCode.serverSourceUnconfirmed);
        rig.app.askServerSourceConfirm = (_) async {
          rig.confirms++;
          return true;
        };
        await rig.settle(() => rig.app.retryTerminalConnect(tab.id));
        expect(rig.confirms, 1);
        expect(rig.tabs.single, same(tab));
        expect(tab.sourceErrorCode, isNull);
        expect(rig.sshAttempts, hasLength(1));
      },
    );

    test('only the first run seeds: a host switched to Server later, in '
        'a Vault first loaded afterwards, asks (I35)', () async {
      const shared = VaultDescriptor(
        id: '77777777-7777-4777-8777-777777777777',
        role: 'member',
        activeKeyEpoch: '1',
        membershipVersion: '1',
      );
      final before = _host('before', source: HostConnectionSource.server);
      final later = _host('later', source: HostConnectionSource.server);
      final rows = <String, List<HostRecord>>{
        _vaultId: [before],
        shared.id: [],
      };
      late _Rig created;
      created = await _Rig.create(
        loadRecords: (_) async => [
          const CredentialRecord(
            id: 'cred',
            name: 'Credential',
            username: 'tester',
            secret: 'ephemeral-test-secret',
          ).toJson(),
          for (final host in rows[created.app.activeVault!.id]!)
            {...host.toJson(), '_record_id': host.id},
        ],
      );
      rig = created;
      rig.app.vaults.add(shared);
      // The upgrade: this version first runs with the personal Vault.
      await rig.app.reloadRecords();
      expect(await rig.app.isServerSourceAcknowledged(before), isTrue);
      // A Vault member switches a host of the shared Vault to Server after
      // that; this device loads the shared Vault for the first time later.
      rows[shared.id] = [later];
      rig.app.activeVault = shared;
      await rig.app.reloadRecords();
      expect(rig.app.hosts.map((host) => host.id), ['later']);
      expect(await rig.app.isServerSourceAcknowledged(later), isFalse);
      rig.app.askServerSourceConfirm = (asked) async {
        rig.confirms++;
        expect(asked.id, later.id);
        return false;
      };
      await rig.open(later);
      expect(rig.confirms, 1, reason: 'never sent silently');
      expect(rig.tabs, isEmpty);
      // MCP fails instead of prompting.
      await rig.open(later, userStarted: false);
      expect(rig.confirms, 1);
      expect(
        rig.tabs.single.sourceErrorCode,
        RemoteErrorCode.serverSourceUnconfirmed,
      );
      expect(rig.sshAttempts, isEmpty);
    });

    test('a first run with an empty Vault still records it: Server hosts '
        'that sync in later ask', () async {
      final synced = _host('synced', source: HostConnectionSource.server);
      var loaded = <HostRecord>[];
      rig = await _Rig.create(
        loadRecords: (_) async => [
          for (final host in loaded) {...host.toJson(), '_record_id': host.id},
        ],
      );
      await rig.app.reloadRecords();
      expect(rig.app.hosts, isEmpty);
      loaded = [synced];
      await rig.app.reloadRecords();
      expect(rig.app.hosts.single.id, synced.id);
      expect(await rig.app.isServerSourceAcknowledged(synced), isFalse);
    });

    test('choosing Server in the editor acknowledges it', () async {
      rig = await _Rig.create();
      final host = _host('h');
      final edited = HostConnectionSource.write(
        host,
        HostConnectionSource.server,
      );
      expect(await rig.app.isServerSourceAcknowledged(edited), isFalse);
      await rig.app.acknowledgeServerSource(edited);
      expect(await rig.app.isServerSourceAcknowledged(edited), isTrue);
    });
  });

  group('Remote client', () {
    test('Web + device:X never opens Server Sync; SSH runs through the '
        'egress', () async {
      debugServerHostedOverride = true;
      final banner = Completer<String>();
      final server = await LoopbackServer.start((client) {
        client.add(utf8.encode('SSH-2.0-OpenSSH_9.9 test\r\n'));
        client.listen((bytes) {
          if (!banner.isCompleted) banner.complete(latin1.decode(bytes));
        }, onError: (Object _) {});
      });
      addTearDown(server.close);
      rig = await _Rig.create(sshTestConnector: false);
      rig.addOffice();
      rig.requester.handler = EgressTcpHandler();
      final host = _host(
        'office-ssh',
        address: '127.0.0.1',
        port: server.port,
        source: HostConnectionSource.device(_office),
      );
      expect(rig.app.canStartCloudSsh(host), isTrue);
      unawaited(rig.open(host));
      expect(
        await banner.future.timeout(const Duration(seconds: 10)),
        startsWith('SSH-2.0-'),
      );
      final tab = rig.tabs.single;
      expect(tab.cloudVaultId, isNull, reason: 'never Server Sync');
      expect(tab.remoteDeviceId, _office);
      final (deviceId, open) = rig.requester.opens.single;
      expect(deviceId, _office);
      expect(open['kind'], RemoteChannelKind.egressTcp);
      expect(open['host'], '127.0.0.1');
      expect(open['port'], server.port);
      expect(open['protocol'], 'ssh');
      await rig.app.closeTerminalTab(tab.id);
    });

    test('Telnet runs end to end through the egress', () async {
      final received = <int>[];
      final server = await LoopbackServer.start((client) {
        client.add(utf8.encode('login: '));
        client.listen(received.addAll, onError: (Object _) {});
      });
      addTearDown(server.close);
      rig = await _Rig.create();
      rig.addOffice();
      rig.requester.handler = EgressTcpHandler();
      final host = _host(
        'office-telnet',
        protocol: HostProtocol.telnet,
        address: '127.0.0.1',
        port: server.port,
        source: HostConnectionSource.device(_office),
      );
      await rig.open(host);
      final tab = rig.tabs.single;
      expect(tab.state, 'connected');
      expect(tab.remoteDeviceId, _office);
      expect(tab.sourceRoute, RemoteSourceRoute.device);
      expect(
        rig.app.remoteSessionReporter.viaOf!(tab.id),
        RemoteSessionVia.device,
        reason: 'reported as connected through a device',
      );
      expect(rig.telnetDials, isEmpty, reason: 'not dialled locally');
      expect(rig.requester.opens.single.$2['protocol'], 'telnet');
      await waitFor(
        () => tab.terminal.buffer.getText().contains('login:'),
        reason: 'remote output',
      );
      rig.app.sendTerminalInputFor(tab.id, 'operator\r');
      await waitFor(
        () => latin1.decode(received).contains('operator'),
        reason: 'input reaches the destination',
      );
      await rig.app.closeTerminalTab(tab.id);
    });

    test('native VNC through a remote client uses the route tunnel', () async {
      final version = Completer<List<int>>();
      final server = await LoopbackServer.start((client) {
        client.add('RFB 003.008\n'.codeUnits);
        final buffer = <int>[];
        client.listen((bytes) {
          buffer.addAll(bytes);
          if (buffer.length >= 12 && !version.isCompleted) {
            version.complete(buffer.sublist(0, 12));
          }
        }, onError: (Object _) {});
      });
      addTearDown(server.close);
      rig = await _Rig.create();
      rig.addOffice();
      rig.requester.handler = EgressTcpHandler();
      final host = _host(
        'office-vnc',
        protocol: HostProtocol.vnc,
        address: '127.0.0.1',
        port: server.port,
        source: HostConnectionSource.device(_office),
      );
      unawaited(rig.open(host));
      expect(
        await version.future.timeout(const Duration(seconds: 10)),
        'RFB 003.008\n'.codeUnits,
      );
      final tab = rig.tabs.single;
      expect(tab.desktop, isNotNull);
      expect(tab.remoteDeviceId, _office);
      final open = rig.requester.opens.single.$2;
      expect(open['host'], '127.0.0.1');
      expect(open['port'], server.port);
      expect(open['protocol'], 'vnc');
      await rig.app.closeTerminalTab(tab.id);
    });

    final unavailable = <String, (void Function(_Rig rig), String)>{
      'offline': (
        (rig) => rig.addOffice(online: false),
        RemoteErrorCode.targetOffline,
      ),
      'Remote Access off': (
        (rig) => rig.addOffice(remoteAccessEnabled: false),
        RemoteErrorCode.remoteAccessOff,
      ),
      'locked': (
        (rig) => rig.addOffice(locked: true),
        RemoteErrorCode.deviceLocked,
      ),
      'unknown device': ((_) {}, RemoteErrorCode.deviceNotFound),
    };
    for (final MapEntry(key: name, value: (setUp, code))
        in unavailable.entries) {
      test('$name: an error tab and no transport attempt', () async {
        rig = await _Rig.create();
        setUp(rig);
        rig.requester.handler = EgressTcpHandler();
        for (final protocol in HostProtocol.values) {
          await rig.open(
            _host(
              'h-${protocol.name}',
              protocol: protocol,
              source: HostConnectionSource.device(_office),
            ),
          );
        }
        expect(rig.tabs, hasLength(HostProtocol.values.length));
        for (final tab in rig.tabs) {
          expect(tab.sourceErrorCode, code, reason: tab.host!.protocol.name);
          expect(tab.state, 'failed');
          expect(tab.connectProgress.error, isNotEmpty);
          expect(tab.desktop, isNull);
          expect(tab.cloudVaultId, isNull);
          expect(tab.remoteDeviceId, _office);
        }
        expect(rig.requester.opens, isEmpty);
        expect(rig.sshAttempts, isEmpty);
        expect(rig.telnetDials, isEmpty);
        if (code == RemoteErrorCode.deviceNotFound) {
          expect(rig.requester.fakeDirectory.refreshes, greaterThan(0));
        }
      });
    }

    test('a server without Remote Access fails the same way', () async {
      rig = await _Rig.create(capabilities: const ['relay', 'cloud_ssh']);
      rig.addOffice();
      await rig.open(_host('h', source: HostConnectionSource.device(_office)));
      expect(rig.tabs.single.sourceErrorCode, RemoteErrorCode.disabled);
      expect(rig.sshAttempts, isEmpty);
      expect(rig.requester.opens, isEmpty);
    });

    test('a source override applies to the tab and its retries', () async {
      rig = await _Rig.create();
      rig.addOffice(online: false);
      final host = _host('h');
      await rig.open(
        host,
        sourceOverride: HostConnectionSource.device(_office),
      );
      final tab = rig.tabs.single;
      expect(tab.sourceErrorCode, RemoteErrorCode.targetOffline);
      expect(tab.sourceOverride, HostConnectionSource.device(_office));
      expect(rig.sshAttempts, isEmpty);
      // The device comes online: the retry connects in the same tab.
      rig.addOffice();
      await rig.settle(() => rig.app.retryTerminalConnect(tab.id));
      expect(rig.tabs.single, same(tab));
      expect(tab.sourceErrorCode, isNull);
      expect(tab.remoteDeviceId, _office);
      // The SSH test connector stands in for SshService over the egress.
      expect(rig.sshAttempts, hasLength(1));
    });

    /// A Telnet tab connected through the office PC (end to end over the
    /// egress), and the requester side of its link.
    Future<(TerminalTabSession, MuxPair)> openConnectedTelnet() async {
      final server = await LoopbackServer.start((client) {
        client.add(utf8.encode('login: '));
        client.listen((_) {}, onError: (Object _) {});
      });
      addTearDown(server.close);
      rig = await _Rig.create();
      rig.addOffice();
      rig.requester.handler = EgressTcpHandler();
      await rig.open(
        _host(
          'office-telnet',
          protocol: HostProtocol.telnet,
          address: '127.0.0.1',
          port: server.port,
          source: HostConnectionSource.device(_office),
        ),
      );
      final tab = rig.tabs.single;
      expect(tab.state, 'connected');
      await waitFor(
        () => tab.terminal.buffer.getText().contains('login:'),
        reason: 'remote output',
      );
      return (tab, rig.requester.pairs.single);
    }

    String reason(String code) => remoteSourceErrorText(
      RemoteAccessException(code, deviceId: _office),
      deviceName: 'Office PC',
    );

    test('Remote Access turned off on the remote client: the connected tab '
        'says so at once and keeps reconnecting (§7.3)', () async {
      final (tab, link) = await openConnectedTelnet();
      // A's LINK_CLOSE REMOTE_ACCESS_OFF ends every channel of the link.
      link.requester.closeAll(RemoteErrorCode.remoteAccessOff);
      await waitFor(() => tab.state == 'disconnected', reason: 'ended');
      expect(tab.errorMessage, reason(RemoteErrorCode.remoteAccessOff));
      expect(
        tab.terminal.buffer.getText(),
        contains(reason(RemoteErrorCode.remoteAccessOff)),
      );
      expect(
        tab.recovery!.automaticEnabled,
        isTrue,
        reason: 'it may be turned on again',
      );
    });

    test('this device revoked on the remote client: the tab says why and no '
        'automatic reconnect follows', () async {
      final (tab, link) = await openConnectedTelnet();
      link.requester.closeAll(RemoteErrorCode.peerDenied);
      await waitFor(() => tab.state == 'disconnected', reason: 'ended');
      expect(tab.errorMessage, reason(RemoteErrorCode.peerDenied));
      expect(
        tab.terminal.buffer.getText(),
        contains(reason(RemoteErrorCode.peerDenied)),
      );
      expect(tab.recovery!.automaticEnabled, isFalse);
      expect(tab.recovery!.nextAttemptIn, isNull);
    });

    test('the Connection lost card gives the remote client\'s reason, also '
        'when it refuses a reconnect', () async {
      final (tab, link) = await openConnectedTelnet();
      link.requester.closeAll(RemoteErrorCode.peerDenied);
      await waitFor(
        () => tab.errorMessage != null,
        reason: 'the refusal is noted',
      );
      expect(tab.recovery!.interrupted, isTrue);
      expect(tab.recovery!.lastDisconnectReason, 'remote_closed');
      expect(
        tab.recovery!.lastDisconnectMessage,
        reason(RemoteErrorCode.peerDenied),
      );
      // Reconnect: the PIN prompt is cancelled on this device.
      rig.requester.open = (_, _) async =>
          throw const RemoteAccessException(RemoteErrorCode.pinCancelled);
      await rig.app.reconnectTerminalTab(tab.id).catchError((Object _) {});
      expect(tab.recovery!.interrupted, isTrue);
      expect(
        tab.recovery!.lastDisconnectMessage,
        reason(RemoteErrorCode.pinCancelled),
      );
      // Reconnect: the directory says Remote Access is off there.
      rig.addOffice(remoteAccessEnabled: false);
      await rig.app.reconnectTerminalTab(tab.id).catchError((Object _) {});
      expect(tab.sourceErrorCode, RemoteErrorCode.remoteAccessOff);
      expect(tab.recovery!.lastDisconnectMessage, tab.errorMessage);
      expect(
        tab.recovery!.lastDisconnectMessage,
        reason(RemoteErrorCode.remoteAccessOff),
      );
    });

    test('an ordinary end of the destination is no refusal', () async {
      final (tab, link) = await openConnectedTelnet();
      link.requester.closeAll(RemoteErrorCode.linkClosed);
      await waitFor(() => tab.state == 'disconnected', reason: 'ended');
      expect(tab.errorMessage, isNull);
      expect(tab.recovery!.automaticEnabled, isTrue);
    });

    test('a reconnect refused for good stops the automatic attempts; a '
        'temporary refusal does not', () async {
      final (tab, link) = await openConnectedTelnet();
      link.requester.closeAll(RemoteErrorCode.linkClosed);
      await waitFor(() => tab.state == 'disconnected', reason: 'ended');
      rig.requester.open = (_, _) async =>
          throw const RemoteAccessException(RemoteErrorCode.targetTimeout);
      await rig.app.reconnectTerminalTab(tab.id).catchError((Object _) {});
      expect(tab.state, 'failed');
      expect(tab.recovery!.automaticEnabled, isTrue);
      rig.requester.open = (_, _) async =>
          throw const RemoteAccessException(RemoteErrorCode.peerDenied);
      await rig.app.reconnectTerminalTab(tab.id).catchError((Object _) {});
      expect(tab.errorMessage, reason(RemoteErrorCode.peerDenied));
      expect(tab.recovery!.automaticEnabled, isFalse);
      expect(tab.recovery!.nextAttemptIn, isNull);
    });

    test('a reconnect of a connected tab whose remote client is unavailable '
        'keeps the terminal and the Connection lost card', () async {
      final (tab, link) = await openConnectedTelnet();
      link.requester.closeAll(RemoteErrorCode.linkClosed);
      await waitFor(() => tab.state == 'disconnected', reason: 'ended');
      rig.addOffice(online: false);
      await rig.app.reconnectTerminalTab(tab.id).catchError((Object _) {});
      expect(tab.sourceErrorCode, RemoteErrorCode.targetOffline);
      expect(tab.state, 'failed');
      expect(tab.connectProgress.isVisible, isFalse);
      expect(tab.terminal.buffer.getText(), contains('login:'));
      expect(tab.terminal.buffer.getText(), contains(tab.errorMessage!));
      expect(tab.recovery!.interrupted, isTrue);
      expect(tab.recovery!.automaticEnabled, isTrue);
    });

    test('an egress REJECT shows the remote client\'s reason', () async {
      rig = await _Rig.create();
      rig.addOffice();
      rig.requester.open = (_, _) async =>
          throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
      await rig.open(
        _host(
          'tel',
          protocol: HostProtocol.telnet,
          source: HostConnectionSource.device(_office),
        ),
      );
      final tab = rig.tabs.single;
      expect(tab.state, 'failed');
      expect(rig.requester.opens, hasLength(1));
      expect(
        tab.errorMessage,
        remoteSourceErrorText(
          const RemoteAccessException(
            RemoteErrorCode.targetForbidden,
            deviceId: _office,
          ),
          deviceName: 'Office PC',
        ),
      );
    });
  });
}
