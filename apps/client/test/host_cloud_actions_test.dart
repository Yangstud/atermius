import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/ui/app_shell.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/host_editor_panel.dart';
import 'package:aterm_client/ui/workspace_controls.dart';
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

const _host = HostRecord(
  id: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
  name: 'Saved SSH host',
  address: 'host.test',
  username: 'root',
  login: HostLogin(kind: AuthKind.password, password: 'fixture'),
);

class _Controller extends AppController {
  _Controller({
    required super.sodium,
    required super.database,
    required super.secureStore,
  });
  final connections = <HostRecord>[];
  HostRecord? saved;
  bool cloudEnabled = true;

  @override
  bool canStartCloudSsh(HostRecord host) =>
      cloudEnabled && host.protocol == HostProtocol.ssh;

  @override
  Future<void> openServerSyncTab(
    HostRecord host, {
    String? resumeSessionId,
    void Function(String)? onTabOpened,
    bool activate = true,
  }) async {
    connections.add(host);
  }

  @override
  Future<void> saveHostFromEditor({
    required HostRecord original,
    required HostRecord edited,
  }) async {
    saved = edited;
    hosts
      ..removeWhere((host) => host.id == original.id)
      ..add(edited);
  }
}

void main() {
  Future<_Controller> mount(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final db = ClientDatabase.forTesting(NativeDatabase.memory());
    final app =
        _Controller(
            sodium: await SodiumSumoInit.init(),
            database: db,
            secureStore: ClientSecureStore(),
          )
          ..stage = ClientStage.workspace
          ..page = WorkspacePage.hosts
          ..activeVault = const VaultDescriptor(
            id: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
            role: 'owner',
            activeKeyEpoch: '1',
            membershipVersion: '1',
          );
    app.hosts.add(_host);
    addTearDown(() async {
      app.dispose();
      await db.close();
    });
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
    return app;
  }

  Finder card() => find.byKey(
    const ValueKey('host_connect_cccccccc-cccc-4ccc-8ccc-cccccccccccc'),
  );

  for (final trigger in ['right click', 'long press', 'more']) {
    testWidgets('$trigger offers explicit cloud connection', (tester) async {
      final app = await mount(tester);
      switch (trigger) {
        case 'right click':
          await tester.tap(card(), buttons: kSecondaryMouseButton);
        case 'long press':
          await tester.longPress(card());
        case 'more':
          await tester.tap(
            find
                .descendant(
                  of: card(),
                  matching: find.byType(WorkspaceOverflowMenu),
                )
                .first,
          );
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect via cloud'));
      await tester.pumpAndSettle();
      expect(app.connections, [_host]);
      expect(find.byKey(const ValueKey('ssh-connect-device')), findsNothing);
      expect(find.byKey(const ValueKey('ssh-connect-cloud')), findsNothing);
    });
  }

  testWidgets('editor validates and saves the draft before cloud connection', (
    tester,
  ) async {
    final app = await mount(tester);
    await tester.tap(card(), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.byType(HostEditorPanel), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('host_editor_name')),
      'Updated SSH host',
    );
    await tester.tap(find.byKey(const ValueKey('host_editor_connect_cloud')));
    await tester.pumpAndSettle();
    expect(app.saved?.name, 'Updated SSH host');
    expect(app.connections.single, same(app.saved));
    expect(find.byType(HostEditorPanel), findsNothing);
  });

  testWidgets('iPhone editor also saves before requesting cloud connection', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var requested = false;
    HostRecord? result;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizationSetup.delegates,
        supportedLocales: AppLocalizationSetup.locales,
        theme: ThemeData(platform: TargetPlatform.iOS),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showHostEditorPanel(
                  context,
                  existing: _host,
                  groups: [],
                  hosts: [_host],
                  onConnectViaCloudRequested: () => requested = true,
                );
              },
              child: const Text('Open editor'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('host_editor_connect_cloud'));
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(requested, isTrue);
    expect(result?.id, _host.id);
    expect(find.byType(HostEditorPanel), findsNothing);
  });

  testWidgets('cloud action is hidden when this workspace cannot use it', (
    tester,
  ) async {
    final app = await mount(tester);
    app.cloudEnabled = false;
    app.showWorkspacePage(WorkspacePage.hosts);
    await tester.pumpAndSettle();
    await tester.longPress(card());
    await tester.pumpAndSettle();
    expect(find.text('Connect via cloud'), findsNothing);
    expect(find.text('Edit'), findsOneWidget);
  });
}
