import 'dart:async';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/domain/connection_source.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/mcp/app_mcp_workspace.dart';
import 'package:aterm_client/remote_access/attach/remote_tab_binding.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/remote_access_sessions_view.dart';
import 'package:aterm_client/ui/remote_devices_page.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import 'remote_access/attach/support/attach_fakes.dart';
import 'remote_access/egress/support/egress_fakes.dart';
import 'support/remote_access_settings_fake.dart';

const _selfId = '11111111-1111-4111-8111-111111111111';
const _peerId = '22222222-2222-4222-8222-222222222222';
const _vaultId = '33333333-3333-4333-8333-333333333333';
const _accountId = '44444444-4444-4444-8444-444444444444';

class _EmptyDirectory extends ChangeNotifier implements RemoteDirectory {
  @override
  DateTime? fetchedAt = DateTime.utc(2026, 12, 5);
  @override
  bool get serverSupported => true;
  @override
  List<RemoteDeviceView> get devices => const [
    RemoteDeviceView(
      deviceId: _selfId,
      name: 'Workstation',
      platform: 'macos',
      online: true,
      remoteAccessEnabled: true,
      locked: false,
      sessionSync: true,
      pinRequired: false,
      pinLocked: false,
      features: {},
      sessions: [],
      isSelf: true,
      keyFingerprint: 'SHA256:self',
    ),
  ];
  @override
  RemoteDeviceView? device(String deviceId) =>
      deviceId == _selfId ? devices.first : null;
  @override
  Future<void> refresh() async {}
  @override
  RemoteDirectorySubscription subscribe() => _NoopSub();
}

class _NoopSub implements RemoteDirectorySubscription {
  @override
  void cancel() {}
}

class _SelfIconHost implements RemoteDevicesHost {
  @override
  final RemoteDirectory directory = _EmptyDirectory();
  @override
  String? get selfDeviceId => _selfId;
  @override
  String get selfKeyFingerprint => 'SHA256:self';
  @override
  bool get desktopAttachAvailable => false;
  @override
  HostRecord? hostOf(RemoteSessionInfo session) => null;
  @override
  Future<void> openSession(
    RemoteTargetRef target,
    RemoteSessionInfo session, {
    required bool control,
    bool takeover = false,
  }) async {}
  @override
  Future<void> openConsole(
    String deviceId, {
    String? serialPort,
    int baudRate = 115200,
  }) async {}
  @override
  Future<List<RemoteSerialPort>> listSerialPorts(String deviceId) async =>
      const [];
  @override
  Future<void> openFiles(HostRecord host, String deviceId) async {}
  @override
  String errorText(Object error, {String? deviceName}) => '$error';
}

void main() {
  testWidgets(
    'RemoteAccessSessionsView localizes spawn.session channel labels in en and zh',
    (tester) async {
      final api = FakeRemoteAccessSettings(
        inboundLinks: [
          RemoteInboundLinkView(
            linkId: 'link-1',
            instanceId: 'instance-1',
            grantId: 'grant-1',
            requesterDeviceId: _peerId,
            requesterName: 'iMac-Pro',
            requesterPlatform: 'macos',
            keyFingerprint: 'SHA256:peer',
            tier: RemoteRequesterTier.strong,
            pinVerified: false,
            serverTerminated: false,
            authenticatedAt: DateTime.utc(2026, 12, 5, 12),
            channels: [
              RemoteInboundChannelView(
                channelId: 1,
                kind: RemoteChannelKind.spawnSession,
                openedAt: DateTime.utc(2026, 12, 5, 12),
                protocol: 'ssh',
                hostLabel: 'Ubuntu-QA-2222',
              ),
            ],
          ),
        ],
      );

      for (final (locale, expected) in const [
        (Locale('en'), 'SSH to Ubuntu-QA-2222'),
        (Locale('zh'), 'SSH 连接到 Ubuntu-QA-2222'),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            locale: locale,
            theme: buildAppTheme(locale: locale),
            localizationsDelegates: AppLocalizationSetup.delegates,
            supportedLocales: AppLocalizationSetup.locales,
            home: Scaffold(body: RemoteAccessSessionsView(api: api)),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(expected), findsOneWidget);
        expect(find.text('spawn.session'), findsNothing);
      }
    },
  );

  testWidgets(
    'RemoteDevicesPage renders computer icon on desktop and phone icon on mobile',
    (tester) async {
      final host = _SelfIconHost();
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            localizationsDelegates: AppLocalizationSetup.delegates,
            supportedLocales: AppLocalizationSetup.locales,
            home: Scaffold(
              body: RemoteDevicesPage(host: host, embedded: true),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('remote_devices_self')),
            matching: find.byIcon(Icons.computer_outlined),
          ),
          findsOneWidget,
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            localizationsDelegates: AppLocalizationSetup.delegates,
            supportedLocales: AppLocalizationSetup.locales,
            home: Scaffold(
              body: RemoteDevicesPage(host: host, embedded: true),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('remote_devices_self')),
            matching: find.byIcon(Icons.smartphone_outlined),
          ),
          findsOneWidget,
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test(
    'openRemoteConsole exposes visible ConnectProgress while awaiting PIN and cancels cleanly',
    () async {
      final sodium = await SodiumSumoInit.init();
      final database = ClientDatabase.forTesting(NativeDatabase.memory());
      final identity = DeviceIdentity.create(sodium);
      final app = AppController(
        sodium: sodium,
        database: database,
        secureStore: ClientSecureStore(),
      )
        ..stage = ClientStage.workspace
        ..workspaceLocked = false
        ..identity = identity
        ..session = const AuthSession(
          accountId: _accountId,
          accessToken: 'token',
          expiresIn: 900,
          refreshToken: 'refresh',
          deviceId: _selfId,
          vaults: [
            VaultDescriptor(
              id: _vaultId,
              role: 'owner',
              activeKeyEpoch: '1',
              membershipVersion: '1',
            ),
          ],
        );

      addTearDown(() async {
        app.dispose();
        await database.close();
      });

      final gate = Completer<RemoteChannel>();
      app.remoteOpenChannelForTesting =
          (target, open, {pinPrompt, cancel}) async {
            cancel?.then((_) {
              if (!gate.isCompleted) {
                gate.completeError(
                  const RemoteAccessException(RemoteErrorCode.linkClosed),
                );
              }
            });
            return gate.future;
          };

      // First open: cancelled by user via cancelTerminalConnect.
      final firstFuture = app.openRemoteConsole(_peerId);
      final firstTab = app.activeTerminalTab!;
      expect(firstTab.connectProgress.isVisible, isTrue);
      expect(firstTab.connectProgress.isLoading, isTrue);

      await app.cancelTerminalConnect(firstTab.id);
      expect(await firstFuture, isNull);
      expect(app.visibleTerminalTabs, isEmpty);

      // Second open: channel connects and clears loading progress cleanly.
      final secondGate = Completer<RemoteChannel>();
      app.remoteOpenChannelForTesting =
          (target, open, {pinPrompt, cancel}) => secondGate.future;
      final secondFuture = app.openRemoteConsole(_peerId);
      final secondTab = app.activeTerminalTab!;
      expect(secondTab.connectProgress.isVisible, isTrue);
      expect(secondTab.connectProgress.isLoading, isTrue);

      final pair = TestChannel.pair(
        kind: RemoteChannelKind.spawnConsole,
        open: const {'kind': RemoteChannelKind.spawnConsole, 'window': 262144},
        accept: const {'session_id': 's-console-1', 'controller': 'you'},
      );
      secondGate.complete(pair.requester);
      final connectedTabId = await secondFuture;
      expect(connectedTabId, secondTab.id);
      expect(secondTab.connectProgress.isVisible, isFalse);
      expect(secondTab.state, 'connected');
    },
  );

  test(
    'appMcpWorkspace reports saved host kind and hostId for spawn.session tabs',
    () async {
      final sodium = await SodiumSumoInit.init();
      final database = ClientDatabase.forTesting(NativeDatabase.memory());
      final identity = DeviceIdentity.create(sodium);
      final requester = FakeSourceRequester();
      requester.fakeDirectory.views[_peerId] = deviceView(
        _peerId,
        name: 'Linux-Peer',
        features: const {RemoteFeature.egress, RemoteFeature.spawnSession},
      );
      final pair = TestChannel.pair(
        kind: RemoteChannelKind.spawnSession,
        open: const {'kind': RemoteChannelKind.spawnSession, 'window': 262144},
        accept: const {
          'session_id': 's-spawn-1',
          'state': 'connected',
          'controller': 'you',
        },
      );
      requester.open = (deviceId, open) async => pair.requester;

      const vault = VaultDescriptor(
        id: _vaultId,
        role: 'owner',
        activeKeyEpoch: '1',
        membershipVersion: '1',
      );
      final host = HostConnectionSource.write(
        const HostRecord(
          id: 'saved-ssh-1',
          name: 'Ubuntu-QA-2222',
          address: '192.168.10.93',
          port: 2222,
          username: 'atermqa',
          credentialId: 'cred-1',
        ),
        HostConnectionSource.device(_peerId),
      );
      final app = AppController(
        sodium: sodium,
        database: database,
        secureStore: ClientSecureStore(),
        remoteEgressRequesterForTesting: requester,
      )
        ..api = ApiClient(baseUrl: 'https://server.test')
        ..stage = ClientStage.workspace
        ..workspaceLocked = false
        ..identity = identity
        ..activeVault = vault
        ..instance = const InstanceInfo(
          instanceId: '55555555-5555-4555-8555-555555555555',
          serverSpaceId: '66666666-6666-4666-8666-666666666666',
          generation: '1',
          protocolVersion: 1,
          setupRequired: false,
          capabilities: ['relay', RemoteAccessProtocol.capability],
        )
        ..session = const AuthSession(
          accountId: _accountId,
          accessToken: 'token',
          expiresIn: 900,
          refreshToken: 'refresh',
          deviceId: _selfId,
          vaults: [vault],
        );
      app.vaults.add(vault);
      app.hosts.add(host);
      app.credentials.add(
        const CredentialRecord(
          id: 'cred-1',
          name: 'QA',
          username: 'atermqa',
          secret: 'ephemeral-secret',
        ),
      );

      addTearDown(() async {
        app.dispose();
        await database.close();
      });

      await app.openTerminalTab(host);

      final workspace = appMcpWorkspace(app);
      final sessions = workspace.sessions();
      expect(sessions, hasLength(1));
      expect(sessions.single.kind, 'ssh');
      expect(sessions.single.hostId, 'saved-ssh-1');
    },
  );
}
