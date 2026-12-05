// One RemoteAccessController per "device window" against a shared
// FakeRemoteServer.
import 'dart:async';
import 'dart:math';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/remote_access_controller.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';
import 'package:flutter/foundation.dart';

import 'fakes.dart';

int _seed = 1;

class TestDevice {
  TestDevice(
    this.server,
    this.deviceId, {
    String platform = 'linux',
    String? storage,
    String? instanceId,
    Duration electionRetry = const Duration(milliseconds: 200),
    Duration settingsPoll = const Duration(milliseconds: 500),
    Duration aggregateInterval = const Duration(milliseconds: 250),
    Set<String>? capabilities,
    bool register = true,
    Duration requesterLinger = const Duration(seconds: 30),
  }) : host = FakeHost(
         deviceIdValue: deviceId,
         platform: platform,
         storage: storage,
         server: server,
         capabilities: capabilities,
       ) {
    if (register && !server.accountDevices.containsKey(deviceId)) {
      server.addDevice(deviceId, platform: platform);
    }
    controller = RemoteAccessController(
      host: host,
      securityFactory: (context) async {
        final created = await factory(context) as FakeSecuritySuite;
        suite = created;
        return created;
      },
      apiFactory: (_) => server.api(deviceId),
      connector: server.connector(deviceId),
      connectivity: connectivity.stream,
      instanceId: instanceId,
      random: Random(_seed++),
      electionRetry: electionRetry,
      settingsPollInterval: settingsPoll,
      aggregateInterval: aggregateInterval,
      stateCoalesce: const Duration(milliseconds: 20),
      requesterLinger: requesterLinger,
    );
  }

  final FakeRemoteServer server;
  final String deviceId;
  final FakeHost host;
  final factory = FakeSuiteFactory();
  final connectivity = StreamController<void>.broadcast();
  late final RemoteAccessController controller;
  FakeSecuritySuite? suite;

  String get instanceId => controller.instanceId;

  String get scopeName => remoteAccessScopeName(
    serverSpaceId: host.serverSpaceIdValue,
    accountId: host.accountIdValue,
    deviceId: deviceId,
  );

  /// Starts and turns Remote Access on (target devices).
  Future<void> enable({bool sessionSync = false}) async {
    await controller.start();
    await controller.setRemoteAccessEnabled(true);
    if (sessionSync) await controller.setSessionSyncEnabled(true);
  }

  Future<void> untilOnline() => waitUntil(
    () =>
        controller.connectionState == RemoteAccessConnectionState.online &&
        server.controlsOf(deviceId).any((c) => c.instanceId == instanceId),
    reason: '$deviceId online',
  );

  Future<void> untilAccepting() => waitUntil(
    () => server.accepting(deviceId),
    reason: '$deviceId accepting',
  );

  FakeControlConnection? get control {
    for (final connection in server.controlsOf(deviceId)) {
      if (connection.instanceId == instanceId) return connection;
    }
    return null;
  }

  Future<void> dispose() async {
    controller.dispose();
    await controller.stop().catchError((Object _) {});
    await connectivity.close();
  }
}

class FakeSessionSource extends ChangeNotifier implements RemoteSessionSource {
  final List<RemoteSessionInfo> _sessions = [];

  @override
  List<RemoteSessionInfo> get sessions => List.unmodifiable(_sessions);

  RemoteSessionInfo add({String? id, String? hostId}) {
    final session = RemoteSessionInfo(
      sessionId: id ?? fakeUuid(),
      protocol: RemoteSessionProtocol.ssh,
      kind: RemoteSessionKind.host,
      state: RemoteSessionState.connected,
      attachable: true,
      via: RemoteSessionVia.local,
      startedAt: DateTime.utc(2026, 12, 4, 10),
      hostId: hostId,
    );
    _sessions.add(session);
    notifyListeners();
    return session;
  }

  void remove(String id) {
    _sessions.removeWhere((session) => session.sessionId == id);
    notifyListeners();
  }
}
