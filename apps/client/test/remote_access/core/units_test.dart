// Small pieces: server grant tokens, the requester policy record, link
// frame codec, settings parsing, the lock budget, device names and the
// error-code text table.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/inbound_host_label.dart';
import 'package:aterm_client/remote_access/core/link_frames.dart';
import 'package:aterm_client/remote_access/core/lock_suspend.dart';
import 'package:aterm_client/remote_access/core/remote_access_controller.dart';
import 'package:aterm_client/remote_access/core/remote_access_l10n.dart';
import 'package:aterm_client/remote_access/core/requester_policy.dart';
import 'package:aterm_client/remote_access/core/server_grant_book.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Matcher _code(String code) =>
    throwsA(isA<RemoteAccessException>().having((e) => e.code, 'code', code));

void main() {
  group('server grant tokens', () {
    RemoteServerGrantIssue issue(
      RemoteServerGrantBook book, {
      String grant = 'g1',
      String requester = 'dev-w',
      String protocol = 'rdp',
      String host = '10.0.0.5',
      int port = 3389,
    }) => book.issue(
      grantId: grant,
      requesterDeviceId: requester,
      protocol: protocol,
      host: host,
      port: port,
    );

    bool valid(String grantId, String requester) => true;

    test('32 random bytes, one use, bound to requester and protocol; a '
        'mismatched presentation burns the token', () {
      final book = RemoteServerGrantBook();
      final wrongRequester = issue(book);
      expect(wrongRequester.token, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      expect(wrongRequester.toString(), isNot(contains(wrongRequester.token)));
      RemoteServerGrantConsumption? consume(
        String token, {
        String onBehalfOf = 'dev-w',
        String protocol = 'rdp',
      }) => book.consume(
        token: token,
        onBehalfOf: onBehalfOf,
        protocol: protocol,
        grantValid: valid,
      );
      expect(consume(wrongRequester.token, onBehalfOf: 'dev-x'), isNull);
      expect(consume(wrongRequester.token), isNull, reason: 'burned');
      final wrongProtocol = issue(book);
      expect(consume(wrongProtocol.token, protocol: 'vnc'), isNull);
      expect(consume(wrongProtocol.token), isNull, reason: 'burned');
      final good = issue(book);
      final used = consume(good.token);
      expect(used!.grantId, 'g1');
      expect(used.use.host, '10.0.0.5');
      expect(used.use.port, 3389);
      expect(consume(good.token), isNull, reason: 'one use');
      expect(consume(fakeLookingToken()), isNull);
      expect(consume('short'), isNull);
    });

    test('an invalid grant or a revoked grant invalidates', () {
      final book = RemoteServerGrantBook();
      final issued = issue(book);
      expect(
        book.consume(
          token: issued.token,
          onBehalfOf: 'dev-w',
          protocol: 'rdp',
          grantValid: (_, _) => false,
        ),
        isNull,
      );
      final second = issue(book, grant: 'g2');
      book.revokeGrant('g2');
      expect(
        book.consume(
          token: second.token,
          onBehalfOf: 'dev-w',
          protocol: 'rdp',
          grantValid: valid,
        ),
        isNull,
      );
    });

    test('expires after 60 s', () {
      fakeAsync((async) {
        final book = RemoteServerGrantBook();
        final issued = issue(book);
        async.elapse(const Duration(seconds: 61));
        expect(
          book.consume(
            token: issued.token,
            onBehalfOf: 'dev-w',
            protocol: 'rdp',
            grantValid: valid,
          ),
          isNull,
        );
      });
    });

    test('at most 8 outstanding (LIMIT)', () {
      final book = RemoteServerGrantBook();
      for (var i = 0; i < 8; i++) {
        issue(book);
      }
      expect(() => issue(book), _code(RemoteErrorCode.limit));
      book.revokeDevice('dev-w');
      expect(book.outstanding, 0);
      issue(book);
    });

    test('literal-IP floor and bad targets (TARGET_FORBIDDEN)', () {
      final book = RemoteServerGrantBook();
      for (final host in [
        '0.0.0.0',
        '::',
        '224.0.0.1',
        '255.255.255.255',
        '169.254.169.254',
        '100.100.100.200',
        'fd00:ec2::254',
        '::ffff:169.254.169.254',
        'ff02::1',
        '',
        ' 10.0.0.1',
      ]) {
        expect(
          () => issue(book, host: host),
          _code(RemoteErrorCode.targetForbidden),
          reason: host,
        );
      }
      expect(
        () => issue(book, protocol: 'ssh'),
        _code(RemoteErrorCode.targetForbidden),
      );
      expect(
        () => issue(book, port: 0),
        _code(RemoteErrorCode.targetForbidden),
      );
      // Hostnames and ordinary private addresses are allowed here; the
      // egress floor (C3) resolves and checks again.
      issue(book, host: 'rdp.example.test');
      issue(book, host: '192.168.1.20');
      issue(book, host: '127.0.0.1');
    });
  });

  group('requester policy', () {
    late MemoryRemoteScopeStore store;
    setUp(() {
      MemoryRemoteScopeStore.resetAll();
      store = MemoryRemoteScopeStore.shared('policy', 'dev-a');
    });

    RemoteAllowRequest request(String id, {String name = 'Laptop'}) =>
        RemoteAllowRequest(
          deviceId: id,
          deviceName: name,
          platform: 'linux',
          keyFingerprint: 'SHA256:$id',
        );

    test('allowed, denied and known are persisted; names are '
        'clipped', () async {
      final answers = <String, bool?>{'a': true, 'b': false, 'c': null};
      final policy = RemoteRequesterPolicy(
        read: store.readSettings,
        update: store.updateSettings,
        prompt: (r) async => answers[r.deviceId],
      );
      expect(await policy.decision('a'), RemoteRequesterDecision.unknown);
      await policy.remember(request('a', name: 'x' * 300));
      expect(await policy.approve(request('a')), isTrue);
      expect(await policy.approve(request('b')), isFalse);
      expect(await policy.approve(request('c')), isNull);
      final settings = await store.readSettings();
      expect(settings.requesters['a']!.state, RemoteRequesterStateName.allowed);
      expect(
        settings.requesters['a']!.name.runes.length,
        lessThanOrEqualTo(64),
      );
      expect(settings.requesters['b']!.state, RemoteRequesterStateName.denied);
      expect(settings.requesters['c'], isNull);
      expect(await policy.decision('a'), RemoteRequesterDecision.allowed);
      expect(await policy.decision('b'), RemoteRequesterDecision.denied);
    });

    test('a throwing prompt persists nothing', () async {
      final policy = RemoteRequesterPolicy(
        read: store.readSettings,
        update: store.updateSettings,
        prompt: (_) async => throw StateError('no ui'),
      );
      expect(await policy.approve(request('z')), isNull);
      expect((await store.readSettings()).requesters, isEmpty);
    });

    test('the list is bounded', () async {
      final policy = RemoteRequesterPolicy(
        read: store.readSettings,
        update: store.updateSettings,
        prompt: (_) async => null,
      );
      for (var i = 0; i < RemoteSettingsData.maxRequesters + 20; i++) {
        await policy.remember(request('dev-$i'));
      }
      expect(
        (await store.readSettings()).requesters.length,
        lessThanOrEqualTo(RemoteSettingsData.maxRequesters),
      );
    });
  });

  group('settings', () {
    test('a file of another device reads as the defaults', () {
      final parsed = RemoteSettingsData.parse(
        '{"v":1,"device_id":"dev-x","remote_access":true,"session_sync":true}',
        deviceId: 'dev-a',
      );
      expect(parsed.remoteAccess, isFalse);
      expect(parsed.sessionSync, isFalse);
      expect(
        RemoteSettingsData.parse('not json', deviceId: 'dev-a').remoteAccess,
        isFalse,
      );
    });

    test('Session Sync is never on without Remote Access', () {
      const base = RemoteSettingsData(deviceId: 'dev-a');
      expect(base.copyWith(sessionSync: true).sessionSync, isFalse);
      final on = base.copyWith(remoteAccess: true, sessionSync: true);
      expect(on.sessionSync, isTrue);
      expect(on.copyWith(remoteAccess: false).sessionSync, isFalse);
    });

    test('round trip', () {
      final settings = const RemoteSettingsData(deviceId: 'dev-a').copyWith(
        remoteAccess: true,
        sessionSync: true,
        deviceName: 'Desk',
        advertSeq: 9,
        revocationEpoch: 2,
        requesters: {
          'dev-b': const RemoteRequesterRecord(
            state: RemoteRequesterStateName.allowed,
            name: 'Laptop',
          ),
        },
      );
      final text = settings.toJson();
      final parsed = RemoteSettingsData.parse(
        jsonEncode(text),
        deviceId: 'dev-a',
      );
      expect(parsed, settings);
    });

    test('scope names are 32 hex characters and differ per device', () {
      String scope(String device) => remoteAccessScopeName(
        serverSpaceId: 'space',
        accountId: 'acc',
        deviceId: device,
      );
      expect(scope('a'), matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(scope('a'), isNot(scope('b')));
    });
  });

  group('link frames', () {
    test('header round trip and validation', () {
      final header = encodeLinkHeader(LinkFrameType.data, 7, 0x123456789);
      final frame = decodeLinkFrame([...header, 1, 2, 3]);
      expect(frame.type, LinkFrameType.data);
      expect(frame.channel, 7);
      expect(frame.seq, 0x123456789);
      expect(frame.body, [1, 2, 3]);
      expect(() => decodeLinkFrame([1, 5]), throwsFormatException);
      expect(
        () => decodeLinkFrame([...encodeLinkHeader(0x0B, 0, 0)]),
        throwsFormatException,
      );
      expect(
        () => decodeLinkFrame([
          ...header,
          ...List<int>.filled(LinkLimits.maxBody + 1, 0),
        ]),
        throwsFormatException,
      );
    });

    test('close-code mapping', () {
      expect(linkCloseCodeFor(RemoteErrorCode.linkClosed), 1000);
      expect(linkCloseCodeFor(RemoteErrorCode.protocolError), 4400);
      expect(linkCloseCodeFor(RemoteErrorCode.handshakeTimeout), 4408);
      for (final code in [
        RemoteErrorCode.remoteAccessOff,
        RemoteErrorCode.deviceLocked,
        RemoteErrorCode.grantRevoked,
        RemoteErrorCode.peerDenied,
        RemoteErrorCode.serverGrantInvalid,
      ]) {
        expect(linkCloseCodeFor(code), 4403, reason: code);
      }
      expect(linkCloseCodeFor(RemoteErrorCode.internal), 4500);
    });

    test('a declined offer reports the decline code from the close reason', () {
      // The server closes the requester's link socket with 4403 and the
      // link.decline code as reason (protocol §8, §9.4).
      for (final code in [
        RemoteErrorCode.peerDenied,
        RemoteErrorCode.deviceLocked,
        RemoteErrorCode.remoteAccessOff,
        RemoteErrorCode.limit,
      ]) {
        expect(linkCodeForClose(4403, code), code);
      }
      expect(
        linkCodeForClose(4404, 'REMOTE_TARGET_TIMEOUT'),
        RemoteErrorCode.targetTimeout,
      );
      // Unknown or mismatched reasons fall back to the close code.
      expect(
        linkCodeForClose(4403, 'DECLINED'),
        RemoteErrorCode.remoteAccessOff,
      );
      expect(
        linkCodeForClose(4403, 'PIN_LOCKED x'),
        RemoteErrorCode.remoteAccessOff,
      );
      expect(
        linkCodeForClose(4400, 'PEER_DENIED'),
        RemoteErrorCode.protocolError,
      );
      expect(linkCodeForClose(4403, null), RemoteErrorCode.remoteAccessOff);
    });
  });

  group('device availability', () {
    RemoteDeviceView view({
      required bool online,
      bool enabled = true,
      bool locked = false,
      bool pinLocked = false,
    }) => RemoteDeviceView(
      deviceId: 'dev-a',
      name: 'A',
      platform: 'linux',
      online: online,
      remoteAccessEnabled: enabled,
      locked: locked,
      sessionSync: false,
      pinRequired: true,
      pinLocked: pinLocked,
      features: const {},
      sessions: const [],
      isSelf: false,
      keyFingerprint: '',
    );

    test('a locked device stays Locked after its control socket closed', () {
      // Lock sends `locked: true`, then closes the control socket (§7.3b).
      expect(
        view(online: false, locked: true).availability,
        RemoteDeviceAvailability.locked,
      );
      expect(
        view(online: true, locked: true).availability,
        RemoteDeviceAvailability.locked,
      );
      expect(
        view(online: false, enabled: false, locked: true).availability,
        RemoteDeviceAvailability.remoteAccessOff,
      );
      expect(
        view(online: false, pinLocked: true).availability,
        RemoteDeviceAvailability.offline,
      );
      expect(
        view(online: true, pinLocked: true).availability,
        RemoteDeviceAvailability.pinLocked,
      );
      expect(
        view(online: true).availability,
        RemoteDeviceAvailability.available,
      );
    });
  });

  group('inbound host label', () {
    HostRecord host(
      String name,
      String address, {
      int port = 22,
      HostProtocol protocol = HostProtocol.ssh,
    }) => HostRecord(
      id: name,
      name: name,
      address: address,
      port: port,
      protocol: protocol,
      username: 'u',
    );

    test('the saved Host of the endpoint names the channel', () {
      final hosts = [
        host('Lab server', '172.19.0.150', port: 18922),
        host('Router', '172.19.0.1'),
      ];
      expect(
        remoteSavedHostLabel(
          hosts,
          address: '172.19.0.150',
          port: 18922,
          protocol: 'ssh',
        ),
        'Lab server',
      );
      // Another port of the same address is another endpoint.
      expect(
        remoteSavedHostLabel(hosts, address: '172.19.0.150', port: 22),
        isNull,
      );
      expect(
        remoteSavedHostLabel(hosts, address: '10.9.9.9', port: 22),
        isNull,
        reason: 'quick connect: the caller shows host:port',
      );
    });

    test('address case and IPv6 brackets do not matter; the channel '
        'protocol wins; several names are listed', () {
      final hosts = [
        host('Box', 'Box.LAN'),
        host('v6', '[fd00::5]'),
        host('Web desktop', 'gw.lan', port: 5900, protocol: HostProtocol.vnc),
        host('Gateway shell', 'gw.lan', port: 5900),
        host('b', 'multi.lan'),
        host('A', 'multi.lan'),
        host('c', 'multi.lan'),
      ];
      expect(remoteSavedHostLabel(hosts, address: 'box.lan', port: 22), 'Box');
      expect(remoteSavedHostLabel(hosts, address: 'fd00::5', port: 22), 'v6');
      expect(
        remoteSavedHostLabel(
          hosts,
          address: 'gw.lan',
          port: 5900,
          protocol: 'vnc',
        ),
        'Web desktop',
      );
      expect(
        remoteSavedHostLabel(hosts, address: 'multi.lan', port: 22),
        'A, b +1',
      );
    });
  });

  group('lock budget', () {
    test('steps beyond 1 s are abandoned', () {
      fakeAsync((async) {
        var done = false;
        bool? result;
        runWithinBudget([
          () => Future<void>.delayed(const Duration(milliseconds: 300)),
          () => Completer<void>().future,
          () async => done = true,
        ]).then((value) => result = value);
        async.elapse(const Duration(milliseconds: 1001));
        expect(result, isFalse);
        expect(done, isFalse);
      });
    });

    test('fast steps all run', () async {
      var count = 0;
      expect(
        await runWithinBudget([() async => count++, () async => count++]),
        isTrue,
      );
      expect(count, 2);
    });
  });

  test('device names: 1-64 characters without control characters', () {
    expect(sanitizeRemoteDeviceName(null), isNull);
    expect(sanitizeRemoteDeviceName('  '), isNull);
    expect(sanitizeRemoteDeviceName(' Desk\u0000\u0085 '), 'Desk');
    expect(sanitizeRemoteDeviceName('é' * 80)!.runes.length, 64);
  });

  group('error text', () {
    final codes = RegExp(r"static const \w+ = '([A-Z_]+)';")
        .allMatches(
          File('lib/remote_access/contracts.dart')
              .readAsStringSync()
              .split('abstract final class RemoteErrorCode')[1]
              .split('\n}')[0],
        )
        .map((m) => m.group(1)!)
        .toSet();

    test('the contract lists the codes', () {
      expect(codes.length, greaterThan(50));
      expect(codes, contains('PEER_NOT_ALLOWED'));
    });

    for (final language in ['en', 'zh', 'ja', 'ru']) {
      test('every RemoteErrorCode has its own $language text', () {
        final l10n = lookupAppLocalizations(Locale(language));
        final generic = remoteAccessErrorText('NOT_A_REAL_CODE', l10n: l10n);
        for (final code in codes) {
          final text = remoteAccessErrorText(
            RemoteAccessException(code),
            deviceName: 'Desk',
            l10n: l10n,
          );
          expect(text, isNotEmpty, reason: code);
          expect(text, isNot(generic), reason: code);
          expect(text, isNot(contains('{')), reason: code);
        }
      });
    }

    test('network codes are only echoed when they look like codes', () {
      final l10n = lookupAppLocalizations(const Locale('en'));
      final text = remoteAccessErrorText('<script>', l10n: l10n);
      expect(text, isNot(contains('<script>')));
      expect(
        remoteAccessErrorText(
          const RemoteAccessException(
            RemoteErrorCode.pinInvalid,
            attemptsLeft: 2,
          ),
          l10n: l10n,
        ),
        contains('2'),
      );
    });
  });
}

String fakeLookingToken() => 'A' * 43;
