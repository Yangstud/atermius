// RemoteAccessController against the fake server (design §7, §21.4, §23):
// control flow, offers and the accepting gate, link pairing, Remote Access
// off, Session Sync off, lock suspend, server grants and revocation.
import 'dart:async';
import 'dart:convert';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/link_frames.dart';
import 'package:aterm_client/remote_access/core/owner_election.dart';
import 'package:aterm_client/remote_access/core/remote_access_api.dart';
import 'package:aterm_client/remote_access/core/remote_access_controller.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/harness.dart';

final _devices = <TestDevice>[];

TestDevice _device(
  FakeRemoteServer server,
  String id, {
  String platform = 'linux',
  Set<String>? capabilities,
  Duration requesterLinger = const Duration(seconds: 30),
}) {
  final device = TestDevice(
    server,
    id,
    platform: platform,
    capabilities: capabilities,
    requesterLinger: requesterLinger,
  );
  _devices.add(device);
  return device;
}

Matcher _remoteError(String code) =>
    isA<RemoteAccessException>().having((e) => e.code, 'code', code);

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
  });

  /// A target with an echoing egress handler that allows every requester.
  Future<TestDevice> target({
    String id = 'dev-a',
    bool sessionSync = false,
    FakeSessionSource? sessions,
    Duration requesterLinger = const Duration(seconds: 30),
  }) async {
    final a = _device(server, id, requesterLinger: requesterLinger);
    a.controller
      ..registerHandler(EchoHandler(RemoteChannelKind.egressTcp))
      ..registerHandler(EchoHandler(RemoteChannelKind.attachTerminal));
    if (sessions != null) a.controller.sessionSource = sessions;
    a.host.allow = (_) async => true;
    await a.enable(sessionSync: sessionSync);
    await a.untilAccepting();
    return a;
  }

  Future<TestDevice> requester({String id = 'dev-b', String? platform}) async {
    final b = _device(server, id, platform: platform ?? 'linux');
    await b.controller.start();
    return b;
  }

  Future<RemoteChannel> egress(TestDevice from, TestDevice to) =>
      from.controller.openChannel(RemoteTargetRef(to.deviceId), {
        'kind': RemoteChannelKind.egressTcp,
        'host': '10.0.0.7',
        'port': 22,
      });

  group('control flow', () {
    test('hello, signed advert, then snapshot and diff updates', () async {
      final sessions = FakeSessionSource();
      final first = sessions.add();
      final a = await target(sessionSync: true, sessions: sessions);
      final control = a.control!;
      expect(control.primary, isTrue);
      expect(control.roles, {'target'});
      final advert = server.adverts['dev-a']!;
      expect(advert['format'], 'atermius-remote-advert-v1');
      expect(advert['remote_access'], isTrue);
      expect(advert['locked'], isFalse);
      expect(advert['account_id'], 'acc-1');
      expect(advert['device_id'], 'dev-a');
      final features = (advert['features'] as List).cast<String>();
      expect(features, [...features]..sort());
      expect(features, contains(RemoteFeature.egress));
      expect(
        server.advertSignatures['dev-a'],
        fakeAdvertSignature(advert),
        reason: 'the advert is signed by the C1 suite',
      );
      await waitUntil(
        () => control.framesOf('state.snapshot').isNotEmpty,
        reason: 'snapshot',
      );
      final snapshot = control.framesOf('state.snapshot').single;
      expect(
        (snapshot['sessions'] as List).single['session_id'],
        first.sessionId,
      );
      final second = sessions.add();
      sessions.remove(first.sessionId);
      await waitUntil(() => control.framesOf('state.update').isNotEmpty);
      final update = control.framesOf('state.update').single;
      expect(
        [for (final s in update['upsert'] as List) s['session_id']],
        [second.sessionId],
      );
      expect(update['remove'], [first.sessionId]);
      // The advert seq is persisted.
      final stored = await MemoryRemoteScopeStore.shared(
        a.scopeName,
        'dev-a',
      ).readSettings();
      expect(stored.advertSeq, advert['seq']);
    });

    test('STALE_ADVERT re-signs with current_seq + 1', () async {
      var stale = true;
      server.onRequest = (_, frame) {
        if (frame['type'] == 'advertise' && stale) {
          stale = false;
          return {'code': 'STALE_ADVERT', 'current_seq': 40};
        }
        return null;
      };
      final a = await target();
      expect(server.adverts['dev-a']!['seq'], 41);
      final stored = await MemoryRemoteScopeStore.shared(
        a.scopeName,
        'dev-a',
      ).readSettings();
      expect(stored.advertSeq, 41);
    });

    test(
      'a rejected advert is not retried in a loop on that connection',
      () async {
        // Each attempt writes settings.json (seq + 1) and the settings watch
        // schedules the next one: a refused advert must stop that cycle.
        final refusals = <FakeControlConnection, int>{};
        server.onRequest = (connection, frame) {
          if (frame['type'] != 'advertise') return null;
          refusals[connection] = (refusals[connection] ?? 0) + 1;
          return {'code': 'NOT_PRIMARY'};
        };
        final a = _device(server, 'dev-a');
        a.controller.registerHandler(EchoHandler(RemoteChannelKind.egressTcp));
        await a.enable();
        int total() => refusals.values.fold(0, (a, b) => a + b);
        await waitUntil(() => refusals.isNotEmpty);
        await Future<void>.delayed(const Duration(seconds: 1));
        final settled = total();
        // At most one attempt per distinct advert content while enabling.
        expect(settled, lessThanOrEqualTo(4));
        await Future<void>.delayed(const Duration(seconds: 2));
        // Before the fix: hundreds more within these 2 s.
        expect(total(), settled);
        // A new connection advertises again (and succeeds now).
        server.onRequest = null;
        for (final control in server.controlsOf('dev-a')) {
          await control.socket.close(1011);
        }
        await a.untilAccepting();
        expect(server.adverts['dev-a'], isNotNull);
      },
    );

    test('a device-name change re-advertises with a higher seq', () async {
      final a = await target();
      final seq = server.adverts['dev-a']!['seq'] as int;
      await a.controller.setDeviceName('Studio');
      await waitUntil(
        () => server.adverts['dev-a']!['device_name'] == 'Studio',
      );
      expect(server.adverts['dev-a']!['seq'], greaterThan(seq));
      expect(
        () => a.controller.setDeviceName('bad\u0007name'),
        throwsFormatException,
      );
    });

    test('device activity reports the Settings name once the scope is open, '
        'whether Remote Access is on or off', () async {
      final a = _device(server, 'dev-a');
      expect(a.controller.activityDeviceName, isNull, reason: 'no scope');
      await a.controller.start();
      expect(a.controller.activityDeviceName, a.controller.deviceName);
      await a.controller.setDeviceName('Studio');
      expect(a.controller.remoteAccessEnabled, isFalse);
      expect(a.controller.activityDeviceName, 'Studio');
    });

    test('Remote Access off by default: no control socket and no '
        'advert', () async {
      final a = _device(server, 'dev-a');
      await a.controller.start();
      await pump();
      expect(a.controller.remoteAccessEnabled, isFalse);
      expect(server.controlTicketCount, 0);
      expect(a.controller.connectionState, RemoteAccessConnectionState.off);
    });

    test('unavailable reasons', () async {
      final noCapability = _device(server, 'dev-x', capabilities: {});
      await noCapability.controller.start();
      expect(
        noCapability.controller.unavailableReason,
        RemoteErrorCode.disabled,
      );
      expect(
        noCapability.controller.setRemoteAccessEnabled(true),
        throwsA(_remoteError(RemoteErrorCode.disabled)),
      );

      final web = _device(server, 'dev-w', platform: 'web');
      await web.controller.start();
      expect(
        web.controller.unavailableReason,
        RemoteErrorCode.platformUnsupported,
      );
      expect(web.controller.requesterAvailable, isTrue);

      final signedOut = _device(server, 'dev-y');
      signedOut.host.signedIn = false;
      await signedOut.controller.start();
      expect(signedOut.controller.unavailableReason, RemoteErrorCode.noAccount);

      final noSuite = RemoteAccessController(
        host: FakeHost(deviceIdValue: 'dev-z', server: server),
        apiFactory: (_) => server.api('dev-z'),
        connector: server.connector('dev-z'),
        connectivity: const Stream.empty(),
      );
      addTearDown(noSuite.dispose);
      await noSuite.start();
      expect(noSuite.unavailableReason, RemoteErrorCode.platformUnsupported);
      expect(
        noSuite.openChannel(const RemoteTargetRef('dev-a'), const {
          'kind': 'egress.tcp',
        }),
        throwsA(_remoteError(RemoteErrorCode.platformUnsupported)),
      );
    });

    test('remote-device UIs opening and closing never reconnect a target: '
        'the requester role is a subscription on the open socket', () async {
      final a = await target(
        requesterLinger: const Duration(milliseconds: 300),
      );
      final control = a.control!;
      final hellos = server.helloCount;
      final tickets = server.controlTicketCount;
      // The host editor, the iOS picker row and the Remote devices sheet
      // each subscribe in initState and cancel in dispose.
      for (var i = 0; i < 6; i++) {
        final subscription = a.controller.directory.subscribe();
        await pump();
        subscription.cancel();
        await pump();
      }
      expect(server.helloCount, hellos, reason: 'no new hello');
      expect(server.controlTicketCount, tickets, reason: 'no new ticket');
      expect(control.closed, isFalse);
      expect(server.accepting('dev-a'), isTrue);
      expect(control.framesOf('subscribe'), hasLength(1));
      expect(control.framesOf('unsubscribe'), isEmpty, reason: 'lingering');
      // After the linger the socket unsubscribes, still without
      // reconnecting.
      await waitUntil(() => control.framesOf('unsubscribe').isNotEmpty);
      expect(server.helloCount, hellos);
      expect(control.closed, isFalse);
      expect(server.accepting('dev-a'), isTrue);
      // A later UI subscribes the same socket again.
      final again = a.controller.directory.subscribe();
      addTearDown(again.cancel);
      await waitUntil(() => control.framesOf('subscribe').length == 2);
      expect(server.helloCount, hellos);
    });

    test('a requester-only socket lingers after the last UI closes, then '
        'closes', () async {
      final b = _device(
        server,
        'dev-b',
        requesterLinger: const Duration(milliseconds: 300),
      );
      await b.controller.start();
      for (var i = 0; i < 4; i++) {
        final subscription = b.controller.directory.subscribe();
        await waitUntil(() => b.control != null);
        subscription.cancel();
        await pump();
      }
      expect(server.helloCount, 1, reason: 'one socket for every UI');
      final control = b.control!;
      expect(control.roles, {'requester'});
      expect(control.framesOf('subscribe'), hasLength(1));
      await waitUntil(() => control.closed, reason: 'closed after the linger');
      expect(server.controlsOf('dev-b'), isEmpty);
    });

    test('a lock drops the requester role at once', () async {
      final b = _device(server, 'dev-b');
      await b.controller.start();
      final subscription = b.controller.directory.subscribe();
      addTearDown(subscription.cancel);
      await waitUntil(() => b.control != null);
      final control = b.control!;
      b.host.lock();
      await waitUntil(() => control.closed);
    });

    test('connectivity change reconnects without waiting', () async {
      final a = await target();
      server.onControlTicket = () =>
          throw const RemoteAccessException(RemoteErrorCode.internal);
      await a.control!.socket.close(1011);
      await waitUntil(() => server.controlTicketCount >= 2);
      await pump();
      server.onControlTicket = null;
      final before = server.helloCount;
      a.connectivity.add(null);
      await waitUntil(
        () => server.helloCount > before,
        timeout: const Duration(milliseconds: 500),
        reason: 'reconnect at once',
      );
    });
  });

  group('offers and the accepting gate', () {
    test('a requester-only device declines offers with '
        'REMOTE_ACCESS_OFF', () async {
      final a = _device(server, 'dev-a');
      await a.controller.start();
      final subscription = a.controller.directory.subscribe();
      addTearDown(subscription.cancel);
      await waitUntil(() => a.control != null);
      expect(a.control!.roles, {'requester'});
      final offer = server.offerScriptedLink('dev-a', 'dev-b');
      // Not primary-target: offer through the requester socket anyway.
      await waitUntil(() => offer.declined != null);
      expect(offer.declined, RemoteErrorCode.remoteAccessOff);
    });

    test('a denied requester is declined with PEER_DENIED', () async {
      final a = await target();
      await a.controller.revokeDevice('dev-b');
      final offer = server.offerScriptedLink('dev-a', 'dev-b');
      await waitUntil(() => offer.declined != null);
      expect(offer.declined, RemoteErrorCode.peerDenied);
      expect(a.controller.requesters.single.state, RemoteRequesterState.denied);
      // The requester learns it at once (4403), not after the pairing
      // timeout.
      final b = await requester();
      await expectLater(
        egress(b, a),
        throwsA(isA<RemoteAccessException>()),
      ).timeout(const Duration(seconds: 3));
    });

    test('malformed offers are ignored', () async {
      final a = await target();
      a.control!.send({
        'type': 'link.offer',
        'link_id': 'not-a-uuid',
        'ticket': fakeTicket(),
        'requester': {'device_id': 'dev-b'},
        'terminator': 'device',
      });
      await pump();
      expect(a.control!.framesOf('link.decline'), isEmpty);
      expect(server.links, isEmpty);
    });
  });

  group('links', () {
    test('pairing, approval, CTRL grant and echo through the sealed '
        'link', () async {
      final a = await target();
      final b = await requester();
      final channel = await egress(b, a);
      final reply = channel.data.first;
      await channel.send(utf8.encode('ping'));
      expect(utf8.decode(await reply), 'ping');
      expect(a.host.allowRequests.single.deviceId, 'dev-b');
      expect(
        a.controller.requesters.single.state,
        RemoteRequesterState.allowed,
      );
      expect(b.suite!.acceptedGrants, hasLength(1));
      final link = server.links.values.single;
      // After the handshake every frame is sealed: no plaintext on the wire.
      final data = link.requesterFrames.where(
        (f) => f.type == LinkFrameType.data,
      );
      expect(data, isNotEmpty);
      for (final frame in data) {
        expect(utf8.decode(frame.body, allowMalformed: true), isNot('ping'));
      }
      final views = a.controller.inboundLinks;
      expect(views.single.requesterDeviceId, 'dev-b');
      expect(views.single.instanceId, a.instanceId);
      expect(views.single.channels.single.kind, RemoteChannelKind.egressTcp);
      expect(a.host.notices, hasLength(1), reason: 'connected notice once');
      // A second channel reuses the link.
      final second = await egress(b, a);
      expect(server.links, hasLength(1));
      await second.close();
    });

    test('a requester that never advertised (Remote Access off) is named '
        'from the handshake, as in Active Remote Sessions', () async {
      final a = await target();
      a.suite!.peerNames['dev-b'] = 'Laptop B';
      final b = await requester();
      expect(a.controller.requesterName('dev-b'), isNull, reason: 'unknown');
      final channel = await egress(b, a);
      addTearDown(channel.close);
      expect(b.controller.remoteAccessEnabled, isFalse);
      expect(a.controller.directory.device('dev-b'), isNull, reason: 'no advert');
      expect(a.controller.requesterName('dev-b'), 'Laptop B');
      expect(a.controller.inboundLinks.single.requesterName, 'Laptop B');
      expect(a.controller.requesterName('dev-x'), isNull);
    });

    test('Active Remote Sessions name the saved Host of an egress channel, '
        'resolved on the target; an unsaved one shows host:port', () async {
      final a = await target();
      a.host.savedHosts['10.0.0.7:22'] = 'Lab server';
      final b = await requester();
      final saved = await egress(b, a);
      final quick = await b.controller.openChannel(
        RemoteTargetRef(a.deviceId),
        {
          'kind': RemoteChannelKind.egressTcp,
          'host': '10.0.0.8',
          'port': 2222,
          'protocol': 'ssh',
        },
      );
      await waitUntil(
        () => a.controller.inboundLinks.single.channels.length == 2,
        reason: 'both channels listed',
      );
      final labels = {
        for (final channel in a.controller.inboundLinks.single.channels)
          channel.hostLabel,
      };
      expect(labels, {'Lab server', '10.0.0.8:2222'});
      await saved.close();
      await quick.close();
    });

    test('opening a channel to itself is a loop; an unknown device is '
        'not found; an offline device is offline', () async {
      final a = await target();
      expect(egress(a, a), throwsA(_remoteError(RemoteErrorCode.loop)));
      final b = await requester();
      expect(
        b.controller.openChannel(const RemoteTargetRef('dev-q'), const {
          'kind': 'egress.tcp',
        }),
        throwsA(_remoteError(RemoteErrorCode.deviceNotFound)),
      );
      await a.controller.stop();
      await b.controller.directory.refresh();
      expect(
        egress(b, a),
        throwsA(
          isA<RemoteAccessException>().having(
            (e) => e.code,
            'code',
            anyOf(
              RemoteErrorCode.targetOffline,
              RemoteErrorCode.remoteAccessOff,
            ),
          ),
        ),
      );
    });

    test('revokeDevice closes the link with PEER_DENIED', () async {
      final a = await target();
      final b = await requester();
      final channel = await egress(b, a);
      await a.controller.revokeDevice('dev-b');
      expect(await channel.done.timeout(const Duration(seconds: 1)), isNotNull);
      expect(a.controller.inboundLinks, isEmpty);
      expect(a.suite!.linkSecurity.grants.active, isEmpty);
    });

    test('revokeAll bumps the epoch and closes every link', () async {
      final a = await target();
      final b = await requester();
      final channel = await egress(b, a);
      await a.controller.revokeAll();
      await channel.done.timeout(const Duration(seconds: 1));
      final stored = await MemoryRemoteScopeStore.shared(
        a.scopeName,
        'dev-a',
      ).readSettings();
      expect(stored.revocationEpoch, 1);
      expect(
        stored.requesters['dev-b']?.state,
        RemoteRequesterStateName.denied,
      );
    });

    test('a PIN change revokes every grant and link', () async {
      final a = await target();
      final b = await requester();
      final channel = await egress(b, a);
      await a.controller.enablePin('123456');
      await channel.done.timeout(const Duration(seconds: 1));
      expect(a.controller.pinStatus.enabled, isTrue);
      expect(a.suite!.linkSecurity.grants.revokeAllCount, greaterThan(0));
      // The new advert says pin_required, so a requester must use a PIN.
      await waitUntil(() => server.adverts['dev-a']!['pin_required'] == true);
      b.host.pin = (_, request) async => '123456';
      final again = await egress(b, a);
      expect(again.id, isPositive);
    });

    test('a temporary PIN lockout is advertised while it lasts, so '
        'requesters show it, and is no hard lock for them', () async {
      final a = await target();
      final b = await requester();
      await a.controller.enablePin('123456');
      await waitUntil(() => server.adverts['dev-a']!['pin_required'] == true);
      expect(server.adverts['dev-a']!['pin_locked'], isFalse);
      // Five wrong PINs: pin.json says locked for a while (no new
      // generation, so no grant is revoked).
      await a.suite!.pinStore.update(
        (record) => record.lockedTill(
          DateTime.now().add(const Duration(milliseconds: 1500)),
        ),
      );
      await waitUntil(
        () => server.adverts['dev-a']!['pin_locked'] == true,
        reason: 'the lockout is advertised',
      );
      expect(a.controller.pinStatus.state, RemotePinState.locked);
      await b.controller.directory.refresh();
      final locked = b.controller.directory.device('dev-a')!;
      expect(locked.pinLocked, isTrue);
      expect(locked.availability, RemoteDeviceAvailability.pinLocked);
      // The requester asks; the target says it is a temporary lock.
      b.host.pin = (_, request) async => '123456';
      await expectLater(
        egress(b, a),
        throwsA(_remoteError(RemoteErrorCode.pinLocked)),
      );
      // It ends without pin.json changing: the target notices by itself.
      await waitUntil(
        () => server.adverts['dev-a']!['pin_locked'] == false,
        timeout: const Duration(seconds: 5),
        reason: 'the end of the lockout is advertised',
      );
      expect(a.controller.pinStatus.state, RemotePinState.on);
      await b.controller.directory.refresh();
      expect(
        b.controller.directory.device('dev-a')!.availability,
        RemoteDeviceAvailability.available,
      );
      final channel = await egress(b, a);
      await channel.close();
    });

    test('PIN management checks the current PIN or the account '
        'password', () async {
      final a = await target();
      await a.controller.enablePin('123456');
      expect(
        a.controller.changePin('000000', '654321'),
        throwsA(_remoteError(RemoteErrorCode.pinInvalid)),
      );
      await a.controller.changePin('123456', '654321');
      expect(
        a.controller.disablePin(accountPassword: 'wrong'),
        throwsA(_remoteError(RemoteErrorCode.passwordInvalid)),
      );
      expect(() => a.controller.disablePin(), throwsArgumentError);
      await a.controller.disablePin(accountPassword: a.host.password);
      expect(a.controller.pinStatus.enabled, isFalse);
    });

    test('disconnectLink closes one link; the grant survives', () async {
      final a = await target();
      final b = await requester();
      final channel = await egress(b, a);
      final linkId = a.controller.inboundLinks.single.linkId;
      await a.controller.disconnectLink(linkId);
      await channel.done.timeout(const Duration(seconds: 1));
      expect(a.suite!.linkSecurity.grants.active, hasLength(1));
    });

    test('peer.revoked from the server closes that device\'s links', () async {
      final a = await target();
      final b = await requester();
      final channel = await egress(b, a);
      a.control!.send({'type': 'peer.revoked', 'device_id': 'dev-b'});
      await channel.done.timeout(const Duration(seconds: 1));
      expect(a.controller.inboundLinks, isEmpty);
    });
  });

  group('Remote Access off (§7.3)', () {
    test('closes inbound links, clears state and declines offers within '
        'one event-loop turn; Session Sync goes off with it', () async {
      final sessions = FakeSessionSource()..add();
      final a = await target(sessionSync: true, sessions: sessions);
      final control = a.control!;
      await waitUntil(() => control.framesOf('state.snapshot').isNotEmpty);
      final b = await requester();
      final channel = await egress(b, a);
      final link = server.links.values.single;
      final clientControl = control.socket.peer;
      final sentBefore = clientControl.sentText.length;

      final off = a.controller.setRemoteAccessEnabled(false);
      // Same turn: nothing has been awaited yet.
      expect(link.target!.closed, isTrue, reason: 'inbound link closed');
      expect(a.controller.inboundLinks, isEmpty);
      expect(a.controller.remoteAccessEnabled, isFalse);
      expect(a.suite!.linkSecurity.grants.active, isEmpty);
      final sentNow = clientControl.sentText.skip(sentBefore).map(jsonDecode);
      expect(sentNow.map((f) => f['type']), contains('state.clear'));

      final offer = server.offerScriptedLink('dev-a', 'dev-c');
      await off;
      await waitUntil(() => offer.declined != null);
      expect(offer.declined, RemoteErrorCode.remoteAccessOff);
      expect(await channel.done, isNotNull);
      expect(server.adverts['dev-a']!['remote_access'], isFalse);
      final stored = await MemoryRemoteScopeStore.shared(
        a.scopeName,
        'dev-a',
      ).readSettings();
      expect(stored.remoteAccess, isFalse);
      expect(stored.sessionSync, isFalse);
      // The target role is dropped after the off advert.
      await waitUntil(() => server.controlsOf('dev-a').isEmpty);
    });

    test('Session Sync off sends state.clear and ends attach channels '
        'only', () async {
      final sessions = FakeSessionSource();
      final session = sessions.add();
      final a = await target(sessionSync: true, sessions: sessions);
      final control = a.control!;
      await waitUntil(() => control.framesOf('state.snapshot').isNotEmpty);
      final b = await requester();
      final plain = await egress(b, a);
      final attach = await b.controller.openChannel(
        const RemoteTargetRef('dev-a'),
        {
          'kind': RemoteChannelKind.attachTerminal,
          'session_id': session.sessionId,
          'mode': 'view',
        },
      );
      final sentBefore = control.socket.peer.sentText.length;
      final syncOff = a.controller.setSessionSyncEnabled(false);
      final sent = control.socket.peer.sentText
          .skip(sentBefore)
          .map((text) => jsonDecode(text)['type']);
      expect(sent, contains('state.clear'));
      await syncOff;
      expect(await attach.done.timeout(const Duration(seconds: 1)), isNotNull);
      var plainOpen = true;
      unawaited(plain.done.then((_) => plainOpen = false));
      await pump();
      expect(plainOpen, isTrue);
      expect(a.controller.remoteAccessEnabled, isTrue);
      await waitUntil(() => server.adverts['dev-a']!['session_sync'] == false);
      // No state frames while Session Sync is off.
      final updates = control.framesOf('state.update').length;
      sessions.add();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(control.framesOf('state.update').length, updates);
    });
  });

  group('lock (§7.3b)', () {
    test('links close within 1 s, the server sees locked:true then a '
        'closed socket, settings stay, unlock re-advertises', () async {
      final sessions = FakeSessionSource()..add();
      final a = await target(sessionSync: true, sessions: sessions);
      final control = a.control!;
      await waitUntil(() => control.framesOf('state.snapshot').isNotEmpty);
      final b = await requester();
      final channel = await egress(b, a);
      final seq = server.adverts['dev-a']!['seq'] as int;
      final watch = Stopwatch()..start();
      a.host.lock();
      expect(a.controller.inboundLinks, isEmpty, reason: 'same turn');
      await channel.done.timeout(const Duration(seconds: 1));
      await waitUntil(
        () => control.closed,
        timeout: const Duration(milliseconds: 1500),
        reason: 'control socket closed',
      );
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1500)));
      final types = [for (final f in control.frames) f['type']];
      final lockedAdvert = control.framesOf('advertise').last;
      expect((lockedAdvert['advert'] as Map)['locked'], isTrue);
      expect(
        types.lastIndexOf('state.clear'),
        greaterThan(types.lastIndexOf('state.snapshot')),
      );
      expect(server.adverts['dev-a']!['locked'], isTrue);
      expect(a.controller.connectionState, RemoteAccessConnectionState.locked);
      final stored = await MemoryRemoteScopeStore.shared(
        a.scopeName,
        'dev-a',
      ).readSettings();
      expect(stored.remoteAccess, isTrue);
      expect(stored.sessionSync, isTrue);
      expect(a.controller.remoteAccessEnabled, isTrue);

      a.host.unlock();
      await a.untilAccepting();
      final advert = server.adverts['dev-a']!;
      expect(advert['locked'], isFalse);
      expect(advert['seq'], greaterThan(seq + 1));
      final again = await egress(b, a);
      expect(again.id, isPositive);
    });

    test('an offer during the 1 s network window is declined with '
        'DEVICE_LOCKED', () async {
      final a = await target();
      server.dropRequest = (_, frame) =>
          frame['type'] == 'advertise' &&
          (frame['advert'] as Map)['locked'] == true;
      final control = a.control!;
      a.host.lock();
      final offer = server.offerScriptedLink('dev-a', 'dev-b');
      await waitUntil(() => offer.declined != null);
      expect(offer.declined, RemoteErrorCode.deviceLocked);
      await waitUntil(
        () => control.closed,
        timeout: const Duration(milliseconds: 1500),
      );
    });

    test('unlocking while the suspend is still running reconnects '
        'afterwards', () async {
      final a = await target();
      server.dropRequest = (_, frame) =>
          frame['type'] == 'advertise' &&
          (frame['advert'] as Map)['locked'] == true;
      final hellos = server.helloCount;
      a.host.lock();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      a.host.unlock();
      server.dropRequest = null;
      await waitUntil(
        () => server.helloCount > hellos && server.accepting('dev-a'),
        timeout: const Duration(seconds: 3),
        reason: 'accepting again after the 1 s budget',
      );
      expect(server.adverts['dev-a']!['locked'], isFalse);
    });

    test('requests while locked fail with DEVICE_LOCKED', () async {
      final a = await target();
      final b = await requester();
      b.host.lock();
      await pump();
      expect(egress(b, a), throwsA(_remoteError(RemoteErrorCode.deviceLocked)));
      expect(
        b.controller.setRemoteAccessEnabled(true),
        throwsA(_remoteError(RemoteErrorCode.deviceLocked)),
      );
    });
  });

  group('server-terminated links (Web requester)', () {
    test('a limited Web grant gets a one-use token; the server bridge '
        'opens exactly one egress.tcp to the token target', () async {
      final a = _device(server, 'dev-a');
      final handler = EchoHandler(RemoteChannelKind.egressTcp);
      a.controller.registerHandler(handler);
      await a.enable();
      await a.controller.enablePin('123456');
      await a.untilAccepting();
      await waitUntil(() => server.adverts['dev-a']!['pin_required'] == true);
      final w = await requester(id: 'dev-w', platform: 'web');
      w.host.pin = (_, request) async => '123456';
      final token = await w.controller.requestServerGrant(
        const RemoteTargetRef('dev-a'),
        protocol: 'rdp',
        host: '10.1.2.3',
        port: 3389,
      );
      expect(isRemoteTicket(token), isTrue);
      expect(
        a.controller.inboundLinks.single.tier,
        RemoteRequesterTier.limited,
      );
      final bridge = server.offerServerLink('dev-a', 'dev-w');
      await waitUntil(() => bridge.linked);
      final peer = bridge.serverPeer!;
      peer.sendJson(LinkFrameType.hello, 0, {
        'msg': 'server_open',
        'v': 1,
        'link_id': bridge.linkId,
        'token': token,
        'on_behalf_of': 'dev-w',
        'protocol': 'rdp',
      });
      final ok = await peer.next((f) => f.type == LinkFrameType.hello);
      expect(decodeJsonBody(ok.body)['msg'], 'server_ok');
      peer.sendJson(LinkFrameType.open, 1, {
        'kind': 'egress.tcp',
        'window': 65536,
      });
      await peer.next((f) => f.type == LinkFrameType.accept);
      final open = handler.opens.single;
      expect(open.serverTerminated, isTrue);
      expect(open.serverGrant!.host, '10.1.2.3');
      expect(open.serverGrant!.port, 3389);
      // A spawn.console OPEN on the bridge is refused and ends it.
      peer.sendJson(LinkFrameType.open, 3, {
        'kind': 'spawn.console',
        'window': 65536,
      });
      final reject = await peer.next((f) => f.type == LinkFrameType.reject);
      expect(decodeJsonBody(reject.body)['code'], 'UNSUPPORTED_KIND');
      expect(await peer.closed, 4400);
      // The token was used once.
      final replay = server.offerServerLink('dev-a', 'dev-w');
      await waitUntil(() => replay.linked);
      replay.serverPeer!.sendJson(LinkFrameType.hello, 0, {
        'msg': 'server_open',
        'v': 1,
        'link_id': replay.linkId,
        'token': token,
        'on_behalf_of': 'dev-w',
        'protocol': 'rdp',
      });
      final refused = await replay.serverPeer!.next(
        (f) => f.type == LinkFrameType.hello,
      );
      expect(
        decodeJsonBody(refused.body)['code'],
        RemoteErrorCode.serverGrantInvalid,
      );
    });

    test('native requesters cannot ask for server grants', () async {
      final a = await target();
      final b = await requester();
      expect(
        b.controller.requestServerGrant(
          RemoteTargetRef(a.deviceId),
          protocol: 'rdp',
          host: '10.0.0.1',
          port: 3389,
        ),
        throwsA(_remoteError(RemoteErrorCode.platformUnsupported)),
      );
    });

    test('a server_open on a device link offer is refused', () async {
      await target();
      final offer = server.offerScriptedLink('dev-a', 'dev-b');
      await waitUntil(() => offer.linked);
      final peer = offer.serverPeer!;
      peer.sendJson(LinkFrameType.hello, 0, {
        'msg': 'server_open',
        'v': 1,
        'link_id': offer.linkId,
        'token': fakeTicket(),
        'on_behalf_of': 'dev-b',
        'protocol': 'rdp',
      });
      final reject = await peer.next((f) => f.type == LinkFrameType.hello);
      expect(decodeJsonBody(reject.body)['code'], 'PROTOCOL_ERROR');
      expect(await peer.closed, 4400);
    });
  });

  test('a fully idle target and link send no application frames for '
      '10 minutes (fake clock)', () {
    fakeAsync((async) {
      MemoryRemoteScopeStore.resetAll();
      FakeSuiteFactory.reset();
      final fake = FakeRemoteServer();
      final a = TestDevice(fake, 'dev-a');
      a.controller.registerHandler(EchoHandler(RemoteChannelKind.egressTcp));
      a.host.allow = (_) async => true;
      final b = TestDevice(fake, 'dev-b');
      a.enable();
      async.elapse(const Duration(seconds: 2));
      expect(fake.accepting('dev-a'), isTrue);
      b.controller.start();
      async.elapse(const Duration(seconds: 1));
      RemoteChannel? channel;
      b.controller
          .openChannel(const RemoteTargetRef('dev-a'), const {
            'kind': 'egress.tcp',
            'host': 'h',
            'port': 22,
          })
          .then((value) => channel = value);
      async.elapse(const Duration(seconds: 2));
      expect(channel, isNotNull);
      final control = a.control!;
      final link = fake.links.values.single;
      final controlSent = control.socket.peer.sentText.length;
      final requesterSent = link.requester!.peer.sentBytes.length;
      final targetSent = link.target!.peer.sentBytes.length;
      final hellos = fake.helloCount;
      async.elapse(const Duration(minutes: 10));
      expect(control.socket.peer.sentText.length, controlSent);
      expect(link.requester!.peer.sentBytes.length, requesterSent);
      expect(link.target!.peer.sentBytes.length, targetSent);
      expect(fake.helloCount, hellos);
      expect(control.closed, isFalse);
      a.controller.dispose();
      b.controller.dispose();
      async.elapse(const Duration(seconds: 30));
    });
  });

  test('MemoryOwnerElection: one owner per scope key', () async {
    final first = MemoryOwnerElection('k');
    final second = MemoryOwnerElection(
      'k',
      retry: const Duration(milliseconds: 20),
    );
    first.start();
    second.start();
    expect(first.isOwner, isTrue);
    expect(second.isOwner, isFalse);
    await first.stop();
    await waitUntil(() => second.isOwner);
    await second.stop();
  });
}
