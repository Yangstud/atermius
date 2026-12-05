// A Host opened here for another device (spawn.session, design §7.7a): the
// tab is not selected; a top-right notice says so and its Show action
// selects the tab. A question the other device cannot render is shown in
// the requester's pane, reject only.
@TestOn('vm')
library;

import 'dart:async';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/ui/app_shell.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import '../../support/fake_local_console.dart';
import '../../support/l10n_fixture.dart';

const _host = HostRecord(
  id: 'host-1',
  name: 'Build box',
  address: 'build.example.test',
  username: 'tester',
  credentialId: 'cred',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppLocaleFixture('en');

  late SodiumSumo sodium;
  setUpAll(() async => sodium = await SodiumSumoInit.init());

  /// Connections never complete: a Host tab stays connecting.
  final pending = <Completer<SshConnection>>[];

  Future<(AppController, ClientDatabase)> pumpShell(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    final database = ClientDatabase.forTesting(NativeDatabase.memory());
    final identity = DeviceIdentity.create(sodium);
    final app =
        AppController(
            sodium: sodium,
            database: database,
            secureStore: ClientSecureStore(),
            sshConnectorWithCancellationForTesting:
                ({
                  required host,
                  required credential,
                  required verifyHostKey,
                  required jumpHops,
                  required cancellation,
                  required onUserInfoRequest,
                }) {
                  final connection = Completer<SshConnection>();
                  pending.add(connection);
                  return connection.future;
                },
          )
          ..api = ApiClient(baseUrl: 'https://server.test')
          ..session = AuthSession(
            accountId: '44444444-4444-4444-8444-444444444444',
            accessToken: 'test',
            expiresIn: 3600,
            refreshToken: 'test',
            deviceId: identity.deviceId,
            vaults: const [],
          )
          ..identity = identity
          ..stage = ClientStage.workspace
          ..page = WorkspacePage.hosts
          ..activeVault = const VaultDescriptor(
            id: '11111111-1111-4111-8111-111111111111',
            role: 'owner',
            activeKeyEpoch: '1',
            membershipVersion: '1',
          )
          ..localConsoleOpenerForTesting = FakeConsoleFactory().call;
    app.hosts.add(_host);
    app.credentials.add(
      const CredentialRecord(
        id: 'cred',
        name: 'Credential',
        username: 'tester',
        secret: 'ephemeral-test-secret',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: AppShell(controller: app),
      ),
    );
    await tester.pump();
    return (app, database);
  }

  Future<void> tearDownShell(
    WidgetTester tester,
    AppController app,
    ClientDatabase database,
  ) async {
    for (final connection in pending) {
      if (!connection.isCompleted) {
        connection.completeError(const SshConnectCancelledException());
      }
    }
    pending.clear();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(app.disconnectAllTerminalTabs);
    app.dispose();
    await tester.runAsync(database.close);
    await tester.binding.setSurfaceSize(null);
  }

  testWidgets('the notice names the device and Host; Show selects the tab', (
    tester,
  ) async {
    final (app, database) = await pumpShell(tester);
    try {
      expect(app.onRemoteHostOpened, isNotNull);
      expect(app.askSshUserInfoInTab, isNotNull);
      late String opened, working;
      await tester.runAsync(() async {
        opened = (await app.openLocalShellTab())!;
        working = (await app.openLocalShellTab())!;
      });
      app.showWorkspacePage(WorkspacePage.terminal);
      await tester.pump();
      expect(app.activeTerminalTabId, working);

      app.onRemoteHostOpened!(opened, 'Office PC', 'Build box');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('Office PC opened Build box here'), findsOneWidget);
      expect(app.activeTerminalTabId, working, reason: 'not selected (I17)');

      await tester.tap(find.byKey(const ValueKey('remote-host-opened-show')));
      await tester.pump();
      expect(app.activeTerminalTabId, opened);
      expect(app.page, WorkspacePage.terminal);
    } finally {
      await tearDownShell(tester, app, database);
    }
  });

  testWidgets('the notice stays up twice as long as others and, for '
      'accessibility and the MCP ui_* tools, belongs to the tab it opened', (
    tester,
  ) async {
    final (app, database) = await pumpShell(tester);
    final semantics = tester.ensureSemantics();
    try {
      late String opened;
      await tester.runAsync(() async {
        opened = (await app.openLocalShellTab())!;
        await app.openLocalShellTab();
      });
      await tester.pump();
      app.onRemoteHostOpened!(opened, 'Office PC', 'Build box');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      const message = 'Office PC opened Build box here';
      final node = tester.getSemantics(find.bySemanticsLabel(message));
      expect(node.getSemanticsData().flagsCollection.isLiveRegion, isTrue);
      final identifiers = [
        for (SemanticsNode? at = node; at != null; at = at.parent)
          at.identifier,
      ];
      expect(
        identifiers,
        contains(McpUiTag.encode([McpUiTag.frame(opened)])),
        reason: 'its Show button selects that tab',
      );
      expect(find.bySemanticsLabel('Show'), findsOneWidget);

      await tester.pump(const Duration(seconds: 6));
      expect(find.text(message), findsOneWidget, reason: 'not gone after 4 s');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text(message), findsNothing);
    } finally {
      semantics.dispose();
      await tearDownShell(tester, app, database);
    }
  });

  testWidgets('a question that cannot be shown here can be rejected in the '
      'tab\'s pane', (tester) async {
    final (app, database) = await pumpShell(tester);
    try {
      String? id;
      await tester.runAsync(() async {
        unawaited(
          app
              .openTerminalTab(_host, onTabOpened: (tab) => id = tab)
              .catchError((Object _) {}),
        );
        for (var i = 0; i < 200 && pending.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      await tester.pump();
      final tab = app.terminalTabFor(id)!;
      expect(tab.connectProgress.isLoading, isTrue);
      final answer = tab.connectProgress.ask(
        const RemoteSpawnOtherQuestion(deviceName: 'Office PC'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        find.byKey(const ValueKey('remote-spawn-other-question')),
        findsOneWidget,
      );
      expect(find.textContaining('Answer it on Office PC'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('remote-spawn-other-reject')));
      await tester.pump();
      expect(await answer, isFalse);
      expect(tab.connectProgress.question, isNull);
    } finally {
      await tearDownShell(tester, app, database);
    }
  });
}
