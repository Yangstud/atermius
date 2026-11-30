import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/ssh/cloud_ssh.dart';
import 'package:aterm_client/ui/cloud_ssh.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/l10n_fixture.dart';

const _host = HostRecord(id: 'host', name: 'Server', address: 'server.test');

class _App extends Fake implements AppController {
  final actions = <String>[];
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
  List<HostRecord> get hosts => [_host];
  @override
  Future<void> joinCloudSshSession(CloudSshSession session) async {
    actions.add('join:${session.id}');
  }

  @override
  bool get cloudSshAvailable => true;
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
  Future<void> openTerminalTab(
    HostRecord host, {
    void Function(String)? onTabOpened,
    bool userStarted = true,
    bool activate = true,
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
  testWidgets('closing offers keep/end/cancel with separate effects', (
    tester,
  ) async {
    final app = _App();
    await mount(tester, (context) {
      closeCloudSshTab(context, app, 'tab');
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.actions, isEmpty);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cloud-ssh-keep')));
    await tester.pumpAndSettle();
    expect(app.actions, ['detach:tab']);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cloud-ssh-end')));
    await tester.pumpAndSettle();
    expect(app.actions, ['detach:tab', 'end:tab']);
  });
  testWidgets('cloud initiation is an explicit mode choice', (tester) async {
    final app = _App();
    await mount(tester, (context) {
      connectHostWithCloudChoice(context, app, _host);
    });
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('uses your SSH login'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ssh-connect-cloud')));
    await tester.pumpAndSettle();
    expect(app.actions, ['cloud:host']);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ssh-connect-device')));
    await tester.pumpAndSettle();
    expect(app.actions, ['cloud:host', 'device:host']);
  });
  testWidgets(
    'Home groups cloud windows by host and selects the requested window',
    (tester) async {
      final app = _App();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: CloudSshRunningSection(app: app)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('cloud-ssh-host-host')), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('cloud-ssh-host-host')));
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
