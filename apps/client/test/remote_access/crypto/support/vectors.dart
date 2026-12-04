// Builds protocol/test-vectors/remote-access-v1.json (protocol §18) by
// running the real handshake engine with fixed inputs, then re-deriving
// every intermediate value with the primitives and checking that both
// agree.
import 'dart:convert';
import 'dart:typed_data';

import 'package:aterm_client/crypto/jcs.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/crypto/advert_signer.dart';
import 'package:aterm_client/remote_access/crypto/codec.dart';
import 'package:aterm_client/remote_access/crypto/device_keys.dart';
import 'package:aterm_client/remote_access/crypto/frame_cipher.dart';
import 'package:aterm_client/remote_access/crypto/key_schedule.dart';
import 'package:aterm_client/remote_access/crypto/session_label.dart';
import 'package:aterm_client/remote_access/crypto/srp_pin.dart';
import 'package:sodium/sodium_sumo.dart';

import 'harness.dart';

const vectorPin = '246810';
const vectorLabel = 'Production DB · 東京';

String _hex(List<int> bytes) => RemoteCodec.hex(bytes);

String _bigHex(BigInt value) => _hex(RemoteSrp.pad(value));

Uint8List x25519Public(SodiumSumo sodium, Uint8List secret) {
  final key = sodium.secureCopy(secret);
  try {
    return sodium.crypto.scalarmult.base(n: key);
  } finally {
    key.dispose();
  }
}

Uint8List x25519(SodiumSumo sodium, Uint8List secret, Uint8List public) {
  final key = sodium.secureCopy(secret);
  try {
    final shared = sodium.crypto.scalarmult(n: key, p: public);
    final bytes = shared.extractBytes();
    shared.dispose();
    return bytes;
  } finally {
    key.dispose();
  }
}

void _check(bool condition, String what) {
  if (!condition) throw StateError('vector self-check failed: $what');
}

/// The §7 example advert with the fixed §18 inputs.
RemoteAdvert vectorAdvert() => RemoteAdvert(
  accountId: testAccountId,
  deviceId: testTargetId,
  seq: 17,
  issuedAt: DateTime.utc(2026, 12, 4, 10),
  remoteAccess: true,
  locked: false,
  sessionSync: false,
  pinRequired: true,
  pinLocked: false,
  features: const {
    'attach_desktop',
    'attach_terminal',
    'console',
    'egress',
    'serial',
    'server_desktop',
  },
  deviceName: 'Office PC',
  platform: 'windows',
  appVersion: '1.0.6+7',
);

Map<String, Object?> _advertSection(SodiumSumo sodium) {
  final seed = fill(0x00);
  final signer = SeededRemoteSigner(sodium, testTargetId, seed);
  try {
    final signed = RemoteAdvertSigner.sign(vectorAdvert(), signer);
    final jcs = canonicalJson(signed.json);
    final signature = RemoteCodec.tryB64u(signed.signature, length: 64)!;
    return {
      'seed': _hex(seed),
      'public_key': RemoteCodec.b64u(signer.publicKey),
      'public_key_hex': _hex(signer.publicKey),
      'advert': signed.json,
      'jcs': jcs,
      'jcs_hex': _hex(utf8.encode(jcs)),
      'signing_input_hex': _hex(RemoteAdvertSigner.signingInput(signed.json)),
      'signature': signed.signature,
      'signature_hex': _hex(signature),
    };
  } finally {
    signer.dispose();
  }
}

Map<String, Object?> _party(
  SodiumSumo sodium,
  TestDevice device,
  Uint8List ephSecret,
  Uint8List nonce,
) => {
  'device_id': device.deviceId,
  'platform': device.platform,
  'seed': _hex(device.seed),
  'public_key': RemoteCodec.b64u(device.signer.publicKey),
  'eph_secret': _hex(ephSecret),
  'eph_public': _hex(x25519Public(sodium, ephSecret)),
  'nonce': _hex(nonce),
};

List<Map<String, Object?>> _messages(HelloPipe pipe) => [
  for (final record in pipe.log)
    {
      'from': record.fromRequester ? 'requester' : 'target',
      'msg': helloJson(record.body)['msg'],
      'text': utf8.decode(record.body),
      'hex': _hex(record.body),
    },
];

/// Re-derives the key schedule of a recorded handshake and checks the
/// Finished MACs on the wire.
Map<String, Object?> _keySchedule({
  required HelloPipe pipe,
  required Uint8List ss,
  required Uint8List ikm,
  required String linkId,
  bool fullMode = true,
}) {
  final bodies = [for (final r in pipe.log) r.body];
  final finishedAt = [
    for (var i = 0; i < bodies.length; i++)
      if (helloJson(bodies[i])['msg'] == 'finished') i,
  ];
  _check(finishedAt.length == 2, 'two finished messages');
  final h = finishedAt.first;
  final transcript = RemoteTranscript();
  for (var i = 0; i < h; i++) {
    transcript.add(bodies[i]);
  }
  final thH = transcript.hash();
  final keys = RemoteLinkKeys.derive(
    ikm: ikm,
    transcriptHash: thH,
    linkSalt: RemoteCodec.uuidBytes(linkId),
  );
  final macR = keys.requesterMac(thH);
  _check(
    remoteConstantTimeEquals(
      macR,
      RemoteCodec.tryB64u(helloJson(bodies[h])['mac'], length: 32)!,
    ),
    'requester finished mac',
  );
  transcript.add(bodies[h]);
  final thH1 = transcript.hash();
  final macT = keys.targetMac(thH1);
  _check(
    remoteConstantTimeEquals(
      macT,
      RemoteCodec.tryB64u(helloJson(bodies[h + 1])['mac'], length: 32)!,
    ),
    'target finished mac',
  );
  return {
    'ss': _hex(ss),
    'ikm': _hex(ikm),
    'link_salt': _hex(RemoteCodec.uuidBytes(linkId)),
    'th_h': _hex(thH),
    'ms': _hex(keys.masterSecret),
    'fk_r': _hex(keys.finishedRequesterKey),
    'fk_t': _hex(keys.finishedTargetKey),
    'mac_r': _hex(macR),
    'th_h1': _hex(thH1),
    'mac_t': _hex(macT),
    'k_r2t': _hex(keys.keyRequesterToTarget),
    'iv_r2t': _hex(keys.ivRequesterToTarget),
    'k_t2r': _hex(keys.keyTargetToRequester),
    'iv_t2r': _hex(keys.ivTargetToRequester),
    if (fullMode) 'grant_secret': _hex(keys.grantSecret),
  };
}

Map<String, Object?> _frame(
  RemoteFrameCipher cipher, {
  required int type,
  required int channelId,
  required int seq,
  required List<int> plaintext,
}) {
  final header = remoteFrameHeader(type: type, channelId: channelId, seq: seq);
  final body = cipher.seal(header, Uint8List.fromList(plaintext));
  return {
    'header': _hex(header),
    'plaintext': _hex(plaintext),
    'body': _hex(body),
  };
}

/// Every vector of protocol §18, built deterministically.
Future<Map<String, Object?>> buildRemoteAccessVectors(SodiumSumo sodium) async {
  final vectors = <String, Object?>{
    'description':
        'Atermius remote access v1 test vectors (protocol §18). Byte '
        'strings are lowercase hex unless the field is a wire value in '
        'b64u (public_key, signature, label_ct). Generated by '
        'apps/client/test/remote_access/crypto/vectors_test.dart with '
        'RA_WRITE_VECTORS=1.',
    'version': 1,
    'advert': _advertSection(sodium),
  };

  // ------------------------------------------------------------------
  // handshake_full_pin, then handshake_resume on the same devices.
  final clock = TestClock(DateTime.utc(2026, 12, 4, 10));
  final directory = TestDirectory();
  final reqEph = [fill(0x40), fill(0x44)];
  final reqNonce = [fill(0x50), fill(0x54)];
  final tgtEph = [fill(0x60), fill(0x64)];
  final tgtNonce = [fill(0x70), fill(0x74)];
  final srpA = fill(0xa0);
  final srpB = fill(0xc0);
  final argonSalt = fill(0xe0, 16);
  final srpSalt = fill(0xf0);
  final grantId = fill(0x11, 16);
  final target = TestDevice(
    sodium: sodium,
    deviceId: testTargetId,
    seed: fill(0x00),
    clock: clock,
    directory: directory,
    platform: 'windows',
    entropy: QueueEntropy(ephemeral: tgtEph, nonces: tgtNonce, srp: [srpB]),
    random: QueueRandom([argonSalt, srpSalt]),
    grantRandom: QueueRandom([grantId]),
  );
  final requester = TestDevice(
    sodium: sodium,
    deviceId: testRequesterId,
    seed: fill(0x20),
    clock: clock,
    directory: directory,
    entropy: QueueEntropy(ephemeral: reqEph, nonces: reqNonce, srp: [srpA]),
  );
  final gate = TestGate();
  try {
    await target.authority.setPin(vectorPin);
    final fullLinkId = uuidN(0x10);
    final full = await runLink(
      requester: requester,
      target: target,
      gate: gate,
      linkId: fullLinkId,
      prompt: TestPrompt(pins: [vectorPin]),
    );
    _check(full.requester.error == null, 'full handshake: ${full.requester}');
    _check(full.target.error == null, 'full handshake target');

    // SRP, recomputed from the inputs.
    final identity = RemoteSrp.identity(testAccountId, testTargetId);
    final password = RemoteSrp.stretch(
      sodium,
      pin: vectorPin,
      argonSalt: argonSalt,
      ops: RemoteSrp.argonOps,
      mem: RemoteSrp.argonMem,
    );
    final x = RemoteSrp.x(srpSalt, identity, password);
    final v = RemoteSrp.verifier(x);
    final a = RemoteSrp.privateValue(srpA);
    final b = RemoteSrp.privateValue(srpB);
    final publicA = RemoteSrp.publicA(a);
    final publicB = RemoteSrp.publicB(v, b);
    final u = RemoteSrp.u(publicA, publicB);
    final sR = RemoteSrp.requesterS(b: publicB, x: x, a: a, u: u);
    final sT = RemoteSrp.targetS(a: publicA, v: v, u: u, b: b);
    _check(sR == sT, 'SRP S agrees');
    final m1 = RemoteSrp.m1(publicA, publicB, sR);
    final m2 = RemoteSrp.m2(publicA, m1, sR);
    final kSrp = RemoteSrp.sessionKey(sR);
    final messages = [for (final r in full.pipe.log) helloJson(r.body)];
    _check(
      (messages[1]['pin']! as Map)['B'] ==
          RemoteCodec.b64u(RemoteSrp.pad(publicB)),
      'B on the wire',
    );
    _check(messages[2]['A'] == RemoteCodec.b64u(RemoteSrp.pad(publicA)), 'A');
    _check(messages[2]['M1'] == RemoteCodec.b64u(m1), 'M1 on the wire');
    _check(messages[3]['M2'] == RemoteCodec.b64u(m2), 'M2 on the wire');

    final ssFull = x25519(sodium, reqEph[0], x25519Public(sodium, tgtEph[0]));
    _check(
      remoteConstantTimeEquals(
        ssFull,
        x25519(sodium, tgtEph[0], x25519Public(sodium, reqEph[0])),
      ),
      'X25519 agrees',
    );
    final fullKeys = _keySchedule(
      pipe: full.pipe,
      ss: ssFull,
      ikm: Uint8List.fromList([...ssFull, ...kSrp]),
      linkId: fullLinkId,
    );
    final targetLink = full.target.link!;
    final grant = <String, Object?>{
      't': 'grant',
      'grant_id': targetLink.grantId,
      'expires_at': RemoteCodec.timestamp(targetLink.grantExpiresAt!),
      'idle_ttl': 1800,
    };
    _check(targetLink.grantId == RemoteCodec.b64u(grantId), 'grant id');

    vectors['srp'] = {
      'method': RemoteSrp.method,
      'N': _bigHex(RemoteSrp.n),
      'g': RemoteSrp.g.toInt(),
      'account_id': testAccountId,
      'target_device_id': testTargetId,
      'pin': vectorPin,
      'argon_salt': _hex(argonSalt),
      'argon_ops': RemoteSrp.argonOps,
      'argon_mem': RemoteSrp.argonMem,
      'srp_salt': _hex(srpSalt),
      'I': utf8.decode(identity),
      'P': utf8.decode(password),
      'x': _hex(RemoteSrp.bytes32(x)),
      'v': _bigHex(v),
      'k': _hex(RemoteSrp.bytes32(RemoteSrp.k())),
      'a': _hex(srpA),
      'b': _hex(srpB),
      'A': _bigHex(publicA),
      'B': _bigHex(publicB),
      'u': _hex(RemoteSrp.bytes32(u)),
      'S': _bigHex(sR),
      'M1': _hex(m1),
      'M2': _hex(m2),
      'K_srp': _hex(kSrp),
    };

    vectors['handshake_full_pin'] = {
      'account_id': testAccountId,
      'link_id': fullLinkId,
      'time': '2026-12-04T10:00:00Z',
      'requester': _party(sodium, requester, reqEph[0], reqNonce[0]),
      'target': _party(sodium, target, tgtEph[0], tgtNonce[0]),
      'pin': vectorPin,
      'argon_salt': _hex(argonSalt),
      'argon_ops': RemoteSrp.argonOps,
      'argon_mem': RemoteSrp.argonMem,
      'srp_salt': _hex(srpSalt),
      'srp_a': _hex(srpA),
      'srp_b': _hex(srpB),
      'messages': _messages(full.pipe),
      'k_srp': _hex(kSrp),
      ...fullKeys,
      'grant': grant,
    };

    // Frames: three per direction on the full handshake's link, starting
    // after the three HELLO frames each side sent.
    final rCipher = full.requester.link!.cipher;
    final tCipher = targetLink.cipher;
    final r2t = [
      _frame(
        rCipher,
        type: RemoteFrameType.open,
        channelId: 1,
        seq: 3,
        plaintext: utf8.encode(
          canonicalJson({
            'kind': 'egress.tcp',
            'host': '10.0.0.5',
            'port': 22,
            'window': 262144,
          }),
        ),
      ),
      _frame(
        rCipher,
        type: RemoteFrameType.data,
        channelId: 1,
        seq: 4,
        plaintext: utf8.encode('SSH-2.0-Atermius\r\n'),
      ),
      _frame(
        rCipher,
        type: RemoteFrameType.ping,
        channelId: 0,
        seq: 5,
        plaintext: fill(0x01, 8),
      ),
    ];
    final t2r = [
      _frame(
        tCipher,
        type: RemoteFrameType.ctrl,
        channelId: 0,
        seq: 3,
        plaintext: utf8.encode(canonicalJson(grant)),
      ),
      _frame(
        tCipher,
        type: RemoteFrameType.data,
        channelId: 1,
        seq: 4,
        plaintext: utf8.encode('SSH-2.0-OpenSSH_9.6\r\n'),
      ),
      _frame(
        tCipher,
        type: RemoteFrameType.pong,
        channelId: 0,
        seq: 5,
        plaintext: fill(0x01, 8),
      ),
    ];
    final tamperedBody = RemoteCodec.fromHex(r2t[0]['body']! as String);
    tamperedBody[tamperedBody.length - 1] ^= 0x01;
    vectors['frames'] = {
      'source': 'handshake_full_pin',
      'aad': 'ARL1 || link_salt || header',
      'nonce': 'iv || header[6..14]',
      'first_seq': 3,
      'requester_to_target': r2t,
      'target_to_requester': t2r,
      'tampered_tag': {
        'direction': 'requester_to_target',
        'expected_seq': 3,
        'header': r2t[0]['header'],
        'body': _hex(tamperedBody),
        'expect': 'fail',
      },
      'replayed_seq': {
        'direction': 'requester_to_target',
        'after': 'the three requester_to_target frames',
        'header': r2t[0]['header'],
        'body': r2t[0]['body'],
        'expect': 'fail',
      },
    };

    // Resume on a new link with the grant from the full handshake.
    deliverGrant(full);
    clock.now = DateTime.utc(2026, 12, 4, 10, 5);
    final resumeLinkId = uuidN(0x12);
    final resume = await runLink(
      requester: requester,
      target: target,
      gate: gate,
      linkId: resumeLinkId,
      prompt: TestPrompt(),
    );
    _check(resume.requester.error == null, 'resume: ${resume.requester}');
    _check(resume.requester.link!.auth == RemoteLinkAuth.resume, 'resumed');
    final ssResume = x25519(sodium, reqEph[1], x25519Public(sodium, tgtEph[1]));
    final grantSecret = RemoteCodec.fromHex(
      fullKeys['grant_secret']! as String,
    );
    vectors['handshake_resume'] = {
      'account_id': testAccountId,
      'link_id': resumeLinkId,
      'time': '2026-12-04T10:05:00Z',
      'grant_id': targetLink.grantId,
      'grant_secret': _hex(grantSecret),
      'requester': _party(sodium, requester, reqEph[1], reqNonce[1]),
      'target': _party(sodium, target, tgtEph[1], tgtNonce[1]),
      'messages': _messages(resume.pipe),
      ..._keySchedule(
        pipe: resume.pipe,
        ss: ssResume,
        ikm: Uint8List.fromList([...ssResume, ...grantSecret]),
        linkId: resumeLinkId,
        fullMode: false,
      ),
    };
  } finally {
    requester.dispose();
    target.dispose();
  }

  // ------------------------------------------------------------------
  // handshake_approval: PIN off, first contact, the target's user allows.
  {
    final clock = TestClock(DateTime.utc(2026, 12, 4, 10, 1));
    final directory = TestDirectory();
    final reqEph = fill(0x42);
    final reqNonce = fill(0x52);
    final tgtEph = fill(0x62);
    final tgtNonce = fill(0x72);
    final target = TestDevice(
      sodium: sodium,
      deviceId: testTargetId,
      seed: fill(0x00),
      clock: clock,
      directory: directory,
      platform: 'windows',
      entropy: QueueEntropy(ephemeral: [tgtEph], nonces: [tgtNonce]),
      grantRandom: QueueRandom([fill(0x12, 16)]),
    );
    final requester = TestDevice(
      sodium: sodium,
      deviceId: testRequesterId,
      seed: fill(0x20),
      clock: clock,
      directory: directory,
      entropy: QueueEntropy(ephemeral: [reqEph], nonces: [reqNonce]),
    );
    try {
      final linkId = uuidN(0x11);
      final result = await runLink(
        requester: requester,
        target: target,
        gate: TestGate(),
        linkId: linkId,
        prompt: TestPrompt(),
      );
      _check(result.requester.error == null, 'approval: ${result.requester}');
      _check(
        result.requester.link!.auth == RemoteLinkAuth.approval,
        'approval auth',
      );
      final ss = x25519(sodium, reqEph, x25519Public(sodium, tgtEph));
      vectors['handshake_approval'] = {
        'account_id': testAccountId,
        'link_id': linkId,
        'time': '2026-12-04T10:01:00Z',
        'requester': _party(sodium, requester, reqEph, reqNonce),
        'target': _party(sodium, target, tgtEph, tgtNonce),
        'messages': _messages(result.pipe),
        ..._keySchedule(pipe: result.pipe, ss: ss, ikm: ss, linkId: linkId),
      };
    } finally {
      requester.dispose();
      target.dispose();
    }
  }

  // ------------------------------------------------------------------
  // label (protocol §8).
  final accountKey = fill(0x33);
  final labelKey = RemoteSessionLabel.deriveKey(accountKey, testAccountId);
  final labelNonce = fill(0x24, 24);
  const sessionId = '00000000-0000-4000-8000-0000000000a1';
  final labelCt = RemoteSessionLabel.seal(
    sodium,
    labelKey: labelKey,
    deviceId: testTargetId,
    sessionId: sessionId,
    label: vectorLabel,
    nonce: labelNonce,
  );
  _check(
    RemoteSessionLabel.open(
          sodium,
          labelKey: labelKey,
          deviceId: testTargetId,
          sessionId: sessionId,
          labelCt: labelCt,
        ) ==
        vectorLabel,
    'label round trip',
  );
  vectors['label'] = {
    'account_key': _hex(accountKey),
    'account_id': testAccountId,
    'device_id': testTargetId,
    'session_id': sessionId,
    'nonce': _hex(labelNonce),
    'label': vectorLabel,
    'k_label': _hex(labelKey),
    'aad': 'atermius-ra-v1 label|$testTargetId|$sessionId',
    'label_ct': labelCt,
  };
  return vectors;
}

/// The vectors as committed: two-space indented JSON with a final newline.
String encodeRemoteAccessVectors(Map<String, Object?> vectors) =>
    '${const JsonEncoder.withIndent('  ').convert(vectors)}\n';
