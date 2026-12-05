// Control socket client (protocol §6, design §7.1): hello, requests,
// close codes, backoff and the idle rule, on a fake clock.
import 'dart:async';
import 'dart:math';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/control_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

const _instance = 'AAAAAAAAAAAAAAAAAAAAAA';

class _Rig {
  _Rig({int seed = 3}) {
    client = RemoteControlClient(
      api: server.api('dev-a'),
      connector: server.connector('dev-a'),
      instanceId: _instance,
      clientInfo: () => {'platform': 'linux', 'version': 'test'},
      deviceName: () => 'Desk',
      refreshSession: () async => refreshes++,
      random: Random(seed),
      onWelcome: (_) => welcomes++,
      onFrame: frames.add,
      onStopped: stops.add,
    );
  }

  final server = FakeRemoteServer()..addDevice('dev-a');
  late final RemoteControlClient client;
  int refreshes = 0;
  int welcomes = 0;
  final frames = <Map<String, Object?>>[];
  final stops = <int>[];

  FakeControlConnection get control => server.controlsOf('dev-a').single;
}

const _target = RemoteControlConfig(primary: true, roles: {'target'});

void main() {
  test('hello carries v, ticket, instance id, primary, sorted roles, '
      'client and device name; then requests are acked', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(
        const RemoteControlConfig(
          primary: false,
          roles: {'target', 'requester'},
        ),
      );
      async.flushMicrotasks();
      expect(rig.client.phase, RemoteControlPhase.online);
      expect(rig.welcomes, 1);
      final hello = rig.control.hello!;
      expect(hello['v'], 1);
      expect(hello['instance_id'], _instance);
      expect(hello['primary'], false);
      expect(hello['roles'], ['requester', 'target']);
      expect(hello['client'], {'platform': 'linux', 'version': 'test'});
      expect(hello['device_name'], 'Desk');
      expect(isRemoteTicketLike(hello['ticket']), isTrue);

      var acked = false;
      rig.client
          .request({
            'type': 'subscribe',
            'topics': ['devices'],
          })
          .then((_) => acked = true);
      async.flushMicrotasks();
      expect(acked, isTrue);
      expect(rig.control.frames.single['id'], isA<String>());
    });
  });

  test('hello announces the configuration current when it is sent, not '
      'the one from before the ticket was fetched', () {
    fakeAsync((async) {
      final rig = _Rig();
      var reconfigured = false;
      rig.server.onControlTicket = () {
        if (reconfigured) return;
        reconfigured = true;
        // The owner election finishes while the ticket is being fetched.
        rig.client.configure(
          const RemoteControlConfig(
            primary: true,
            roles: {'target', 'requester'},
          ),
        );
      };
      rig.client.configure(
        const RemoteControlConfig(primary: false, roles: {'requester'}),
      );
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 5));
      expect(reconfigured, isTrue);
      expect(rig.client.phase, RemoteControlPhase.online);
      final hello = rig.server.controlsOf('dev-a').last.hello!;
      expect(hello['primary'], isTrue);
      expect(hello['roles'], ['requester', 'target']);
      expect(rig.server.controlsOf('dev-a'), hasLength(1));
    });
  });

  test('error answers surface code and current_seq', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.server.onRequest = (_, frame) => {
        'code': 'STALE_ADVERT',
        'current_seq': 41,
      };
      rig.client.configure(_target);
      async.flushMicrotasks();
      Object? error;
      rig.client
          .request({'type': 'advertise'})
          .catchError((Object e) => error = e);
      async.flushMicrotasks();
      expect(
        error,
        isA<RemoteControlError>()
            .having((e) => e.code, 'code', 'STALE_ADVERT')
            .having((e) => e.currentSeq, 'currentSeq', 41),
      );
    });
  });

  test('server frames other than ack/error reach onFrame', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      rig.control.send({'type': 'device.removed', 'device_id': 'dev-b'});
      async.flushMicrotasks();
      expect(rig.frames.single['type'], 'device.removed');
    });
  });

  test('a dropped socket reconnects after 1..2 s, a failing ticket backs '
      'off with growing jittered delays capped at 61 s', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      expect(rig.server.helloCount, 1);
      unawaited(rig.control.socket.close(1011));
      async.flushMicrotasks();
      expect(rig.client.phase, RemoteControlPhase.waiting);
      async.elapse(const Duration(milliseconds: 990));
      expect(rig.server.helloCount, 1);
      async.elapse(const Duration(milliseconds: 1020));
      expect(rig.server.helloCount, 2);

      final attempts = <DateTime>[];
      rig.server.onControlTicket = () {
        attempts.add(async.getClock(DateTime.utc(2026)).now());
        throw const RemoteAccessException(RemoteErrorCode.internal);
      };
      unawaited(rig.control.socket.close(1011));
      async.elapse(const Duration(minutes: 12));
      expect(attempts.length, greaterThan(10));
      for (var i = 1; i < attempts.length; i++) {
        final gap = attempts[i].difference(attempts[i - 1]);
        // Attempt i follows i failures in a row (the first close counted).
        final ceiling = min(60, 1 << min(i, 6));
        expect(gap, greaterThanOrEqualTo(const Duration(seconds: 1)));
        expect(gap, lessThanOrEqualTo(Duration(seconds: 1 + ceiling)));
      }
    });
  });

  test('backoff ceiling and jitter', () {
    final client = _Rig(seed: 9).client;
    for (var n = 0; n < 12; n++) {
      for (var i = 0; i < 50; i++) {
        final delay = client.backoffDelay(n);
        expect(delay, greaterThanOrEqualTo(const Duration(seconds: 1)));
        expect(
          delay,
          lessThanOrEqualTo(Duration(seconds: 1 + min(60, 1 << min(n, 6)))),
        );
      }
    }
  });

  for (final code in [4409, 4403]) {
    test('close $code stops for good', () {
      fakeAsync((async) {
        final rig = _Rig();
        rig.client.configure(_target);
        async.flushMicrotasks();
        unawaited(rig.control.socket.close(code));
        async.flushMicrotasks();
        expect(rig.client.phase, RemoteControlPhase.stopped);
        expect(rig.stops, [code]);
        async.elapse(const Duration(minutes: 10));
        expect(rig.server.controlTicketCount, 1);
        expect(rig.server.helloCount, 1);
      });
    });
  }

  test('a second socket with the same instance id gets 4409', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      final other = RemoteControlClient(
        api: rig.server.api('dev-a'),
        connector: rig.server.connector('dev-a'),
        instanceId: _instance,
        clientInfo: () => const {},
        deviceName: () => null,
        refreshSession: () async {},
      );
      other.configure(_target);
      async.flushMicrotasks();
      expect(rig.client.phase, RemoteControlPhase.stopped);
      expect(rig.stops, [4409]);
      expect(other.phase, RemoteControlPhase.online);
    });
  });

  test('4429 waits at least 30 s', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      unawaited(rig.control.socket.close(4429));
      async.elapse(const Duration(seconds: 29));
      expect(rig.server.helloCount, 1);
      async.elapse(const Duration(seconds: 33));
      expect(rig.server.helloCount, 2);
    });
  });

  test('a RATE_LIMITED ticket honours retry_after', () {
    fakeAsync((async) {
      final rig = _Rig();
      var calls = 0;
      rig.server.onControlTicket = () {
        if (calls++ == 0) {
          throw const RemoteAccessException(
            RemoteErrorCode.rateLimited,
            retryAfter: Duration(seconds: 20),
          );
        }
      };
      rig.client.configure(_target);
      async.elapse(const Duration(seconds: 19));
      expect(rig.server.helloCount, 0);
      async.elapse(const Duration(seconds: 3));
      expect(rig.server.helloCount, 1);
    });
  });

  test('4401 refreshes the session and reconnects at once', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      unawaited(rig.control.socket.close(4401));
      async.flushMicrotasks();
      expect(rig.refreshes, 1);
      expect(rig.server.helloCount, 2);
    });
  });

  test('reconnectNow skips the remaining backoff', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      rig.server.onControlTicket = () =>
          throw const RemoteAccessException(RemoteErrorCode.internal);
      unawaited(rig.control.socket.close(1011));
      async.elapse(const Duration(minutes: 3));
      final before = rig.server.controlTicketCount;
      rig.server.onControlTicket = null;
      rig.client.reconnectNow();
      async.flushMicrotasks();
      expect(rig.server.controlTicketCount, before + 1);
      expect(rig.client.phase, RemoteControlPhase.online);
    });
  });

  test('a new config reconnects at once with a new hello', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(
        const RemoteControlConfig(primary: false, roles: {'target'}),
      );
      async.flushMicrotasks();
      rig.client.configure(_target);
      async.flushMicrotasks();
      expect(rig.server.helloCount, 2);
      expect(rig.control.primary, isTrue);
    });
  });

  test('the requester role alone never reconnects; the target role and '
      'the primary flag do', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      expect(rig.server.helloCount, 1);
      rig.client.configure(
        const RemoteControlConfig(
          primary: true,
          roles: {'target', 'requester'},
        ),
      );
      async.flushMicrotasks();
      rig.client.configure(_target);
      async.flushMicrotasks();
      expect(rig.server.helloCount, 1);
      expect(rig.client.config!.roles, {'target'});
      expect(rig.welcomes, 1);
      // Dropping the target role (Remote Access off with a UI open)
      // reconnects as a requester.
      rig.client.configure(
        const RemoteControlConfig(primary: false, roles: {'requester'}),
      );
      async.flushMicrotasks();
      expect(rig.server.helloCount, 2);
      expect(rig.server.controlsOf('dev-a').last.roles, {'requester'});
      expect(
        RemoteControlClient.helloDiffers(
          const RemoteControlConfig(primary: false, roles: {'requester'}),
          const RemoteControlConfig(
            primary: false,
            roles: {'requester', 'target'},
          ),
        ),
        isTrue,
      );
    });
  });

  test('an idle socket sends no application frames for 10 minutes', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      final socket = rig.control.socket.peer;
      final sent = socket.sentText.length;
      async.elapse(const Duration(minutes: 10));
      expect(socket.sentText.length, sent);
      expect(rig.server.helloCount, 1);
      expect(rig.client.phase, RemoteControlPhase.online);
    });
  });

  test('a request on a closed socket fails with LINK_CLOSED; pending '
      'requests fail when the socket drops', () {
    fakeAsync((async) {
      final rig = _Rig();
      Object? early;
      rig.client
          .request({'type': 'state.clear'})
          .catchError((Object e) => early = e);
      async.flushMicrotasks();
      expect(
        early,
        isA<RemoteAccessException>().having(
          (e) => e.code,
          'code',
          RemoteErrorCode.linkClosed,
        ),
      );
      rig.server.dropRequest = (_, _) => true;
      rig.client.configure(_target);
      async.flushMicrotasks();
      Object? pending;
      rig.client
          .request({'type': 'state.clear'})
          .catchError((Object e) => pending = e);
      async.flushMicrotasks();
      unawaited(rig.control.socket.close(1011));
      async.flushMicrotasks();
      expect(pending, isA<RemoteAccessException>());
    });
  });

  test('stop closes the socket and stays idle', () {
    fakeAsync((async) {
      final rig = _Rig();
      rig.client.configure(_target);
      async.flushMicrotasks();
      final connection = rig.control;
      unawaited(rig.client.stop());
      async.flushMicrotasks();
      expect(connection.closed, isTrue);
      async.elapse(const Duration(minutes: 5));
      expect(rig.server.helloCount, 1);
      expect(rig.client.phase, RemoteControlPhase.idle);
    });
  });
}

bool isRemoteTicketLike(Object? value) =>
    value is String && RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(value);
