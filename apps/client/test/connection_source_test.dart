// Connection Source (design §13): the manifest model with its legacy SSH
// projection (§13.1, I37), and connecting from the Hosts page through the
// single dispatch (§13.3): this device connects locally (I28), an
// unavailable remote client is an error with no transport call (I27), and
// Server asks once per Host on this device (I35).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/domain/connection_source.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/egress/server_source_ack.dart';
import 'package:aterm_client/remote_access/egress/source_router.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/sync/sync_repository.dart';
import 'package:aterm_client/ui/app_shell.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/cloud_ssh.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sodium/sodium_sumo.dart';

import 'remote_access/egress/support/egress_fakes.dart';
import 'support/l10n_fixture.dart';

const _office = '22222222-2222-4222-8222-222222222222';
const _vaultId = '11111111-1111-4111-8111-111111111111';
const _space = '33333333-3333-4333-8333-333333333333';
const _account = '44444444-4444-4444-8444-444444444444';
const _vault = VaultDescriptor(
  id: _vaultId,
  role: 'owner',
  activeKeyEpoch: '1',
  membershipVersion: '1',
);

HostRecord _ssh(String id, [Map<String, Object?>? manifest]) => HostRecord(
  id: id,
  name: 'Host $id',
  address: '$id.example.test',
  username: 'tester',
  credentialId: 'cred',
  manifest: manifest,
);

void _modelTests() {
  group('model (§13.1)', () {
    test('legacy cloud/device read as Server/Local', () {
      final cloud = _ssh('a', {'ssh_connection_mode': 'cloud'});
      final device = _ssh('b', {'ssh_connection_mode': 'device'});
      expect(cloud.connectionSource, HostConnectionSource.server);
      expect(cloud.prefersCloudSsh, isTrue);
      expect(device.connectionSource, HostConnectionSource.local);
      expect(device.prefersCloudSsh, isFalse);
      expect(_ssh('c').connectionSource, isNull);
      expect(_ssh('c').prefersCloudSsh, isNull);
    });

    test('device:X writes connection_source=device:X and legacy device', () {
      final host = HostConnectionSource.write(
        _ssh('a', {'custom': 'keep'}),
        HostConnectionSource.device(_office.toUpperCase()),
      );
      expect(host.manifest, {
        'custom': 'keep',
        'connection_source': 'device:$_office',
        'ssh_connection_mode': 'device',
      });
      // Survives storage as is.
      final loaded = HostRecord.fromJson(
        jsonDecode(jsonEncode(host.toJson())) as Map<String, dynamic>,
      );
      expect(loaded.connectionSource, HostConnectionSource.device(_office));
      // Older clients read it as "connect from this device".
      expect(loaded.prefersCloudSsh, isFalse);
    });

    test('an old editor\'s save (legacy device rewritten) keeps device:X', () {
      final host = HostConnectionSource.write(
        _ssh('a'),
        HostConnectionSource.device(_office),
      );
      // An older editor knows only the legacy key and writes it again.
      final oldSave = host.copyWith(
        manifest: {...?host.manifest, 'ssh_connection_mode': 'device'},
      );
      expect(oldSave.connectionSource, HostConnectionSource.device(_office));
    });

    test('an old client\'s legacy cloud wins over device:X', () {
      final host = HostConnectionSource.write(
        _ssh('a'),
        HostConnectionSource.device(_office),
      );
      final oldChoice = host.copyWith(
        manifest: {...?host.manifest, 'ssh_connection_mode': 'cloud'},
      );
      expect(oldChoice.connectionSource, HostConnectionSource.server);
      expect(oldChoice.prefersCloudSsh, isTrue);
    });

    test('Server Sync by default never maps a device:X host to the cloud', () {
      final host = HostConnectionSource.write(
        _ssh('a'),
        HostConnectionSource.device(_office),
      );
      // The account default applies only to an unset Host (I4).
      expect(host.connectionSource, isNotNull);
      expect(host.prefersCloudSsh, isFalse);
      // The old preference setter never turns it into Server either.
      expect(
        host.copyWithCloudSshPreference(false).connectionSource,
        HostConnectionSource.local,
      );
    });

    test('unset removes both keys; non-SSH has no legacy key', () {
      final host = HostConnectionSource.write(
        _ssh('a', {'custom': 'keep'}),
        HostConnectionSource.server,
      );
      expect(HostConnectionSource.write(host, null).manifest, {
        'custom': 'keep',
      });
      expect(host.copyWithCloudSshPreference(null).manifest, {
        'custom': 'keep',
      });
      for (final protocol in [
        HostProtocol.telnet,
        HostProtocol.rdp,
        HostProtocol.vnc,
      ]) {
        final other = HostConnectionSource.write(
          _ssh('t').copyWith(protocol: protocol),
          HostConnectionSource.device(_office),
        );
        expect(other.manifest, {'connection_source': 'device:$_office'});
        expect(other.connectionSource, HostConnectionSource.device(_office));
        // The SSH-only view stays null for other protocols.
        expect(other.prefersCloudSsh, isNull);
      }
    });

    test('invalid stored values read as unset', () {
      for (final value in ['device:not-a-uuid', 'cloud', 42, '']) {
        final host = HostRecord(
          id: 'x',
          name: 'x',
          address: 'x',
          protocol: HostProtocol.telnet,
          manifest: {'connection_source': value},
        );
        expect(host.connectionSource, isNull, reason: '$value');
      }
    });
  });
}

class _App extends AppController {
  _App({
    required super.sodium,
    required super.database,
    required super.secureStore,
    super.repositoryForTesting,
    super.remoteEgressRequesterForTesting,
    super.serverSourceAckStoreForTesting,
    super.sshConnectorWithCancellationForTesting,
  });

  bool accountDefaultCloud = false;
  final serverSync = <String>[];

  @override
  Future<bool> prefersCloudSsh() async => accountDefaultCloud;

  @override
  Future<void> openServerSyncTab(
    HostRecord host, {
    String? resumeSessionId,
    void Function(String)? onTabOpened,
    bool activate = true,
  }) async {
    serverSync.add(host.id);
  }
}

class _Rig {
  _Rig(this.app, this.database, this.requester, this.identity);

  final _App app;
  final ClientDatabase database;
  final FakeSourceRequester requester;
  final DeviceIdentity identity;
  final sshAttempts = <(String, Completer<SshConnection>)>[];

  /// Ends what the test started while the fake clock still runs.
  Future<void> finish(WidgetTester tester) async {
    for (final (_, attempt) in sshAttempts) {
      if (!attempt.isCompleted) {
        attempt.completeError(const SshConnectCancelledException());
      }
    }
    await tester.pump(const Duration(milliseconds: 50));
    unawaited(app.disconnectAllTerminalTabs().catchError((Object _) {}));
    for (final tab in app.terminalTabs.toList()) {
      unawaited(app.closeTerminalTab(tab.id).catchError((Object _) {}));
    }
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox.shrink());
    app.dispose();
    await tester.pump(const Duration(minutes: 5));
    await database.close();
  }
}

Future<_Rig> _mount(
  WidgetTester tester,
  List<HostRecord> hosts, {
  List<String> capabilities = const ['relay', RemoteAccessProtocol.capability],
}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final sodium = await SodiumSumoInit.init();
  final database = ClientDatabase.forTesting(NativeDatabase.memory());
  final identity = DeviceIdentity.create(sodium);
  final requester = FakeSourceRequester();
  final api = ApiClient(
    baseUrl: 'https://server.test',
    client: MockClient(
      (_) async => http.Response(
        '{"sessions":[]}',
        200,
        headers: {'content-type': 'application/json'},
      ),
    ),
  );
  late final _Rig rig;
  final app =
      _App(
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
          serverSourceAckStoreForTesting: ServerSourceAckStore.memory(),
          sshConnectorWithCancellationForTesting:
              ({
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
  app.hosts.addAll(hosts);
  rig = _Rig(app, database, requester, identity);
  _live.add(rig);
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizationSetup.delegates,
      supportedLocales: AppLocalizationSetup.locales,
      theme: buildAppTheme(),
      home: AppShell(controller: app),
    ),
  );
  await tester.pumpAndSettle();
  return rig;
}

final _live = <_Rig>[];

/// A widget test whose rigs are finished inside the test (timers of the
/// controller and the shell end on the fake clock).
void _shellTest(String description, Future<void> Function(WidgetTester) body) =>
    testWidgets(description, (tester) async {
      try {
        await body(tester);
      } finally {
        for (final rig in _live) {
          await rig.finish(tester);
        }
        _live.clear();
      }
    });

Finder _card(String id) => find.byKey(ValueKey('host_connect_$id'));

/// Connects like the Hosts page does (the card, or `connectHostWithSource`
/// once the session area is in front).
Future<void> _connect(WidgetTester tester, _Rig rig, HostRecord host) async {
  if (_card(host.id).hitTestable().evaluate().isNotEmpty) {
    await tester.tap(_card(host.id));
  } else {
    unawaited(
      connectHostWithSource(
        tester.element(find.byType(AppShell)),
        rig.app,
        host,
      ).catchError((Object _) {}),
    );
  }
  await _settle(tester);
}

/// A connecting tab animates: pump frames instead of settling.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 30; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  useAppLocaleFixture('en');
  _modelTests();

  group('connect from the Hosts page (§13.3)', () {
    _shellTest('this device as source connects locally (I28)', (tester) async {
      final self = _ssh('self');
      final rig = await _mount(tester, [self]);
      final host = HostConnectionSource.write(
        self,
        HostConnectionSource.device(rig.identity.deviceId),
      );
      rig.app.hosts
        ..clear()
        ..add(host);
      rig.requester.fakeDirectory.views[rig.identity.deviceId] = deviceView(
        rig.identity.deviceId,
        name: 'Desk',
      );
      await _connect(tester, rig, host);
      expect(rig.sshAttempts.map((a) => a.$1), ['self.example.test']);
      expect(rig.requester.opens, isEmpty);
      final tab = rig.app.terminalTabs.single;
      expect(tab.remoteDeviceId, isNull);
      expect(tab.sourceErrorCode, isNull);
      expect(tab.cloudVaultId, isNull);
    });

    _shellTest('an offline device: error state, no transport call (I27)', (
      tester,
    ) async {
      final host = HostConnectionSource.write(
        _ssh('far'),
        HostConnectionSource.device(_office),
      );
      final rig = await _mount(tester, [host]);
      rig.requester.fakeDirectory.views[_office] = deviceView(
        _office,
        online: false,
      );
      await _connect(tester, rig, host);
      final tab = rig.app.terminalTabs.single;
      expect(tab.sourceErrorCode, RemoteErrorCode.targetOffline);
      expect(rig.requester.opens, isEmpty);
      expect(rig.sshAttempts, isEmpty);
      expect(rig.app.serverSync, isEmpty, reason: 'no fallback');
      // The pane says why and offers a retry.
      expect(find.textContaining('Office PC'), findsWidgets);
      expect(find.byKey(const ValueKey('connect_progress_retry')), findsOne);
    });

    _shellTest('Server Sync by default never takes a device:X host', (
      tester,
    ) async {
      final host = HostConnectionSource.write(
        _ssh('far'),
        HostConnectionSource.device(_office),
      );
      final rig = await _mount(
        tester,
        [host, _ssh('unset')],
        capabilities: const [
          'relay',
          'cloud_ssh',
          RemoteAccessProtocol.capability,
        ],
      );
      rig.app.accountDefaultCloud = true;
      rig.requester.fakeDirectory.views[_office] = deviceView(_office);
      await _connect(tester, rig, host);
      expect(rig.app.serverSync, isEmpty);
      final tab = rig.app.terminalTabs.single;
      expect(tab.cloudVaultId, isNull);
      expect(tab.sourceRoute, RemoteSourceRoute.device);
      expect(tab.remoteDeviceId, _office);
      // The SSH test connector stands in for the egress dial.
      expect(rig.sshAttempts, hasLength(1));
      // An unset Host follows the default.
      await _connect(tester, rig, rig.app.hosts.last);
      expect(rig.app.serverSync, ['unset']);
    });

    _shellTest('the Server-source dialog is shown once per unacknowledged '
        'host (I35)', (tester) async {
      final first = HostConnectionSource.write(
        _ssh('srv'),
        HostConnectionSource.server,
      );
      final second = HostConnectionSource.write(
        _ssh('srv2'),
        HostConnectionSource.server,
      );
      final rig = await _mount(tester, [first, second]);
      final l10n = lookupAppLocalizations(const Locale('en'));
      final dialog = find.byKey(const ValueKey('server_source_confirm'));

      // Declined: nothing is sent, and the next connect asks again.
      await _connect(tester, rig, first);
      expect(dialog, findsOneWidget);
      expect(find.text(l10n.cloudSshTrustNotice), findsOneWidget);
      expect(
        find.text(l10n.connectionSourceConfirmTitle('Host srv')),
        findsOne,
      );
      await tester.tap(
        find.byKey(const ValueKey('server_source_confirm_cancel')),
      );
      await _settle(tester);
      expect(rig.sshAttempts, isEmpty);
      expect(await rig.app.isServerSourceAcknowledged(first), isFalse);

      await _connect(tester, rig, first);
      expect(dialog, findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('server_source_confirm_accept')),
      );
      await _settle(tester);
      expect(rig.sshAttempts, hasLength(1));
      expect(await rig.app.isServerSourceAcknowledged(first), isTrue);
      expect(rig.app.terminalTabs.last.sourceRoute, RemoteSourceRoute.server);

      // Acknowledged on this device: no dialog any more.
      await _connect(tester, rig, first);
      expect(dialog, findsNothing);
      expect(rig.sshAttempts, hasLength(2));

      // Another Host asks for itself.
      await _connect(tester, rig, second);
      expect(dialog, findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('server_source_confirm_accept')),
      );
      await _settle(tester);
      expect(rig.sshAttempts, hasLength(3));
    });

    _shellTest('host cards show the device badge next to the cloud badge', (
      tester,
    ) async {
      final far = HostConnectionSource.write(
        _ssh('far'),
        HostConnectionSource.device(_office),
      );
      final telnet = HostConnectionSource.write(
        _ssh('tel').copyWith(protocol: HostProtocol.telnet, port: 23),
        HostConnectionSource.server,
      );
      final plain = _ssh('plain');
      final rig = await _mount(tester, [far, telnet, plain]);
      rig.requester.fakeDirectory.views[_office] = deviceView(_office);
      final self = HostConnectionSource.write(
        _ssh('self'),
        HostConnectionSource.device(rig.identity.deviceId),
      );
      rig.app.hosts.add(self);
      rig.app.showWorkspacePage(WorkspacePage.hosts);
      await _settle(tester);
      expect(find.byKey(const ValueKey('host-device-badge-far')), findsOne);
      expect(find.byKey(const ValueKey('host-cloud-badge-far')), findsNothing);
      // Server through the relay for Telnet: the cloud badge.
      expect(find.byKey(const ValueKey('host-cloud-badge-tel')), findsOne);
      expect(find.byKey(const ValueKey('host-device-badge-tel')), findsNothing);
      // This device connects locally: no badge.
      expect(
        find.byKey(const ValueKey('host-device-badge-self')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('host-device-badge-plain')),
        findsNothing,
      );
    });

    _shellTest('the shell installs and removes the Server-source prompt', (
      tester,
    ) async {
      final rig = await _mount(tester, const []);
      expect(rig.app.askServerSourceConfirm, isNotNull);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(rig.app.askServerSourceConfirm, isNull);
    });
  });
}
