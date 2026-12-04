// Peer key pins (protocol §10.9) and the target's grant book (design
// §7.12, protocol §12).
import 'dart:async';
import 'dart:convert';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/crypto/advert_signer.dart';
import 'package:aterm_client/remote_access/crypto/codec.dart';
import 'package:aterm_client/remote_access/crypto/device_keys.dart';
import 'package:aterm_client/remote_access/crypto/grant_book.dart';
import 'package:aterm_client/remote_access/crypto/peer_key_pins.dart';
import 'package:aterm_client/remote_access/storage/scope.dart';
import 'package:aterm_client/remote_access/storage/scope_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support/harness.dart';
import 'support/vectors.dart' show vectorAdvert;

void main() {
  late SodiumSumo sodium;

  setUpAll(() async {
    sodium = await SodiumSumoInit.init();
  });

  group('peer key pins', () {
    late TestClock clock;
    late MemoryRemoteScopeStore store;
    late RemotePeerKeyPins pins;
    late SeededRemoteSigner peer;

    setUp(() {
      clock = TestClock();
      store = MemoryRemoteScopeStore();
      pins = RemotePeerKeyPins(
        files: MemoryRemoteScopeFiles(store),
        selfDeviceId: testRequesterId,
        sodium: sodium,
        clock: clock.call,
      );
      peer = SeededRemoteSigner(sodium, testTargetId, fill(0));
    });
    tearDown(() => peer.dispose());

    RemoteAccountDevice entry(List<int> key, {String platform = 'windows'}) =>
        RemoteAccountDevice(
          deviceId: testTargetId,
          signingPublicKey: RemoteCodec.b64u(key),
          platform: platform,
          name: 'Office PC',
          active: true,
        );

    test(
      'enrollment seeding pins a confirmed key and never replaces it',
      () async {
        expect(
          await pins.seedFromEnrollment(
            testTargetId,
            RemoteCodec.b64u(peer.publicKey),
            'windows',
          ),
          isTrue,
        );
        final pin = (await pins.pin(testTargetId))!;
        expect(pin.source, RemotePeerPin.sourceEnrollment);
        expect(pin.confirmed, isTrue);
        expect(pin.firstSeen, clock.now);
        expect(
          await pins.seedFromEnrollment(
            testTargetId,
            RemoteCodec.b64u(fill(9)),
            'windows',
          ),
          isFalse,
        );
        expect((await pins.pin(testTargetId))!.key, peer.publicKey);
        expect(
          await pins.seedFromEnrollment(
            testRequesterId,
            RemoteCodec.b64u(fill(9)),
            'linux',
          ),
          isFalse,
          reason: 'never pins itself',
        );
      },
    );

    test('directory keys are trusted on first use, unconfirmed', () async {
      final pin = await pins.pinFromDirectory(entry(peer.publicKey));
      expect(pin.source, RemotePeerPin.sourceDirectory);
      expect(pin.confirmed, isFalse);
      expect(pin.platform, 'windows');
      // Same key: same pin. Enrollment later upgrades it.
      expect(
        (await pins.pinFromDirectory(entry(peer.publicKey))).key,
        peer.publicKey,
      );
      await pins.seedFromEnrollment(
        testTargetId,
        RemoteCodec.b64u(peer.publicKey),
        'windows',
      );
      final upgraded = (await pins.pin(testTargetId))!;
      expect(upgraded.source, RemotePeerPin.sourceEnrollment);
      expect(upgraded.confirmed, isTrue);
      expect(upgraded.platform, 'windows', reason: 'platform stays as pinned');
    });

    test('a different directory key is PEER_KEY_CHANGED for ever', () async {
      await pins.pinFromDirectory(entry(peer.publicKey));
      for (var i = 0; i < 2; i++) {
        await expectLater(
          pins.pinFromDirectory(entry(fill(9))),
          throwsA(
            isA<RemoteAccessException>().having(
              (e) => e.code,
              'code',
              RemoteErrorCode.peerKeyChanged,
            ),
          ),
        );
      }
      expect((await pins.pin(testTargetId))!.key, peer.publicKey);
      await expectLater(
        pins.pinFromDirectory(
          const RemoteAccountDevice(
            deviceId: testTargetId,
            signingPublicKey: 'short',
            platform: 'linux',
            name: 'x',
            active: true,
          ),
        ),
        throwsA(isA<RemoteAccessException>()),
      );
    });

    test('pin_seen and confirmed flags persist across instances', () async {
      await pins.pinFromDirectory(entry(peer.publicKey));
      await pins.markPinSeen(testTargetId);
      final other = RemotePeerKeyPins(
        files: MemoryRemoteScopeFiles(store),
        selfDeviceId: testRequesterId,
        sodium: sodium,
      );
      final pin = (await other.pin(testTargetId))!;
      expect(pin.pinSeen, isTrue);
      expect(pin.confirmed, isTrue);
      await other.clearPinSeen(testTargetId);
      expect((await pins.pin(testTargetId))!.pinSeen, isFalse);
      expect((await pins.pin(testTargetId))!.confirmed, isTrue);
    });

    test('peers.json of another device is ignored', () async {
      await pins.pinFromDirectory(entry(peer.publicKey));
      final json = jsonDecode(store.files[RemoteScopeFile.peers]!) as Map;
      store.setRaw(
        RemoteScopeFile.peers,
        jsonEncode({...json, 'device_id': uuidN(0x77)}),
      );
      expect(await pins.all(), isEmpty);
      store.setRaw(RemoteScopeFile.peers, 'not json');
      expect(await pins.all(), isEmpty);
    });

    test(
      'adverts verify against the pinned key; lower seq is ignored',
      () async {
        RemoteSignedAdvert signed(
          int seq, {
          bool pinRequired = true,
          SeededRemoteSigner? by,
        }) {
          final base = vectorAdvert();
          return RemoteAdvertSigner.sign(
            RemoteAdvert(
              accountId: base.accountId,
              deviceId: testTargetId,
              seq: seq,
              issuedAt: base.issuedAt,
              remoteAccess: true,
              locked: false,
              sessionSync: false,
              pinRequired: pinRequired,
              pinLocked: false,
              features: base.features,
              deviceName: 'Office PC',
              platform: 'windows',
              appVersion: '1.0.6+7',
            ),
            by ?? peer,
          );
        }

        // No pin yet: nothing is stored and no key is pinned.
        final first = signed(10);
        expect(
          await pins.recordAdvert(testTargetId, first.json, first.signature),
          isNull,
        );
        expect(await pins.pin(testTargetId), isNull);

        await pins.pinFromDirectory(entry(peer.publicKey));
        expect(
          (await pins.recordAdvert(
            testTargetId,
            first.json,
            first.signature,
          ))!.seq,
          10,
        );
        final older = signed(9, pinRequired: false);
        expect(
          (await pins.recordAdvert(
            testTargetId,
            older.json,
            older.signature,
          ))!.pinRequired,
          isTrue,
        );
        final forger = SeededRemoteSigner(sodium, testTargetId, fill(9));
        final forged = signed(11, pinRequired: false, by: forger);
        forger.dispose();
        expect(
          (await pins.recordAdvert(
            testTargetId,
            forged.json,
            forged.signature,
          ))!.seq,
          10,
        );
        final newer = signed(12, pinRequired: false);
        final kept = await pins.recordAdvert(
          testTargetId,
          newer.json,
          newer.signature,
        );
        expect(kept!.seq, 12);
        expect(kept.pinRequired, isFalse);
        expect((await pins.pin(testTargetId))!.advertSeq, 12);
        expect((await pins.advert(testTargetId))!.seq, 12);
      },
    );

    test('changes fire when another instance writes', () async {
      final events = <void>[];
      final sub = pins.changes.listen(events.add);
      final other = RemotePeerKeyPins(
        files: MemoryRemoteScopeFiles(store),
        selfDeviceId: testRequesterId,
        sodium: sodium,
      );
      await other.pinFromDirectory(entry(peer.publicKey));
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      expect(events, isNotEmpty);
    });

    test('directory entries parse the activity platform and status', () {
      final parsed = RemoteAccountDevice.parse({
        'device_id': testTargetId,
        'name': 'Laptop',
        'signing_public_key': RemoteCodec.b64u(fill(1)),
        'status': 'active',
        'activity': {'platform': 'web', 'device_name': 'Chrome'},
      })!;
      expect(parsed.platform, 'web');
      expect(parsed.name, 'Chrome');
      expect(parsed.active, isTrue);
      final bare = RemoteAccountDevice.parse({
        'device_id': testTargetId,
        'name': 'Laptop',
        'signing_public_key': RemoteCodec.b64u(fill(1)),
        'status': 'revoked',
        'activity': null,
      })!;
      expect(bare.platform, 'unknown');
      expect(bare.active, isFalse);
      expect(RemoteAccountDevice.parse({'device_id': 'x'}), isNull);
    });

    test('the platform-backed store opens in memory without a path', () async {
      final opened = RemotePeerKeyPins.open(
        scope: RemoteAccessScope(
          serverSpaceId: testServerSpace,
          accountId: testAccountId,
          deviceId: testRequesterId,
        ),
        appSupportPath: null,
        sodium: sodium,
      );
      expect(opened.files.path, isNull);
      expect(await opened.all(), isEmpty);
    });
  });

  group('grant book', () {
    late TestClock clock;
    late RemoteGrantBookImpl book;
    final random = QueueRandom();

    setUp(() {
      clock = TestClock();
      book = RemoteGrantBookImpl(clock: clock.call, randomBytes: random.call);
    });
    tearDown(() => book.dispose());

    RemoteGrantView issue({
      String device = testRequesterId,
      bool resumable = true,
      int epoch = 0,
      int generation = 1,
      bool openLink = false,
    }) {
      final view = book.issue(
        requesterDeviceId: device,
        tier: RemoteRequesterTier.strong,
        pinVerified: true,
        resumable: resumable,
        revocationEpoch: epoch,
        pinGeneration: generation,
        grantSecret: fill(0x42),
      );
      if (openLink) book.linkOpened(view.grantId);
      return view;
    }

    test('grants live 8 h at most and 30 min idle without a link', () {
      final grant = issue(openLink: true);
      expect(grant.expiresAt, clock.now.add(const Duration(hours: 8)));
      // An open link keeps the idle clock stopped.
      clock.advance(const Duration(hours: 2));
      expect(book.isValid(grant.grantId, testRequesterId), isTrue);
      expect(book.isValid(grant.grantId, testTargetId), isFalse);
      book.linkClosed(grant.grantId);
      clock.advance(const Duration(minutes: 29));
      expect(book.grant(grant.grantId), isNotNull);
      clock.advance(const Duration(minutes: 2));
      expect(book.grant(grant.grantId), isNull);
      expect(book.active, isEmpty);
      // An expired grant cannot be revived by use.
      book.touch(grant.grantId);
      book.linkOpened(grant.grantId);
      expect(book.grant(grant.grantId), isNull);

      final long = issue(openLink: true);
      clock.advance(const Duration(hours: 8));
      expect(book.grant(long.grantId), isNull);
    });

    test('Web grants end 60 s after their last link and never resume', () {
      final web = issue(resumable: false, openLink: true);
      clock.advance(const Duration(hours: 1));
      expect(book.grant(web.grantId), isNotNull);
      book.linkClosed(web.grantId);
      clock.advance(const Duration(seconds: 59));
      expect(book.grant(web.grantId), isNotNull);
      expect(
        book.resume(
          grantId: web.grantId,
          requesterDeviceId: testRequesterId,
          revocationEpoch: 0,
          pinGeneration: 1,
        ),
        isNull,
      );
      clock.advance(const Duration(seconds: 2));
      expect(book.grant(web.grantId), isNull);
    });

    test(
      'resume returns a copy of the secret under the same binding',
      () async {
        final grant = issue();
        final revoked = <String>[];
        final sub = book.revoked.listen(revoked.add);
        final resumed = book.resume(
          grantId: grant.grantId,
          requesterDeviceId: testRequesterId,
          revocationEpoch: 0,
          pinGeneration: 1,
        )!;
        expect(resumed.secret, fill(0x42));
        remoteWipe(resumed.secret);
        expect(
          book
              .resume(
                grantId: grant.grantId,
                requesterDeviceId: testRequesterId,
                revocationEpoch: 0,
                pinGeneration: 1,
              )!
              .secret,
          fill(0x42),
        );
        expect(
          book.resume(
            grantId: grant.grantId,
            requesterDeviceId: testTargetId,
            revocationEpoch: 0,
            pinGeneration: 1,
          ),
          isNull,
        );
        // A new revocation epoch or PIN generation revokes it.
        expect(
          book.resume(
            grantId: grant.grantId,
            requesterDeviceId: testRequesterId,
            revocationEpoch: 1,
            pinGeneration: 1,
          ),
          isNull,
        );
        expect(book.grant(grant.grantId), isNull);
        final second = issue();
        book.enforceBinding(pinGeneration: 2);
        expect(book.grant(second.grantId), isNull);
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
        expect(revoked, [grant.grantId, second.grantId]);
      },
    );

    test('at most 32 grants: the least recently used idle one goes', () {
      final busy = issue(openLink: true);
      final first = <RemoteGrantView>[];
      for (var i = 0; i < 31; i++) {
        clock.advance(const Duration(seconds: 1));
        first.add(issue(device: uuidN(0x100 + i)));
      }
      expect(book.active, hasLength(32));
      clock.advance(const Duration(seconds: 1));
      book.touch(first[0].grantId);
      issue(device: uuidN(0x200));
      expect(book.active, hasLength(32));
      expect(book.grant(busy.grantId), isNotNull, reason: 'has an open link');
      expect(book.grant(first[0].grantId), isNotNull, reason: 'used recently');
      expect(book.grant(first[1].grantId), isNull);
    });

    test('revoke by grant, by device and all', () {
      final a = issue();
      final b = issue(device: testTargetId);
      final c = issue();
      var notified = 0;
      book.addListener(() => notified++);
      book.revoke(a.grantId);
      expect(book.grant(a.grantId), isNull);
      book.revokeDevice(testRequesterId);
      expect(book.grant(c.grantId), isNull);
      expect(book.grant(b.grantId), isNotNull);
      book.revokeAll();
      expect(book.active, isEmpty);
      expect(notified, 3);
    });

    test('expiry is announced on the revoked stream', () async {
      final grant = issue();
      final revoked = Completer<String>();
      final sub = book.revoked.listen(revoked.complete);
      clock.advance(const Duration(minutes: 31));
      // Any book operation (or the timer) sweeps expired grants.
      issue(device: testTargetId);
      expect(await revoked.future, grant.grantId);
      await sub.cancel();
    });
  });
}
