import 'dart:async';
import 'dart:io';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/domain/host_operating_system.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/ssh/port_forward_runtime.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/storage/tab_duplicate_store.dart';
import 'package:aterm_client/storage/tab_duplicate_store_native.dart';
import 'package:aterm_client/ui/app_shell.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/tab_duplicate_setting.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:xterm/xterm.dart';

import 'support/fake_local_console.dart';
import 'support/l10n_fixture.dart';
import 'support/settings_navigation.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppLocaleFixture('en');
  tearDown(() => TabDuplicateController.debugInstance = null);

  group('TabDuplicateController', () {
    test('defaults to background copies; only "1" switches', () async {
      for (final (stored, expected) in [
        (null, false),
        ('0', false),
        ('1', true),
        (' 1\n', true),
        ('yes', false),
      ]) {
        final controller = TabDuplicateController();
        await controller.load(MemoryTabDuplicateStore(stored));
        expect(controller.switchToCopy, expected, reason: '$stored');
      }
    });

    test('persists the latest choice and reports a failed write', () async {
      final store = MemoryTabDuplicateStore();
      final controller = TabDuplicateController();
      await controller.load(store);
      await controller.setSwitchToCopy(true);
      expect(store.value, '1');
      expect(controller.switchToCopy, isTrue);
      store.failWith = StateError('disk full');
      await controller.setSwitchToCopy(false);
      expect(controller.switchToCopy, isFalse);
      expect(controller.writeFailed, isTrue);
      store.failWith = null;
      await controller.setSwitchToCopy(false);
      expect(controller.writeFailed, isFalse);
      expect(store.value, '0');
    });

    test('native store round-trips through its file', () async {
      final directory = await Directory.systemTemp.createTemp('tab-dup-');
      addTearDown(() => directory.delete(recursive: true));
      final store = FileTabDuplicateStore(directory: () async => directory);
      expect(await store.read(), isNull);
      await store.write('1');
      expect(
        await FileTabDuplicateStore(directory: () async => directory).read(),
        '1',
      );
    });
  });

  testWidgets('Settings › Workspace has the Tabs switch', (tester) async {
    final store = MemoryTabDuplicateStore();
    final duplicate = TabDuplicateController();
    TabDuplicateController.debugInstance = duplicate;
    await duplicate.load(store);
    final database = ClientDatabase.forTesting(NativeDatabase.memory());
    final app =
        AppController(
            sodium: await SodiumSumoInit.init(),
            database: database,
            secureStore: ClientSecureStore(),
          )
          ..stage = ClientStage.workspace
          ..page = WorkspacePage.settings;
    try {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: AppShell(controller: app),
        ),
      );
      await tester.pumpAndSettle();
      await openSettingsCategory(tester, 'workspace');
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('tab_duplicate_switch_to_copy'));
      expect(find.text('Tabs'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(duplicate.switchToCopy, isTrue);
      expect(store.value, '1');
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.binding.setSurfaceSize(null);
      app.dispose();
      await database.close();
    }
  });

  testWidgets(
    'Duplicate tab only adds the copy to the tab bar unless switching is on',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      final sodium = await SodiumSumoInit.init();
      final database = ClientDatabase.forTesting(NativeDatabase.memory());
      final identity = DeviceIdentity.create(sodium);
      final opened = <String>[];
      final consoles = FakeConsoleFactory();
      final app =
          AppController(
              sodium: sodium,
              database: database,
              secureStore: ClientSecureStore(),
              sshConnectorForTesting:
                  ({
                    required host,
                    required credential,
                    required verifyHostKey,
                  }) async {
                    opened.add(host.id);
                    return _FakeConnection();
                  },
            )
            ..session = AuthSession(
              accountId: 'account-test',
              accessToken: 'access-test',
              expiresIn: 3600,
              refreshToken: 'refresh-test',
              deviceId: identity.deviceId,
              vaults: const [],
            )
            ..identity = identity
            ..stage = ClientStage.workspace
            ..page = WorkspacePage.terminal
            ..activeVault = const VaultDescriptor(
              id: '11111111-1111-4111-8111-111111111111',
              role: 'owner',
              activeKeyEpoch: '1',
              membershipVersion: '1',
            )
            ..credentials.add(
              const CredentialRecord(
                id: 'credential-test',
                name: 'Test credential',
                username: 'tester',
                secret: 'ephemeral-test-secret',
              ),
            );
      app.localConsoleOpenerForTesting = consoles.call;
      const alphaHost = HostRecord(
        id: 'host-alpha',
        name: 'Alpha',
        address: 'alpha.example.test',
        username: 'tester',
        credentialId: 'credential-test',
      );
      const betaHost = HostRecord(
        id: 'host-beta',
        name: 'Beta',
        address: 'beta.example.test',
        username: 'tester',
        credentialId: 'credential-test',
      );
      app.hosts.addAll([alphaHost, betaHost]);
      var mounted = false;
      // Live terminals keep animating, so settle with bounded pumps.
      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      try {
        await app.openTerminalTab(alphaHost);
        final alpha = app.activeTerminalTab!;
        final shellId = (await app.openLocalShellTab())!;
        await app.openTerminalTab(betaHost);
        final beta = app.activeTerminalTab!;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: AnimatedBuilder(
              animation: app,
              builder: (context, _) => AppShell(controller: app),
            ),
          ),
        );
        mounted = true;
        await settle();
        WorkspaceTabBar bar() =>
            tester.widget<WorkspaceTabBar>(find.byType(WorkspaceTabBar));
        Future<void> duplicate(String id) async {
          await tester.tap(
            find.byKey(ValueKey('workspace-tab-$id')),
            kind: PointerDeviceKind.mouse,
            buttons: kSecondaryMouseButton,
          );
          await settle();
          await tester.tap(find.text('Duplicate tab'));
          await settle();
        }

        Terminal shown() =>
            tester.widget<TerminalView>(find.byType(TerminalView)).terminal;
        expect(bar().selectedId, beta.id);

        // Tab menu on the selected SSH tab: a second connection opens in a
        // new tab and Beta stays in front.
        await duplicate(beta.id);
        expect(opened, ['host-alpha', 'host-beta', 'host-beta']);
        final betaCopy = app.terminalTabs.last;
        expect(betaCopy.id, isNot(beta.id));
        expect(betaCopy.host?.id, 'host-beta');
        expect(betaCopy.state, 'connected');
        expect(
          bar().tabs.map((tab) => tab.id),
          containsAll([alpha.id, shellId, beta.id, betaCopy.id]),
        );
        expect(app.activeTerminalTabId, beta.id);
        expect(bar().selectedId, beta.id);
        expect(app.page, WorkspacePage.terminal);
        expect(shown(), same(beta.terminal));

        // A tab that is not in front (e.g. from a split partner's pane menu).
        bar().onDuplicate!(alpha.id);
        await settle();
        expect(opened, hasLength(4));
        expect(app.terminalTabs.last.host?.id, 'host-alpha');
        expect(app.activeTerminalTabId, beta.id);
        expect(shown(), same(beta.terminal));

        // Console: an independent PTY, also in the background.
        bar().onDuplicate!(shellId);
        await settle();
        expect(consoles.opened, hasLength(2));
        expect(app.terminalTabs.last.console, isNotNull);
        expect(app.activeTerminalTabId, beta.id);
        expect(bar().selectedId, beta.id);
        expect(shown(), same(beta.terminal));

        // Home stays in front too.
        bar().onSelect('hosts');
        await settle();
        expect(app.page, WorkspacePage.hosts);
        final tabCount = app.terminalTabs.length;
        bar().onDuplicate!(beta.id);
        await settle();
        expect(app.terminalTabs, hasLength(tabCount + 1));
        expect(app.page, WorkspacePage.hosts);
        expect(bar().selectedId, 'hosts');

        // A background copy opens like any tab when chosen.
        bar().onSelect(betaCopy.id);
        await settle();
        expect(app.page, WorkspacePage.terminal);
        expect(shown(), same(betaCopy.terminal));

        // The Host was saved again since Beta connected, as the system
        // probe does right after a first connect. Beta's tab still holds the
        // record it connected with; its copy opens anyway, as the Host saved
        // now, and nothing reports a changed route.
        final probed = betaHost.copyWithDetectedOperatingSystem(
          HostOperatingSystem(
            family: HostOperatingSystemFamily.linux,
            displayName: 'Debian GNU/Linux 13',
            detectedAt: DateTime.utc(2026, 11, 29),
          ),
        );
        app.hosts[app.hosts.indexWhere((host) => host.id == 'host-beta')] =
            probed;
        expect(beta.host, same(betaHost));
        final connectsBefore = opened.length;
        await duplicate(beta.id);
        expect(opened, hasLength(connectsBefore + 1));
        expect(opened.last, 'host-beta');
        expect(app.terminalTabs.last.state, 'connected');
        expect(app.terminalTabs.last.errorMessage, isNull);
        expect(app.terminalTabs.last.host, same(probed));
        expect(find.textContaining('Jump Host route'), findsNothing);
        expect(find.textContaining('Bad state'), findsNothing);

        // With "Switch to a duplicated tab" on, the copy comes to the front.
        TabDuplicateController.debugInstance = TabDuplicateController(
          switchToCopy: true,
        );
        await duplicate(alpha.id);
        final switched = app.terminalTabs.last;
        expect(switched.host?.id, 'host-alpha');
        expect(switched.id, isNot(alpha.id));
        expect(app.activeTerminalTabId, switched.id);
        expect(bar().selectedId, switched.id);
        expect(shown(), same(switched.terminal));
        expect(tester.takeException(), isNull);
      } finally {
        if (mounted) await tester.pumpWidget(const SizedBox.shrink());
        app.dispose();
        await database.close();
        await tester.binding.setSurfaceSize(null);
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

class _FakeConnection implements SshConnection {
  final StreamController<String> _output = StreamController<String>.broadcast(
    sync: true,
  );

  @override
  late final portForwards = SshPortForwardManager(
    _FakeSshClient(),
    platform: const _NoPortForwards(),
  );

  @override
  Stream<String> get output => _output.stream;

  @override
  void input(String text) {}

  @override
  void resize(int columns, int rows) {}

  @override
  Future<void> close() async {
    await portForwards.closeAll();
    if (!_output.isClosed) await _output.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSshClient extends Fake implements SSHClient {}

class _NoPortForwards implements SshPortForwardPlatform {
  const _NoPortForwards();

  @override
  bool get isSupported => false;

  @override
  String? get unsupportedReason => 'Not in this test.';

  @override
  Future<SshPortForwardHandle> start(
    SSHClient client,
    SshPortForwardProfile profile,
  ) => throw UnsupportedError('Not in this test.');
}
