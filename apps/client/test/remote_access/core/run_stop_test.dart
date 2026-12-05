// The Android background notification's Stop (design §11): remote access
// goes offline for the rest of the run, with the stored settings untouched.
// Drives the real AppBackgroundController (C8) with a fake background agent
// into RemoteAccessController (C2) against the fake server.
import 'dart:async';
import 'dart:convert';

import 'package:aterm_client/platform/app_background.dart';
import 'package:aterm_client/platform/app_background_store.dart';
import 'package:aterm_client/platform/background_agent.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/harness.dart';

class _Agent extends BackgroundAgent {
  _Agent() : super(supported: true, channel: const MethodChannel('test/agent'));

  final acquired = <String>[];
  final released = <String>[];
  final _stream = StreamController<BackgroundAgentEvent>.broadcast(sync: true);

  void emit(BackgroundAgentEvent event) => _stream.add(event);

  @override
  Stream<BackgroundAgentEvent> get events => _stream.stream;

  @override
  Future<BackgroundAgentGrant> acquire(
    String reason, {
    BackgroundAgentTexts texts = const BackgroundAgentTexts(),
  }) async {
    acquired.add(reason);
    return const BackgroundAgentGrant(active: true, notifications: true);
  }

  @override
  Future<void> release(String reason) async => released.add(reason);

  @override
  Future<void> mirror({
    required bool background,
    required bool autoStart,
  }) async {}

  @override
  Future<BackgroundAgentState> state() async =>
      const BackgroundAgentState(notifications: true);

  @override
  Future<void> setTexts(BackgroundAgentTexts texts) async {}

  @override
  Future<void> requestNotifications() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeRemoteServer server;
  late _Agent agent;
  late AppBackgroundController background;
  final devices = <TestDevice>[];

  setUp(() async {
    MemoryRemoteScopeStore.resetAll();
    FakeSuiteFactory.reset();
    server = FakeRemoteServer();
    agent = _Agent();
    background = AppBackgroundController(
      store: MemoryAppBackgroundStore(
        value: jsonEncode({
          'v': 1,
          'device_id': 'device-a',
          'background': true,
          'auto_start': false,
        }),
      ),
      agent: agent,
      platform: AppBackgroundPlatform.android,
    )..installAndroid();
    await background.load();
    BackgroundKeepAliveRegistry.instance = background;
  });

  tearDown(() async {
    for (final device in devices) {
      await device.dispose();
    }
    devices.clear();
    BackgroundKeepAliveRegistry.instance = null;
    background.dispose();
  });

  TestDevice device(String id) {
    final created = TestDevice(server, id);
    devices.add(created);
    return created;
  }

  Future<TestDevice> target() async {
    final a = device('dev-a');
    a.controller.registerHandler(EchoHandler(RemoteChannelKind.egressTcp));
    a.host.allow = (_) async => true;
    await a.enable();
    await a.untilAccepting();
    return a;
  }

  Future<RemoteChannel> egress(TestDevice from) => from.controller.openChannel(
    const RemoteTargetRef('dev-a'),
    {'kind': RemoteChannelKind.egressTcp, 'host': '10.0.0.7', 'port': 22},
  );

  test(
    'Stop closes inbound links and the control socket, advertises off '
    'and keeps the stored setting; nothing brings it back but the user',
    () async {
      final a = await target();
      await waitUntil(() => agent.acquired.contains('remote_access'));
      final b = device('dev-b');
      await b.controller.start();
      final channel = await egress(b);
      final link = server.links.values.single;
      final control = a.control!;

      agent.emit(
        const BackgroundAgentStopped(['remote_access'], 'run_stopped'),
      );
      // Same turn: the inbound link is closed, nothing is accepted any more.
      expect(background.stoppedThisRun, isTrue);
      expect(link.target!.closed, isTrue);
      expect(a.controller.inboundLinks, isEmpty);
      expect(a.controller.remoteAccessEnabled, isFalse);
      expect(a.suite!.linkSecurity.grants.active, isEmpty);
      expect(background.reasons, isNot(contains('remote_access')));
      expect(await channel.done, isNotNull);

      await waitUntil(
        () => server.adverts['dev-a']!['remote_access'] == false,
        reason: 'off advert',
      );
      await waitUntil(() => control.closed, reason: 'control socket closed');
      expect(server.controlsOf('dev-a'), isEmpty);
      expect(a.controller.connectionState, RemoteAccessConnectionState.off);
      final stored = await MemoryRemoteScopeStore.shared(
        a.scopeName,
        'dev-a',
      ).readSettings();
      expect(stored.remoteAccess, isTrue, reason: 'settings untouched');
      await expectLater(egress(b), throwsA(isA<RemoteAccessException>()));

      // A lock and unlock (or a capability change) does not bring it back.
      final hellos = server.helloCount;
      a.host.lock();
      await pump();
      a.host.unlock();
      await a.controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(server.helloCount, hellos);
      expect(server.controlsOf('dev-a'), isEmpty);

      // The user turns it on again for this run.
      await a.controller.setRemoteAccessEnabled(true);
      await a.untilAccepting();
      expect(server.adverts['dev-a']!['remote_access'], isTrue);
      expect(a.controller.remoteAccessEnabled, isTrue);
      final again = await egress(b);
      expect(again.id, isPositive);
    },
  );

  test('a controller created after Stop starts offline', () async {
    agent.emit(const BackgroundAgentStopped(['remote_access'], 'run_stopped'));
    final a = device('dev-a');
    await a.controller.start();
    await MemoryRemoteScopeStore.shared(
      a.scopeName,
      'dev-a',
    ).updateSettings((s) => s.copyWith(remoteAccess: true));
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(a.controller.remoteAccessEnabled, isFalse);
    expect(server.controlsOf('dev-a'), isEmpty);
    expect(server.accepting('dev-a'), isFalse);
  });

  test('the service ending for another reason changes '
      'nothing', () async {
    final a = await target();
    agent.emit(const BackgroundAgentStopped(['remote_access'], 'task_removed'));
    await pump();
    expect(background.stoppedThisRun, isFalse);
    expect(a.controller.remoteAccessEnabled, isTrue);
    expect(server.accepting('dev-a'), isTrue);
  });
}
