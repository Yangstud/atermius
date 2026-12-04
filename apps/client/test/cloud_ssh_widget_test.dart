import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/domain/connection_source.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/ssh/cloud_ssh.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/platform/server_hosted.dart';
import 'package:aterm_client/ui/cloud_ssh.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/l10n_fixture.dart';

const _host = HostRecord(id: 'host', name: 'Server', address: 'server.test');

class _App extends Fake implements AppController {
  final actions = <String>[];
  bool preferCloud = false;
  HostRecord savedHost = _host;
  int generation = 0;
  final tab = TerminalTabSession(id: 'tab', host: _host)
    ..cloudSession = CloudSshSession.fromJson({
      'session_id': 'cloud-window',
      'host_id': 'host',
      'host_name': 'Server',
      'window_name': 'Window',
      'state': 'running',
      'attached_devices': 2,
    });
  final ApiClient _api = ApiClient(
    baseUrl: 'https://server.test',
    client: MockClient(
      (request) async => http.Response(
        jsonEncode({
          'sessions': [
            for (final id in ['window-one', 'window-two'])
              {
                'session_id': id,
                'host_id': 'host',
                'host_name': 'Server',
                'window_name': id,
                'state': 'running',
                'attached_devices': 1,
              },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      ),
    ),
  );
  @override
  ApiClient get api => _api;
  @override
  List<HostRecord> get hosts => [savedHost];
  @override
  int get vaultSelectionGeneration => generation;
  @override
  Future<void> rememberHostCloudSshChoice(HostRecord host, bool cloud) async {
    savedHost = host.copyWithCloudSshPreference(cloud);
  }

  @override
  Future<void> joinCloudSshSession(CloudSshSession session) async {
    actions.add('join:${session.id}');
  }

  @override
  bool get cloudSshAvailable => true;
  @override
  bool canStartCloudSsh(HostRecord host) => host.protocol == HostProtocol.ssh;
  @override
  Future<bool> prefersCloudSsh() async => preferCloud;
  @override
  Future<void> setPrefersCloudSsh(bool enabled) async => preferCloud = enabled;
  @override
  bool get workspaceLocked => false;
  @override
  String get currentVaultId => 'vault';
  @override
  AuthSession get session => const AuthSession(
    accountId: 'account',
    accessToken: 'test',
    expiresIn: 3600,
    refreshToken: 'test',
    deviceId: 'device',
    vaults: [],
  );
  @override
  TerminalTabSession? terminalTabFor(String? id) => id == 'tab' ? tab : null;
  @override
  Future<void> closeTerminalTab(String id) async {
    actions.add('detach:$id');
  }

  @override
  Future<void> endCloudSshTab(String id) async {
    actions.add('end:$id');
  }

  @override
  Future<void> openCloudSshTab(HostRecord host, {bool activate = true}) async {
    actions.add('cloud:${host.id}');
  }

  @override
  Future<void> openServerSyncTab(
    HostRecord host, {
    String? resumeSessionId,
    void Function(String)? onTabOpened,
    bool activate = true,
  }) async {
    actions.add('cloud:${host.id}');
  }

  @override
  Future<void> openTerminalTab(
    HostRecord host, {
    void Function(String)? onTabOpened,
    bool userStarted = true,
    bool activate = true,
    HostConnectionSource? sourceOverride,
  }) async {
    actions.add('device:${host.id}');
  }
}

void main() {
  useAppLocaleFixture('en');
  Future<void> mount(WidgetTester tester, void Function(BuildContext) action) =>
      tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => action(context),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
  testWidgets('ending a cloud window requires explicit confirmation', (
    tester,
  ) async {
    final app = _App();
    await mount(tester, (context) {
      confirmEndCloudSshTab(context, app, 'tab');
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.actions, isEmpty);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cloud-ssh-end')));
    await tester.pumpAndSettle();
    expect(app.actions, ['end:tab']);
  });
  for (final cloud in [true, false]) {
    testWidgets('first choice is remembered for cloud=$cloud', (tester) async {
      final app = _App();
      await mount(tester, (context) {
        connectHostWithCloudChoice(context, app, _host);
      });
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.textContaining('uses your SSH login'), findsOneWidget);
      await tester.tap(
        find.byKey(
          ValueKey(cloud ? 'ssh-connect-cloud' : 'ssh-connect-device'),
        ),
      );
      await tester.pumpAndSettle();
      expect(app.savedHost.prefersCloudSsh, cloud);
      expect(app.actions, [cloud ? 'cloud:host' : 'device:host']);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(app.actions, List.filled(2, cloud ? 'cloud:host' : 'device:host'));
    });
  }

  testWidgets('cancelling leaves the first choice unset', (tester) async {
    final app = _App();
    await mount(
      tester,
      (context) => connectHostWithCloudChoice(context, app, _host),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.savedHost.prefersCloudSsh, isNull);
    expect(app.actions, isEmpty);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ssh-connect-cloud')), findsOneWidget);
  });

  testWidgets('changing workspace invalidates the pending first choice', (
    tester,
  ) async {
    final app = _App();
    await mount(
      tester,
      (context) => connectHostWithCloudChoice(context, app, _host),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    app.generation++;
    await tester.tap(find.byKey(const ValueKey('ssh-connect-cloud')));
    await tester.pumpAndSettle();
    expect(app.savedHost.prefersCloudSsh, isNull);
    expect(app.actions, isEmpty);
  });
  testWidgets('hosted Web SSH opens Server Sync without a mode dialog', (
    tester,
  ) async {
    debugServerHostedOverride = true;
    addTearDown(() => debugServerHostedOverride = null);
    final app = _App();
    await mount(tester, (context) {
      connectHostWithCloudChoice(context, app, _host);
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(app.actions, ['cloud:host']);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a saved direct choice overrides the account cloud default', (
    tester,
  ) async {
    final app = _App()
      ..preferCloud = true
      ..savedHost = _host.copyWithCloudSshPreference(false);
    await mount(
      tester,
      (context) => connectHostWithCloudChoice(context, app, _host),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(app.actions, ['device:host']);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('connection preference starts supported hosts in the cloud', (
    tester,
  ) async {
    final app = _App();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: CloudSshConnectionSetting(app: app)),
      ),
    );
    await tester.pumpAndSettle();
    final setting = find.byKey(const ValueKey('cloud-ssh-default-switch'));
    expect(tester.widget<SwitchListTile>(setting).value, isFalse);
    await tester.tap(setting);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(setting).value, isTrue);

    await mount(tester, (context) {
      connectHostWithCloudChoice(context, app, _host);
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(app.actions, ['cloud:host']);
    expect(find.byType(AlertDialog), findsNothing);

    await mount(tester, (context) {
      connectHostWithCloudChoice(
        context,
        app,
        const HostRecord(
          id: 'telnet',
          name: 'Telnet server',
          address: 'server.test',
          protocol: HostProtocol.telnet,
        ),
      );
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(app.actions, ['cloud:host', 'device:telnet']);
  });

  test('cloud default is persisted for a single server and account', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = ClientSecureStore();
    const server = 'https://server.test';
    expect(await store.prefersCloudSsh(server, 'alice'), isFalse);
    await store.setPrefersCloudSsh(server, 'alice', true);
    expect(await ClientSecureStore().prefersCloudSsh(server, 'alice'), isTrue);
    expect(await store.prefersCloudSsh(server, 'bob'), isFalse);
    expect(await store.prefersCloudSsh('$server/tenant', 'alice'), isFalse);
    await store.setPrefersCloudSsh(server, 'alice', false);
    expect(await store.prefersCloudSsh(server, 'alice'), isFalse);
  });

  testWidgets('tab close and the cloud context action call separate handlers', (
    tester,
  ) async {
    final app = _App();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkspaceTabBar(
            tabs: const [
              WorkspaceTab(id: 'home', title: 'Hosts', isHome: true),
              WorkspaceTab(
                id: 'tab',
                title: 'Server',
                host: _host,
                canEndCloudSsh: true,
                isCloud: true,
              ),
            ],
            selectedId: 'tab',
            onSelect: (_) {},
            onClose: app.closeTerminalTab,
            onEndCloudSsh: app.endCloudSshTab,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final tab = find.byKey(const ValueKey('workspace-tab-tab'));
    expect(
      find.descendant(
        of: tab,
        matching: find.byKey(const ValueKey('host-cloud-badge-host')),
      ),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(of: tab, matching: find.byType(IconButton)),
    );
    await tester.pumpAndSettle();
    expect(app.actions, ['detach:tab']);

    final click = await tester.startGesture(
      tester.getCenter(tab),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await click.up();
    await tester.pumpAndSettle();
    expect(find.text('Close this view'), findsOneWidget);
    await tester.tap(find.text('End SSH'));
    await tester.pumpAndSettle();
    expect(app.actions, ['detach:tab', 'end:tab']);
  });
  testWidgets(
    'Home groups cloud windows by host and selects the requested window',
    (tester) async {
      final app = _App();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CloudSshHostList(
              app: app,
              builder: (context, sessions) => TextButton(
                onPressed: sessions.isEmpty
                    ? null
                    : () => openRunningCloudSshHost(
                        context,
                        app,
                        _host,
                        sessions,
                      ),
                child: const Text('Server'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Server'), findsOneWidget);
      expect(find.byKey(const ValueKey('cloud-ssh-running')), findsNothing);
      await tester.tap(find.text('Server'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('cloud-ssh-window-window-one')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('cloud-ssh-window-window-two')),
      );
      await tester.pumpAndSettle();
      expect(app.actions, ['join:window-two']);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
