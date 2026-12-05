// Several instances of one device on one scope directory (design I15,
// §21.4): shared settings within 1 s, PIN changes, revocation, the
// aggregated link list, close_links, owner election; a real second process
// through support/peer_process.dart; and isolation between devices.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/instance_registry.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/harness.dart';

final _devices = <TestDevice>[];
final _roots = <String>[];

String _root() {
  final root = tempDirectory('ra-c2-');
  _roots.add(root);
  return root;
}

TestDevice _window(
  FakeRemoteServer server,
  String id,
  String? root, {
  String? instanceId,
}) {
  final device = TestDevice(
    server,
    id,
    storage: root,
    instanceId: instanceId,
    settingsPoll: const Duration(milliseconds: 500),
  );
  device.controller.registerHandler(EchoHandler(RemoteChannelKind.egressTcp));
  device.controller.registerHandler(
    EchoHandler(RemoteChannelKind.attachTerminal),
  );
  device.host.allow = (_) async => true;
  _devices.add(device);
  return device;
}

/// A plain-Dart second process on the same scope directory.
class _PeerProcess {
  _PeerProcess._(this.process, this._lines);

  final Process process;
  final StreamIterator<String> _lines;

  static String? _dart() {
    final root = Platform.environment['FLUTTER_ROOT'];
    if (root != null) {
      final candidate = File('$root/bin/dart');
      if (candidate.existsSync()) return candidate.path;
    }
    for (final directory in (Platform.environment['PATH'] ?? '').split(':')) {
      final candidate = File('$directory/dart');
      if (directory.isNotEmpty && candidate.existsSync()) {
        return candidate.path;
      }
    }
    return null;
  }

  static Future<_PeerProcess> start(TestDevice device, String root) async {
    final dart = _dart();
    if (dart == null) {
      markTestSkipped('No dart executable on PATH or FLUTTER_ROOT');
      throw StateError('no dart');
    }
    final process = await Process.start(dart, [
      'test/remote_access/core/support/peer_process.dart',
      root,
      device.scopeName,
      device.deviceId,
    ]);
    unawaited(process.stderr.drain<void>());
    final lines = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final peer = _PeerProcess._(process, lines);
    expect(await peer._next(const Duration(seconds: 120)), 'ready');
    return peer;
  }

  Future<String> _next(Duration timeout) async {
    final has = await _lines.moveNext().timeout(timeout);
    if (!has) throw StateError('peer process ended');
    return _lines.current;
  }

  Future<String> send(
    String command, {
    Duration timeout = const Duration(seconds: 20),
  }) {
    process.stdin.writeln(command);
    return _next(timeout);
  }

  Future<int> exit() async {
    process.stdin.writeln('exit');
    return process.exitCode.timeout(const Duration(seconds: 20));
  }
}

void main() {
  late FakeRemoteServer server;

  setUp(() {
    MemoryRemoteScopeStore.resetAll();
    FakeSuiteFactory.reset();
    server = FakeRemoteServer();
  });

  tearDown(() async {
    for (final device in _devices) {
      await device.dispose();
    }
    _devices.clear();
    for (final root in _roots) {
      try {
        Directory(root).deleteSync(recursive: true);
      } on FileSystemException {
        // Best effort.
      }
    }
    _roots.clear();
  });

  Future<RemoteChannel> attachTo(TestDevice b, TestDevice window) =>
      b.controller.openChannel(
        RemoteTargetRef(window.deviceId, instanceId: window.instanceId),
        {
          'kind': RemoteChannelKind.attachTerminal,
          'session_id': fakeUuid(),
          'mode': 'view',
        },
      );

  group('two windows of one device in one process', () {
    late TestDevice a1;
    late TestDevice a2;
    late TestDevice b;

    Future<void> setUpWindows() async {
      final root = _root();
      a1 = _window(server, 'dev-a', root);
      await a1.enable(sessionSync: true);
      await a1.untilAccepting();
      a2 = _window(server, 'dev-a', root);
      // A secondary window connects only to report and serve its sessions.
      a2.controller.sessionSource = FakeSessionSource()..add();
      await a2.controller.start();
      await waitUntil(
        () => a2.control != null,
        reason: 'second window online as secondary target',
      );
      b = _window(server, 'dev-b', null);
      await b.controller.start();
    }

    test('the second window reads the shared settings and is a '
        'non-primary target', () async {
      await setUpWindows();
      expect(a2.controller.remoteAccessEnabled, isTrue);
      expect(a2.control!.primary, isFalse);
      expect(a2.control!.roles, {'target'});
      expect(server.primaryOf('dev-a')!.instanceId, a1.instanceId);
      expect(a2.control!.framesOf('advertise'), isEmpty);
    });

    test('a second window keeps no control socket without sessions to '
        'report; its first session connects it, its last one disconnects '
        'it', () async {
      final root = _root();
      a1 = _window(server, 'dev-a', root);
      await a1.enable(sessionSync: true);
      await a1.untilAccepting();
      a2 = _window(server, 'dev-a', root);
      final sessions = FakeSessionSource();
      a2.controller.sessionSource = sessions;
      await a2.controller.start();
      await waitUntil(() => a2.controller.remoteAccessEnabled);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a2.control, isNull, reason: 'the primary keeps the device online');
      expect(server.controlsOf('dev-a'), hasLength(1));
      final session = sessions.add();
      await waitUntil(() => a2.control != null, reason: 'first session');
      expect(a2.control!.primary, isFalse);
      expect(a2.control!.roles, {'target'});
      await waitUntil(
        () => a2.control!.framesOf('state.snapshot').isNotEmpty,
        reason: 'reports its session',
      );
      final control = a2.control!;
      sessions.remove(session.sessionId);
      await waitUntil(() => control.closed, reason: 'last session ended');
      expect(server.controlsOf('dev-a'), hasLength(1));
      // Session Sync off: no socket even with sessions.
      await a1.controller.setSessionSyncEnabled(false);
      await waitUntil(() => !a2.controller.sessionSyncEnabled);
      sessions.add();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a2.control, isNull);
    });

    test('a link to the second window shows in the first window\'s '
        'settings', () async {
      await setUpWindows();
      final channel = await attachTo(b, a2);
      expect(a2.controller.inboundLinks.single.instanceId, a2.instanceId);
      await waitUntil(
        () => a1.controller.inboundLinks.any(
          (view) => view.instanceId == a2.instanceId,
        ),
        timeout: const Duration(seconds: 2),
        reason: 'aggregated link list',
      );
      final view = a1.controller.inboundLinks.single;
      expect(view.requesterDeviceId, 'dev-b');
      expect(view.channels.single.kind, RemoteChannelKind.attachTerminal);
      await channel.close();
    });

    test('changing the PIN in window 1 drops window 2\'s grants and links '
        'within 1 s', () async {
      await setUpWindows();
      final channel = await attachTo(b, a2);
      expect(a2.suite!.linkSecurity.grants.active, hasLength(1));
      await a1.controller.enablePin('123456');
      final watch = Stopwatch()..start();
      await channel.done.timeout(const Duration(seconds: 1));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(a2.suite!.linkSecurity.grants.active, isEmpty);
      expect(a2.controller.pinStatus.enabled, isTrue);
    });

    test('revoking in window 1 closes window 2\'s link within 1 s', () async {
      await setUpWindows();
      final channel = await attachTo(b, a2);
      await a1.controller.revokeDevice('dev-b');
      final watch = Stopwatch()..start();
      await channel.done.timeout(const Duration(seconds: 1));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(a2.controller.inboundLinks, isEmpty);
    });

    test('disconnecting window 2\'s link from window 1 goes through '
        'close_links', () async {
      await setUpWindows();
      server.honourDeletes = false;
      final channel = await attachTo(b, a2);
      await waitUntil(
        () => a1.controller.inboundLinks.isNotEmpty,
        timeout: const Duration(seconds: 2),
      );
      final linkId = a1.controller.inboundLinks.single.linkId;
      await a1.controller.disconnectLink(linkId);
      expect(server.deletedLinks, [linkId]);
      await channel.done.timeout(const Duration(seconds: 1));
      // The grant survives a disconnect (I9).
      expect(a2.suite!.linkSecurity.grants.active, hasLength(1));
    });

    test('Remote Access off in window 1 closes window 2\'s links within '
        '1 s', () async {
      await setUpWindows();
      final channel = await attachTo(b, a2);
      await a1.controller.setRemoteAccessEnabled(false);
      await channel.done.timeout(const Duration(seconds: 1));
      await waitUntil(() => !a2.controller.remoteAccessEnabled);
    });

    test('ownership hands over when window 1 exits', () async {
      await setUpWindows();
      final seq = server.adverts['dev-a']!['seq'] as int;
      await a1.controller.stop();
      await waitUntil(
        () => server.primaryOf('dev-a')?.instanceId == a2.instanceId,
        timeout: const Duration(seconds: 2),
        reason: 'window 2 primary',
      );
      await waitUntil(
        () => (server.adverts['dev-a']!['seq'] as int) > seq,
        reason: 'window 2 advertises with the next seq',
      );
      expect(server.adverts['dev-a']!['remote_access'], isTrue);
    });
  });

  group('a second process on the same scope directory', () {
    test('owner election hands over when the other process exits', () async {
      final root = _root();
      final a1 = _window(server, 'dev-a', root);
      final peer = await _PeerProcess.start(a1, root);
      addTearDown(() => peer.process.kill());
      expect(await peer.send('elect'), 'owner');
      await a1.enable();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      // The other process holds the election; without sessions to report
      // this window needs no socket.
      expect(a1.control, isNull, reason: 'the process holds it');
      expect(server.accepting('dev-a'), isFalse);
      expect(await peer.exit(), 0);
      await waitUntil(
        () => server.accepting('dev-a'),
        timeout: const Duration(seconds: 2),
        reason: 'primary after the other process exited',
      );
      expect(server.primaryOf('dev-a')!.instanceId, a1.instanceId);
    });

    test('a PIN change in the other process drops this process\'s grants '
        'and links within 1 s', () async {
      final root = _root();
      final a2 = _window(server, 'dev-a', root);
      await a2.enable(sessionSync: true);
      await a2.untilAccepting();
      final b = _window(server, 'dev-b', null);
      await b.controller.start();
      final channel = await attachTo(b, a2);
      final peer = await _PeerProcess.start(a2, root);
      addTearDown(() => peer.process.kill());
      expect(await peer.send('pin 246810'), 'pin');
      final watch = Stopwatch()..start();
      await channel.done.timeout(const Duration(seconds: 1));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(a2.suite!.linkSecurity.grants.active, isEmpty);
      await waitUntil(() => a2.controller.pinStatus.enabled);
      await peer.exit();
    });

    test('a revocation written by the other process closes this '
        'process\'s link within 1 s', () async {
      final root = _root();
      final a2 = _window(server, 'dev-a', root);
      await a2.enable(sessionSync: true);
      await a2.untilAccepting();
      final b = _window(server, 'dev-b', null);
      await b.controller.start();
      final channel = await attachTo(b, a2);
      final peer = await _PeerProcess.start(a2, root);
      addTearDown(() => peer.process.kill());
      expect(await peer.send('deny dev-b'), 'denied');
      final watch = Stopwatch()..start();
      await channel.done.timeout(const Duration(seconds: 1));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(
        a2.controller.requesters.single.state,
        RemoteRequesterState.denied,
      );
      await peer.exit();
    });

    test('settings list the other process\'s links and the other process '
        'sees this one\'s', () async {
      final root = _root();
      final a1 = _window(server, 'dev-a', root);
      await a1.enable(sessionSync: true);
      await a1.untilAccepting();
      final b = _window(server, 'dev-b', null);
      await b.controller.start();
      final channel = await attachTo(b, a1);
      final peer = await _PeerProcess.start(a1, root);
      addTearDown(() => peer.process.kill());

      // This process's record, read by the other one.
      await waitUntil(() => a1.controller.inboundLinks.isNotEmpty);
      final ownLink = a1.controller.inboundLinks.single.linkId;
      List<Object?> records = const [];
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline)) {
        records = jsonDecode(await peer.send('instances')) as List<Object?>;
        if (records.isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final record = records.single as Map<String, Object?>;
      expect(record['instance_id'], a1.instanceId);
      expect(((record['links'] as List).single as Map)['link_id'], ownLink);

      // The other process's record, listed here.
      const otherInstance = 'OtherProcessInstance01';
      final foreign = RemoteInboundLinkView(
        linkId: fakeUuid(),
        instanceId: otherInstance,
        requesterDeviceId: 'dev-c',
        requesterName: 'Laptop',
        requesterPlatform: 'macos',
        keyFingerprint: 'SHA256:abc',
        authenticatedAt: DateTime.utc(2026, 12, 4, 9),
        pinVerified: true,
        tier: RemoteRequesterTier.strong,
        serverTerminated: false,
        channels: const [],
        grantId: 'g-1',
      );
      final written = await peer.send(
        'instance ${jsonEncode({
          'v': 1,
          'device_id': 'dev-a',
          'instance_id': otherInstance,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
          'links': [linkViewToJson(foreign)],
        })}',
      );
      expect(written, 'written');
      await waitUntil(
        () => a1.controller.inboundLinks.any(
          (view) => view.instanceId == otherInstance,
        ),
        timeout: const Duration(seconds: 2),
      );
      final listed = a1.controller.inboundLinks.firstWhere(
        (view) => view.instanceId == otherInstance,
      );
      expect(listed.linkId, foreign.linkId);
      expect(listed.requesterName, 'Laptop');
      await peer.exit();
      await channel.close();
    });
  });

  group('different devices never share state', () {
    test('settings, PIN and the election lock are per device', () async {
      final shared = _root();
      final a = _window(server, 'dev-a', shared);
      final c = _window(server, 'dev-c', _root());
      final d = _window(server, 'dev-d', shared);
      for (final device in [a, c, d]) {
        await device.enable();
        await device.untilAccepting();
      }
      // Each device elects its own primary.
      for (final device in [a, c, d]) {
        expect(
          server.primaryOf(device.deviceId)!.instanceId,
          device.instanceId,
        );
      }
      await a.controller.enablePin('123456');
      await a.controller.revokeDevice('dev-b');
      await a.controller.setDeviceName('Only A');
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      for (final other in [c, d]) {
        expect(other.controller.pinStatus.enabled, isFalse);
        expect(other.controller.requesters, isEmpty);
        expect(other.controller.deviceName, isNot('Only A'));
      }
      final scopes = Directory('$shared/remote-access-v1')
          .listSync()
          .map((e) => e.path)
          .toSet();
      expect(scopes, hasLength(2), reason: 'one scope directory per device');
      // Turning one device off leaves the other on the same root alone.
      await a.controller.setRemoteAccessEnabled(false);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(d.controller.remoteAccessEnabled, isTrue);
      expect(server.accepting('dev-d'), isTrue);
    });

    test('a restored settings file of another device reads as off', () async {
      final root = _root();
      final a = _window(server, 'dev-a', root);
      await a.enable();
      await a.controller.stop();
      final scopeDir = Directory('$root/remote-access-v1/${a.scopeName}');
      final settings = File('${scopeDir.path}/settings.json');
      final text = settings.readAsStringSync();
      expect(jsonDecode(text)['remote_access'], isTrue);
      // Same account, another device id: its scope differs, and copying the
      // file over does not switch Remote Access on there.
      final other = _window(server, 'dev-e', root);
      final otherDir = Directory('$root/remote-access-v1/${other.scopeName}')
        ..createSync(recursive: true);
      File('${otherDir.path}/settings.json').writeAsStringSync(text);
      await other.controller.start();
      expect(other.controller.remoteAccessEnabled, isFalse);
    });
  });
}
