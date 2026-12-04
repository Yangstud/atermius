// Terminal attach and console spawn over the real client core (C2 mux,
// dispatcher and controller against the fake server): the stream, the lease
// and typing through RemoteAttachedConsole, the state report, and that
// detach, link loss, Session Sync off and Remote Access off end only the
// channels, never A's session (design §7.3, §7.8, §23).
import 'dart:async';
import 'dart:convert';

import 'package:aterm_client/remote_access/attach/serial_ports_handler.dart';
import 'package:aterm_client/remote_access/attach/session_end_handler.dart';
import 'package:aterm_client/remote_access/attach/session_reporter.dart';
import 'package:aterm_client/remote_access/attach/spawn_console_handler.dart';
import 'package:aterm_client/remote_access/attach/terminal_attach_client.dart';
import 'package:aterm_client/remote_access/attach/terminal_attach_handler.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import '../core/support/fakes.dart';
import '../core/support/harness.dart';
import 'support/attach_fakes.dart';

class _ReporterHost extends ChangeNotifier
    implements RemoteSessionReporterHost {
  _ReporterHost(this.sodium, this.attachHost);
  @override
  final Sodium sodium;
  final FakeAttachHost attachHost;
  @override
  bool reporting = true;
  @override
  String? get deviceId => 'dev-a';
  @override
  Uint8List? get labelKey => Uint8List(32);
  @override
  Iterable<RemoteReportedTab> get tabs => [
    for (final session in attachHost.sessions.values)
      RemoteReportedTab(
        sessionId: session.sessionId,
        protocol: session.protocol,
        kind: RemoteSessionKind.console,
        state: RemoteSessionState.connected,
        label: 'bash',
        ownsTransport: true,
      ),
  ];
}

void main() {
  late FakeRemoteServer server;
  late FakeAttachHost host;
  late RemoteTerminalAttachments attachments;
  late SodiumSumo sodium;
  final devices = <TestDevice>[];

  setUpAll(() async {
    sodium = await SodiumSumoInit.init();
  });

  setUp(() {
    MemoryRemoteScopeStore.resetAll();
    FakeSuiteFactory.reset();
    server = FakeRemoteServer();
    host = FakeAttachHost();
    attachments = RemoteTerminalAttachments(host: host);
  });

  tearDown(() async {
    for (final device in devices) {
      await device.dispose();
    }
    devices.clear();
    attachments.dispose();
  });

  Future<(TestDevice, TestDevice)> pair() async {
    final a = TestDevice(server, 'dev-a');
    final b = TestDevice(server, 'dev-b');
    devices.addAll([a, b]);
    a.controller
      ..registerHandler(TerminalAttachHandler(attachments))
      ..registerHandler(SpawnConsoleHandler(attachments))
      ..registerHandler(SerialPortsHandler(attachments))
      ..registerHandler(SessionEndHandler(attachments));
    a.host.allow = (_) async => true;
    await a.enable(sessionSync: true);
    await a.untilAccepting();
    await b.controller.start();
    return (a, b);
  }

  Future<RemoteAttachedConsole> attach(
    TestDevice b,
    String session, {
    String mode = 'view',
  }) async {
    final channel = await b.controller.openChannel(
      const RemoteTargetRef('dev-a'),
      {
        'kind': RemoteChannelKind.attachTerminal,
        'session_id': session,
        'mode': mode,
        'columns': 80,
        'rows': 24,
        'encoding': 'utf8',
        'window': 262144,
      },
    );
    return RemoteAttachedConsole(channel, raw: false);
  }

  test('history and live output, then typing under the lease', () async {
    final (_, b) = await pair();
    final session = host.add(FakeSession('s1'));
    session.terminal.write('login: ');
    final console = await attach(b, 's1');
    final text = StringBuffer();
    console.output.listen(text.write);
    await waitUntil(() => text.toString() == 'login: ');
    session.terminal.write('ok\r\n');
    await waitUntil(() => text.toString() == 'login: ok\r\n');
    expect(console.liveSequence, 1);

    console.input('dropped');
    await console.requestControl();
    console.input('id\r');
    await waitUntil(() => session.typed == 'id\r');
    expect(attachments.remoteController('s1'), isTrue);
    await console.close();
    await waitUntil(() => attachments.viewerCount('s1') == 0);
    expect(session.closed, isFalse);
  });

  test('the state report carries viewers, controller and spawner', () async {
    final (a, b) = await pair();
    host.add(FakeSession('s1'));
    final reporter = SessionReporter(
      _ReporterHost(sodium, host),
      attachments: [attachments],
    );
    a.controller.sessionSource = reporter;
    final control = a.control!;
    await waitUntil(() => control.framesOf('state.snapshot').isNotEmpty);
    final console = await attach(b, 's1', mode: 'control');
    await waitUntil(
      () => control
          .framesOf('state.update')
          .expand((f) => f['upsert']! as List)
          .any((s) => (s as Map)['viewers'] == 1),
      reason: 'viewer reported',
    );
    final entry =
        control
                .framesOf('state.update')
                .expand((f) => f['upsert']! as List)
                .last
            as Map;
    expect(entry['remote_controller'], isTrue);
    expect(entry['label_ct'], isA<String>());
    expect(jsonEncode(entry), isNot(contains('bash')));
    await console.close();
    a.controller.sessionSource = null;
    reporter.dispose();
  });

  test('link loss ends the channel only; a spawned session waits for '
      'reattach', () async {
    final (_, b) = await pair();
    final session = host.add(FakeSession('s1'));
    final viewer = await attach(b, 's1');
    final spawn = await b.controller.openChannel(
      const RemoteTargetRef('dev-a'),
      const {
        'kind': RemoteChannelKind.spawnConsole,
        'shell': true,
        'columns': 80,
        'rows': 24,
        'window': 262144,
      },
    );
    final spawnedId = spawn.info['session_id']! as String;
    expect(attachments.spawnedBy(spawnedId), 'dev-b');
    await b.controller.stop();
    await viewer.exitCode.timeout(const Duration(seconds: 3));
    await waitUntil(() => attachments.viewerCount('s1') == 0);
    await waitUntil(() => attachments.spawnDetached(spawnedId));
    expect(session.closed, isFalse);
    expect(host.sessions[spawnedId]?.closed, isFalse);
    expect(host.closedSessions, isEmpty);
  });

  test('Session Sync off closes attach channels with FEATURE_OFF; the '
      'session runs on', () async {
    final (a, b) = await pair();
    final session = host.add(FakeSession('s1'));
    final viewer = await attach(b, 's1');
    await a.controller.setSessionSyncEnabled(false);
    await viewer.exitCode.timeout(const Duration(seconds: 3));
    expect(viewer.closeReason, RemoteErrorCode.featureOff);
    expect(session.closed, isFalse);
  });

  test('Remote Access off closes every channel within the turn; sessions '
      'stay', () async {
    final (a, b) = await pair();
    final session = host.add(FakeSession('s1'));
    final viewer = await attach(b, 's1', mode: 'control');
    final off = a.controller.setRemoteAccessEnabled(false);
    await viewer.exitCode.timeout(const Duration(seconds: 3));
    await off;
    await waitUntil(() => attachments.viewerCount('s1') == 0);
    expect(attachments.remoteController('s1'), isFalse);
    expect(session.closed, isFalse);
    expect(host.closedSessions, isEmpty);
  });
}
