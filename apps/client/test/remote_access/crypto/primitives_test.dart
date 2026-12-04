// Codec, key schedule, frame cipher, fingerprint, advert, label and
// handshake message checks of the remote-access security core.
import 'dart:convert';
import 'dart:typed_data';

import 'package:aterm_client/crypto/jcs.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/crypto/advert_signer.dart';
import 'package:aterm_client/remote_access/crypto/codec.dart';
import 'package:aterm_client/remote_access/crypto/device_keys.dart';
import 'package:aterm_client/remote_access/crypto/fingerprint.dart';
import 'package:aterm_client/remote_access/crypto/frame_cipher.dart';
import 'package:aterm_client/remote_access/crypto/handshake_messages.dart';
import 'package:aterm_client/remote_access/crypto/key_schedule.dart';
import 'package:aterm_client/remote_access/crypto/session_label.dart';
import 'package:aterm_client/remote_access/crypto/srp_pin.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support/harness.dart' show fill, testAccountId, testTargetId, uuidN;
import 'support/vectors.dart' show vectorAdvert;

Matcher _throwsCode(String code) =>
    throwsA(isA<RemoteAccessException>().having((e) => e.code, 'code', code));

void main() {
  late SodiumSumo sodium;

  setUpAll(() async {
    sodium = await SodiumSumoInit.init();
  });

  group('codec', () {
    test('b64u is strict and canonical', () {
      expect(RemoteCodec.b64u([0xfb, 0xff]), '-_8');
      expect(RemoteCodec.tryB64u('-_8'), [0xfb, 0xff]);
      expect(RemoteCodec.tryB64u('-_8='), isNull, reason: 'padding');
      expect(RemoteCodec.tryB64u('+/8'), isNull, reason: 'standard alphabet');
      expect(RemoteCodec.tryB64u('-_9'), isNull, reason: 'non-zero tail bits');
      expect(RemoteCodec.tryB64u('A'), isNull);
      expect(RemoteCodec.tryB64u('AAAA', length: 4), isNull);
      expect(RemoteCodec.tryB64u('AAAA', length: 3), hasLength(3));
      expect(RemoteCodec.tryB64u(7), isNull);
      expect(
        () => RemoteCodec.b64uField('*'),
        _throwsCode(RemoteErrorCode.protocolError),
      );
    });

    test('uuids and timestamps are strict', () {
      expect(RemoteCodec.isUuid(testAccountId), isTrue);
      expect(
        RemoteCodec.isUuid('0000000A-0000-4000-8000-00000000000B'),
        isFalse,
      );
      expect(
        RemoteCodec.isUuid('0000000a-0000-4000-8000-00000000000b'),
        isTrue,
      );
      expect(RemoteCodec.isUuid('${testAccountId}0'), isFalse);
      expect(RemoteCodec.uuidBytes(uuidN(0x10)), [
        ...List.filled(6, 0),
        0x40,
        0,
        0x80,
        0,
        0,
        0,
        0,
        0,
        0,
        0x10,
      ]);
      final t = DateTime.utc(2026, 12, 4, 10, 0, 5, 999);
      expect(RemoteCodec.timestamp(t), '2026-12-04T10:00:05Z');
      expect(
        RemoteCodec.tryTimestamp('2026-12-04T10:00:05Z'),
        DateTime.utc(2026, 12, 4, 10, 0, 5),
      );
      expect(RemoteCodec.tryTimestamp('2026-12-04T10:00:05.1Z'), isNull);
      expect(RemoteCodec.tryTimestamp('2026-12-04T10:00:05+01:00'), isNull);
      expect(RemoteCodec.tryTimestamp('2026-12-04 10:00:05Z'), isNull);
      expect(RemoteCodec.tryTimestamp(null), isNull);
    });

    test('constant-time comparison and wipe', () {
      expect(remoteConstantTimeEquals([1, 2, 3], [1, 2, 3]), isTrue);
      expect(remoteConstantTimeEquals([1, 2, 3], [1, 2, 4]), isFalse);
      expect(remoteConstantTimeEquals([1, 2, 3], [1, 2]), isFalse);
      final bytes = Uint8List.fromList([1, 2, 3]);
      remoteWipe(bytes);
      expect(bytes, [0, 0, 0]);
    });
  });

  group('key schedule', () {
    test('HKDF-SHA256 matches RFC 5869 test case 3', () {
      final okm = remoteHkdf(List.filled(22, 0x0b), const [], '', 42);
      expect(
        RemoteCodec.hex(okm),
        '8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d'
        '9d201395faa4b61a96c8',
      );
    });

    test('HKDF expands across several blocks like the reference', () {
      final prk = crypto.Hmac(crypto.sha256, [1, 2, 3]).convert([4, 5]).bytes;
      final t1 = crypto.Hmac(
        crypto.sha256,
        prk,
      ).convert([...utf8.encode('info'), 1]).bytes;
      final t2 = crypto.Hmac(
        crypto.sha256,
        prk,
      ).convert([...t1, ...utf8.encode('info'), 2]).bytes;
      expect(remoteHkdf([4, 5], [1, 2, 3], 'info', 40), [...t1, ...t2.take(8)]);
    });

    test('the transcript hashes length-prefixed bodies', () {
      final transcript = RemoteTranscript()
        ..add([1, 2])
        ..add([3]);
      expect(
        transcript.hash(),
        crypto.sha256.convert([0, 0, 0, 2, 1, 2, 0, 0, 0, 1, 3]).bytes,
      );
      expect(transcript.length, 2);
    });

    test('link keys are distinct, bound to the link and redacted', () {
      final a = RemoteLinkKeys.derive(
        ikm: fill(1),
        transcriptHash: fill(2),
        linkSalt: RemoteCodec.uuidBytes(uuidN(1)),
      );
      final b = RemoteLinkKeys.derive(
        ikm: fill(1),
        transcriptHash: fill(2),
        linkSalt: RemoteCodec.uuidBytes(uuidN(2)),
      );
      expect(a.keyRequesterToTarget, isNot(b.keyRequesterToTarget));
      expect(a.masterSecret, b.masterSecret);
      expect({
        RemoteCodec.hex(a.finishedRequesterKey),
        RemoteCodec.hex(a.finishedTargetKey),
        RemoteCodec.hex(a.keyRequesterToTarget),
        RemoteCodec.hex(a.keyTargetToRequester),
        RemoteCodec.hex(a.grantSecret),
      }, hasLength(5));
      expect(a.ivRequesterToTarget, hasLength(16));
      expect('$a', isNot(contains(RemoteCodec.hex(a.masterSecret))));
      a.wipe();
      expect(a.masterSecret.every((x) => x == 0), isTrue);
    });
  });

  group('frame cipher', () {
    final linkId = RemoteCodec.uuidBytes(uuidN(0x10));
    RemoteXChaChaFrameCipher pair({required bool requester, int seq = 2}) {
      final k1 = fill(0x10);
      final iv1 = fill(0x20, 16);
      final k2 = fill(0x30);
      final iv2 = fill(0x40, 16);
      return RemoteXChaChaFrameCipher(
        sodium: sodium,
        linkId: linkId,
        sendKey: requester ? k1 : k2,
        sendIv: requester ? iv1 : iv2,
        receiveKey: requester ? k2 : k1,
        receiveIv: requester ? iv2 : iv1,
        nextSendSeq: seq,
        nextReceiveSeq: seq,
      );
    }

    Uint8List header(int seq, {int type = RemoteFrameType.data, int ch = 1}) =>
        remoteFrameHeader(type: type, channelId: ch, seq: seq);

    test('round trip with strict sequence numbers', () {
      final r = pair(requester: true);
      final t = pair(requester: false);
      for (var seq = 2; seq < 6; seq++) {
        final body = r.seal(header(seq), Uint8List.fromList([seq]));
        expect(body, hasLength(1 + 16));
        expect(t.open(header(seq), body), [seq]);
      }
      expect(r.nextSendSeq, 6);
      expect(t.nextReceiveSeq, 6);
    });

    test('a skipped, replayed or reordered seq is refused for good', () {
      final r = pair(requester: true);
      final t = pair(requester: false);
      final b2 = r.seal(header(2), Uint8List.fromList([2]));
      final b3 = r.seal(header(3), Uint8List.fromList([3]));
      expect(
        () => t.open(header(3), b3),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      // The failure is sticky: the link must close.
      expect(
        () => t.open(header(2), b2),
        _throwsCode(RemoteErrorCode.protocolError),
      );

      final t2 = pair(requester: false);
      expect(t2.open(header(2), b2), [2]);
      expect(
        () => t2.open(header(2), b2),
        _throwsCode(RemoteErrorCode.protocolError),
      );
    });

    test('header, link id and tag are authenticated', () {
      final r = pair(requester: true);
      final body = r.seal(header(2), Uint8List.fromList([1, 2, 3]));
      // Another channel in the header.
      expect(
        () => pair(requester: false).open(header(2, ch: 2), body),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      // Another frame type.
      expect(
        () =>
            pair(requester: false)
                .open(header(2, type: RemoteFrameType.ctrl), body),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      // A flipped tag bit.
      final tampered = Uint8List.fromList(body)..[body.length - 1] ^= 1;
      expect(
        () => pair(requester: false).open(header(2), tampered),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      // Another link with the same keys.
      final other = RemoteXChaChaFrameCipher(
        sodium: sodium,
        linkId: RemoteCodec.uuidBytes(uuidN(0x11)),
        sendKey: fill(0x30),
        sendIv: fill(0x40, 16),
        receiveKey: fill(0x10),
        receiveIv: fill(0x20, 16),
        nextSendSeq: 2,
        nextReceiveSeq: 2,
      );
      expect(
        () => other.open(header(2), body),
        _throwsCode(RemoteErrorCode.protocolError),
      );
    });

    test('HELLO frames, other versions and oversize payloads are refused', () {
      expect(
        () => pair(requester: true)
            .seal(header(2, type: RemoteFrameType.hello, ch: 0), Uint8List(1)),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      final v2 = header(2)..[0] = 2;
      expect(
        () => pair(requester: true).seal(v2, Uint8List(1)),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      expect(
        () => pair(requester: true).seal(header(2), Uint8List(32769)),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      expect(
        () => pair(requester: false).open(header(2), Uint8List(32769 + 16)),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      final disposed = pair(requester: true)..dispose();
      expect(
        () => disposed.seal(header(2), Uint8List(1)),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      expect('${pair(requester: true)}', contains('redacted'));
    });

    test('header layout and large sequence numbers', () {
      final h = remoteFrameHeader(
        type: RemoteFrameType.window,
        channelId: 0x01020304,
        seq: 0x0001020304050607,
      );
      expect(RemoteCodec.hex(h), '0106010203040001020304050607');
      expect(remoteFrameSeq(h), 0x0001020304050607);
      final huge = Uint8List.fromList(h)..[6] = 0xff;
      expect(remoteFrameSeq(huge), isNull);
    });
  });

  test('short fingerprints follow protocol §10.9', () {
    final key = fill(0x00);
    final digest = crypto.sha256.convert(key).bytes;
    final expected = 'SHA256:${base64.encode(digest).substring(0, 16)}';
    expect(remoteKeyFingerprint(key), expected);
    expect(remoteKeyFingerprintB64u(RemoteCodec.b64u(key)), expected);
  });

  group('advert', () {
    late SeededRemoteSigner signer;
    setUp(() => signer = SeededRemoteSigner(sodium, testTargetId, fill(0)));
    tearDown(() => signer.dispose());

    RemoteAdvert advert({
      int seq = 17,
      bool remoteAccess = true,
      bool sessionSync = false,
      String name = 'Office PC',
      String deviceId = testTargetId,
    }) {
      final base = vectorAdvert();
      return RemoteAdvert(
        accountId: base.accountId,
        deviceId: deviceId,
        seq: seq,
        issuedAt: base.issuedAt,
        remoteAccess: remoteAccess,
        locked: false,
        sessionSync: sessionSync,
        pinRequired: true,
        pinLocked: false,
        features: base.features,
        deviceName: name,
        platform: 'windows',
        appVersion: '1.0.6+7',
      );
    }

    test('signs and verifies against the pinned key only', () {
      final signed = RemoteAdvertSigner.sign(advert(), signer);
      expect(
        RemoteAdvertSigner.verify(
          sodium,
          json: signed.json,
          signature: signed.signature,
          publicKey: signer.publicKey,
        ),
        isNotNull,
      );
      final other = SeededRemoteSigner(sodium, testTargetId, fill(9));
      expect(
        RemoteAdvertSigner.verify(
          sodium,
          json: signed.json,
          signature: signed.signature,
          publicKey: other.publicKey,
        ),
        isNull,
      );
      other.dispose();
      final changed = Map<String, Object?>.from(signed.json)
        ..['pin_required'] = false;
      expect(
        RemoteAdvertSigner.verify(
          sodium,
          json: changed,
          signature: signed.signature,
          publicKey: signer.publicKey,
        ),
        isNull,
      );
    });

    test('field rules are enforced', () {
      expect(() => advert(seq: 0).validate(), throwsFormatException);
      expect(
        () => advert(remoteAccess: false, sessionSync: true).validate(),
        throwsFormatException,
      );
      expect(() => advert(name: '').validate(), throwsFormatException);
      expect(() => advert(name: 'a' * 65).validate(), throwsFormatException);
      expect(() => advert(name: 'bad\nname').validate(), throwsFormatException);
      expect(
        () => RemoteAdvertSigner.sign(advert(deviceId: uuidN(9)), signer),
        throwsFormatException,
      );
    });

    test('parsing is strict but ignores unknown features', () {
      final json = advert().toJson();
      expect(RemoteAdvert.tryParse({...json, 'extra': 1}), isNull);
      expect(RemoteAdvert.tryParse({...json, 'format': 'x'}), isNull);
      expect(RemoteAdvert.tryParse({...json, 'seq': '17'}), isNull);
      final unknown = RemoteAdvert.tryParse({
        ...json,
        'features': ['attach_files', 'egress', 'teleport'],
      });
      expect(unknown!.features, {'egress'});
      expect(canonicalJson(json), contains('"features":["attach_desktop"'));
    });
  });

  group('session label', () {
    test('seals for one entry of one account', () {
      final key = RemoteSessionLabel.deriveKey(fill(0x33), testAccountId);
      final ct = RemoteSessionLabel.seal(
        sodium,
        labelKey: key,
        deviceId: testTargetId,
        sessionId: uuidN(0xa1),
        label: 'db1',
      );
      expect(ct.length, lessThanOrEqualTo(RemoteSessionLabel.maxSealedLength));
      expect(
        RemoteSessionLabel.open(
          sodium,
          labelKey: key,
          deviceId: testTargetId,
          sessionId: uuidN(0xa1),
          labelCt: ct,
        ),
        'db1',
      );
      final otherAccount = RemoteSessionLabel.deriveKey(fill(0x33), uuidN(5));
      expect(
        RemoteSessionLabel.open(
          sodium,
          labelKey: otherAccount,
          deviceId: testTargetId,
          sessionId: uuidN(0xa1),
          labelCt: ct,
        ),
        isNull,
      );
      expect(
        RemoteSessionLabel.open(
          sodium,
          labelKey: key,
          deviceId: testTargetId,
          sessionId: uuidN(0xa1),
          labelCt: '${ct}A',
        ),
        isNull,
      );
      expect(
        RemoteSessionLabel.open(
          sodium,
          labelKey: key,
          deviceId: testTargetId,
          sessionId: uuidN(0xa1),
          labelCt: 'A' * 401,
        ),
        isNull,
      );
    });

    test('long labels are clamped to 256 bytes on a code point boundary', () {
      final long = '東' * 100; // 300 bytes
      final clamped = RemoteSessionLabel.clamp(long);
      expect(utf8.encode(clamped).length, lessThanOrEqualTo(256));
      expect(clamped, '東' * 85);
      final key = RemoteSessionLabel.deriveKey(fill(0x33), testAccountId);
      final ct = RemoteSessionLabel.seal(
        sodium,
        labelKey: key,
        deviceId: testTargetId,
        sessionId: uuidN(0xa1),
        label: long,
      );
      expect(ct.length, lessThanOrEqualTo(RemoteSessionLabel.maxSealedLength));
    });
  });

  group('handshake messages', () {
    RemoteClientHello hello({
      RemoteHelloMode mode = RemoteHelloMode.full,
      String? grantId,
    }) => RemoteClientHello(
      mode: mode,
      linkId: uuidN(0x10),
      accountId: testAccountId,
      requesterDeviceId: uuidN(3),
      requesterPlatform: 'linux',
      targetDeviceId: testTargetId,
      eph: fill(1),
      nonce: fill(2),
      grantId: grantId,
      pinMethods: const [RemoteSrp.method],
      time: DateTime.utc(2026, 12, 4, 10),
    );

    Map<String, Object?> encoded(RemoteClientHello h) =>
        RemoteHandshake.decode(h.encode(Uint8List(64)));

    test(
      'client_hello round trips and carries grant_id only when resuming',
      () {
        final full = RemoteClientHello.parse(encoded(hello()));
        expect(full.mode, RemoteHelloMode.full);
        expect(full.grantId, isNull);
        final grant = RemoteCodec.b64u(fill(5, 16));
        final resume = RemoteClientHello.parse(
          encoded(hello(mode: RemoteHelloMode.resume, grantId: grant)),
        );
        expect(resume.grantId, grant);
        expect(
          () =>
              RemoteClientHello.parse({...encoded(hello()), 'grant_id': grant}),
          _throwsCode(RemoteErrorCode.protocolError),
        );
        final noGrant = encoded(
          hello(mode: RemoteHelloMode.resume, grantId: grant),
        )..remove('grant_id');
        expect(
          () => RemoteClientHello.parse(noGrant),
          _throwsCode(RemoteErrorCode.protocolError),
        );
        expect(
          () => RemoteClientHello.parse({...encoded(hello()), 'x': 1}),
          _throwsCode(RemoteErrorCode.protocolError),
        );
        expect(
          () => RemoteClientHello.parse({...encoded(hello()), 'eph': 'AAAA'}),
          _throwsCode(RemoteErrorCode.protocolError),
        );
      },
    );

    test('decode requires canonical JCS within the size limit', () {
      final body = hello().encode(Uint8List(64));
      expect(RemoteHandshake.decode(body)['msg'], 'client_hello');
      final pretty = utf8.encode(
        const JsonEncoder.withIndent(' ').convert(RemoteHandshake.decode(body)),
      );
      expect(
        () => RemoteHandshake.decode(Uint8List.fromList(pretty)),
        _throwsCode(RemoteErrorCode.protocolError),
      );
      expect(
        () => RemoteHandshake.decode(Uint8List(32769)),
        _throwsCode(RemoteErrorCode.protocolError),
      );
    });

    test('reject carries attempts_left and retry_after only where defined', () {
      expect(
        RemoteHandshake.decode(
          const RemoteHandshakeReject(
            RemoteErrorCode.pinInvalid,
            attemptsLeft: 2,
          ).encode(),
        ),
        {'msg': 'reject', 'code': 'PIN_INVALID', 'attempts_left': 2},
      );
      final parsed = RemoteHandshakeReject.parse({
        'msg': 'reject',
        'code': 'PIN_LOCKED',
        'retry_after': 30,
      });
      final error = parsed.toException(testTargetId);
      expect(error.code, RemoteErrorCode.pinLocked);
      expect(error.retryAfter, const Duration(seconds: 30));
      expect(error.deviceId, testTargetId);
      expect(
        () => RemoteHandshakeReject.parse({'msg': 'reject', 'code': 5}),
        _throwsCode(RemoteErrorCode.protocolError),
      );
    });
  });
}
