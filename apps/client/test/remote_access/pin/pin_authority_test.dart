// PIN record, lockout and the pin_proof processing order (design §7.10,
// §7.11, §16; protocol §10.3).
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/crypto/codec.dart';
import 'package:aterm_client/remote_access/crypto/srp_pin.dart';
import 'package:aterm_client/remote_access/pin/lockout.dart';
import 'package:aterm_client/remote_access/pin/pin_authority.dart';
import 'package:aterm_client/remote_access/pin/pin_record.dart';
import 'package:aterm_client/remote_access/pin/pin_store.dart';
import 'package:aterm_client/remote_access/storage/scope.dart';
import 'package:aterm_client/remote_access/storage/scope_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import '../crypto/support/harness.dart';

const _pin = '246810';
const _wrong = '135790';

/// Records the order of pin.json writes and K_pin_store reads.
final class _LoggingFiles implements RemoteScopeFiles {
  _LoggingFiles(this.inner, this.log);

  final RemoteScopeFiles inner;
  final List<String> log;

  @override
  String? get path => inner.path;

  @override
  Future<T> locked<T>(String lockName, Future<T> Function() action) =>
      inner.locked(lockName, action);

  @override
  Future<Map<String, Object?>?> readJson(
    String name, {
    int maxBytes = remoteScopeMaxFileBytes,
  }) => inner.readJson(name, maxBytes: maxBytes);

  @override
  Future<bool> exists(String name) => inner.exists(name);

  @override
  Future<void> writeJson(String name, Map<String, Object?> value) {
    if (name == RemoteScopeFile.pin) {
      log.add('write failures=${value['failures']}');
    }
    return inner.writeJson(name, value);
  }

  @override
  Future<void> delete(String name) => inner.delete(name);

  @override
  Stream<void> watch(
    String name, {
    Duration interval = const Duration(milliseconds: 500),
  }) => inner.watch(name, interval: interval);
}

final class _LoggingSecrets implements RemoteDeviceSecrets {
  _LoggingSecrets(this.inner, this.log);

  final MemoryRemoteDeviceSecrets inner;
  final List<String> log;

  @override
  Future<String?> read(String name) {
    log.add('read key');
    return inner.read(name);
  }

  @override
  Future<void> write(String name, String value) => inner.write(name, value);
}

void main() {
  late SodiumSumo sodium;
  late TestClock clock;
  late MemoryRemoteScopeStore store;
  late MemoryRemoteDeviceSecrets secrets;
  late List<String> log;
  late RemoteAccessScope scope;
  final authorities = <RemotePinAuthorityImpl>[];

  setUpAll(() async {
    sodium = await SodiumSumoInit.init();
  });

  setUp(() {
    clock = TestClock();
    store = MemoryRemoteScopeStore();
    secrets = MemoryRemoteDeviceSecrets();
    log = [];
    scope = RemoteAccessScope(
      serverSpaceId: testServerSpace,
      accountId: testAccountId,
      deviceId: testTargetId,
    );
  });

  tearDown(() {
    for (final authority in authorities) {
      authority.dispose();
    }
    authorities.clear();
  });

  /// One instance (window) of the target; every instance shares [store]
  /// and [secrets]. Argon2 is cheap here: these tests do not cover it.
  RemotePinAuthorityImpl authority({bool logging = false}) {
    final files = MemoryRemoteScopeFiles(store);
    final made = RemotePinAuthorityImpl(
      sodium: sodium,
      store: RemotePinStore(
        files: logging ? _LoggingFiles(files, log) : files,
        scope: scope,
        secrets: logging ? _LoggingSecrets(secrets, log) : secrets,
        sodium: sodium,
      ),
      accountId: testAccountId,
      clock: clock.call,
      argonOps: 1,
      argonMem: 1024 * 1024,
    );
    authorities.add(made);
    return made;
  }

  var privateCounter = 0;
  BigInt newPrivate() => RemoteSrp.privateValue(fill(0x80 + privateCounter++));

  /// The requester's side of SRP for [pin].
  ({Uint8List a, Uint8List m1, Uint8List m2, Uint8List k}) prove(
    String pin,
    RemotePinChallenge challenge,
  ) {
    final password = RemoteSrp.stretch(
      sodium,
      pin: pin,
      argonSalt: challenge.argonSalt!,
      ops: challenge.argonOps,
      mem: challenge.argonMem,
    );
    final x = RemoteSrp.x(
      challenge.srpSalt!,
      RemoteSrp.identity(testAccountId, testTargetId),
      password,
    );
    final a = RemoteSrp.privateValue(fill(0x99));
    final publicA = RemoteSrp.publicA(a);
    final publicB = RemoteSrp.decode(challenge.publicB!);
    final u = RemoteSrp.u(publicA, publicB);
    final s = RemoteSrp.requesterS(b: publicB, x: x, a: a, u: u);
    final m1 = RemoteSrp.m1(publicA, publicB, s);
    return (
      a: RemoteSrp.pad(publicA),
      m1: m1,
      m2: RemoteSrp.m2(publicA, m1, s),
      k: RemoteSrp.sessionKey(s),
    );
  }

  /// A challenge and a proof for [pin] (wrong PINs give a wrong M1).
  Future<({RemotePinChallenge challenge, BigInt b, Uint8List a, Uint8List m1})>
  attempt(RemotePinAuthorityImpl target, String pin) async {
    late BigInt b;
    final challenge = await target.challenge(() => b = newPrivate());
    expect(challenge.ready, isTrue, reason: '${challenge.rejection}');
    final proof = prove(pin, challenge);
    return (challenge: challenge, b: b, a: proof.a, m1: proof.m1);
  }

  Future<RemotePinProofResult> check(
    RemotePinAuthorityImpl target,
    ({RemotePinChallenge challenge, BigInt b, Uint8List a, Uint8List m1}) at, {
    Uint8List? m1,
  }) => target.checkProof(
    generation: at.challenge.generation,
    privateB: at.b,
    publicB: at.challenge.publicB!,
    publicA: at.a,
    m1: m1 ?? at.m1,
  );

  Future<RemotePinRecord> record() async => (await RemotePinStore(
    files: MemoryRemoteScopeFiles(store),
    scope: scope,
    secrets: secrets,
    sodium: sodium,
  ).readRecord()).record;

  test('set, change, disable and reset each bump the generation', () async {
    final pin = authority();
    expect((await pin.status()).state, RemotePinState.off);
    expect((await pin.status()).generation, 0);
    await pin.setPin(_pin);
    expect(await pin.status(), isA<RemotePinStatus>());
    expect((await pin.status()).state, RemotePinState.on);
    expect(await pin.generation(), 1);
    await pin.setPin(_wrong);
    expect(await pin.generation(), 2);
    await pin.disable();
    expect((await pin.status()).state, RemotePinState.off);
    expect(await pin.generation(), 3);
    await pin.setPin(_pin);
    expect(await pin.generation(), 4);
    await pin.reset();
    expect((await pin.status()).state, RemotePinState.off);
    expect(await pin.generation(), 5);
    expect((await record()).hasVerifier, isFalse);
  });

  test('the policy is enforced and PINs are NFKC-normalised', () async {
    final pin = authority();
    for (final bad in ['12345', '111111', '1' * 33, '２２２２２２']) {
      await expectLater(pin.setPin(bad), throwsFormatException);
    }
    expect(await pin.generation(), 0);
    await pin.setPin('２４６８１０'); // full-width digits
    expect(await pin.verify(_pin), isTrue);
    expect(await pin.verify(_wrong), isFalse);
  });

  test('the verifier is stored only sealed with K_pin_store', () async {
    final pin = authority();
    await pin.setPin(_pin);
    final text = store.files[RemoteScopeFile.pin]!;
    expect(text, isNot(contains(_pin)));
    final json = jsonDecode(text) as Map;
    expect(json['device_id'], testTargetId);
    expect(json.containsKey('verifier'), isFalse);
    expect(RemoteCodec.tryB64u(json['verifier_ct'])!.length, 256 + 16);
    expect(secrets.values.keys, [scope.pinStoreKeyName]);
    expect('${await record()}', isNot(contains(json['verifier_ct'] as String)));
  });

  test('a correct proof returns M2 and K_srp and counts nothing', () async {
    final pin = authority();
    await pin.setPin(_pin);
    late BigInt b;
    final challenge = await pin.challenge(() => b = newPrivate());
    final proof = prove(_pin, challenge);
    final result = await pin.checkProof(
      generation: challenge.generation,
      privateB: b,
      publicB: challenge.publicB!,
      publicA: proof.a,
      m1: proof.m1,
    );
    expect(result.ok, isTrue);
    expect(result.m2, proof.m2);
    expect(result.sessionKey, proof.k);
    final after = await record();
    expect(after.failures, 0);
    expect(after.failureTimes, isEmpty);
  });

  test('a wrong M1 is counted before it is verified', () async {
    await authority().setPin(_pin);
    final pin = authority(logging: true);
    final at = await attempt(pin, _wrong);
    log.clear();
    final result = await check(pin, at);
    expect(result.rejection!.code, RemoteErrorCode.pinInvalid);
    expect(result.rejection!.attemptsLeft, 4);
    // The failure is on disk before the verifier is even decrypted.
    expect(log, ['write failures=1', 'read key']);
    expect((await record()).failures, 1);
  });

  test(
    'the 5th failure locks for 30 s; locked attempts are not counted',
    () async {
      final pin = authority();
      await pin.setPin(_pin);
      final at = await attempt(pin, _wrong);
      final codes = <String>[];
      final left = <int?>[];
      for (var i = 0; i < 5; i++) {
        final result = await check(pin, at);
        codes.add(result.rejection!.code);
        left.add(result.rejection!.attemptsLeft);
      }
      expect(codes, [
        ...List.filled(4, RemoteErrorCode.pinInvalid),
        RemoteErrorCode.pinLocked,
      ]);
      expect(left.take(4), [4, 3, 2, 1]);
      final locked = await check(pin, at);
      expect(locked.rejection!.code, RemoteErrorCode.pinLocked);
      expect(locked.rejection!.retryAfter, const Duration(seconds: 30));
      expect((await record()).failures, 5);
      // Even the right PIN is refused while locked.
      final right = prove(_pin, at.challenge);
      expect(
        (await check(pin, at, m1: right.m1)).rejection!.code,
        RemoteErrorCode.pinLocked,
      );
      final status = await pin.status();
      expect(status.state, RemotePinState.locked);
      expect(status.lockedUntil, clock.now.add(const Duration(seconds: 30)));
      final challenge = await pin.challenge(newPrivate);
      expect(challenge.rejection!.code, RemoteErrorCode.pinLocked);
      await expectLater(
        pin.verify(_pin),
        throwsA(isA<RemoteAccessException>()),
      );

      clock.advance(const Duration(seconds: 30));
      final sixth = await check(pin, await attempt(pin, _wrong));
      expect(sixth.rejection!.code, RemoteErrorCode.pinLocked);
      expect(sixth.rejection!.retryAfter, const Duration(seconds: 60));
      clock.advance(const Duration(seconds: 60));
      final ok = await attempt(pin, _pin);
      expect((await check(pin, ok)).ok, isTrue);
      expect((await record()).failures, 0);
      expect((await record()).failureTimes, hasLength(6));
    },
  );

  test('20 consecutive failures hard-lock, and the lock persists', () async {
    final pin = authority();
    await pin.setPin(_pin);
    RemotePinProofResult? last;
    for (var i = 1; i <= 20; i++) {
      last = await check(pin, await attempt(pin, _wrong));
      if (i >= 5 && i < 20) {
        expect(last.rejection!.code, RemoteErrorCode.pinLocked, reason: '$i');
        clock.advance(RemotePinLockout.delayFor(i));
      }
    }
    expect(last!.rejection!.code, RemoteErrorCode.pinHardLocked);
    expect(RemotePinLockout.delayFor(12), const Duration(minutes: 60));

    // A new instance (another window, or after a restart) sees it.
    final restarted = authority();
    expect((await restarted.status()).state, RemotePinState.hardLocked);
    final challenge = await restarted.challenge(newPrivate);
    expect(challenge.rejection!.code, RemoteErrorCode.pinHardLocked);
    clock.advance(const Duration(days: 2));
    expect((await restarted.status()).state, RemotePinState.hardLocked);
    await expectLater(
      restarted.verify(_pin),
      throwsA(
        isA<RemoteAccessException>().having(
          (e) => e.code,
          'code',
          RemoteErrorCode.pinHardLocked,
        ),
      ),
    );

    // Only a local reset clears it.
    final before = await restarted.generation();
    await restarted.reset();
    final status = await restarted.status();
    expect(status.state, RemotePinState.off);
    expect(status.consecutiveFailures, 0);
    expect(status.generation, before + 1);
    expect((await record()).hardLocked, isFalse);
    expect((await record()).failureTimes, isEmpty);
  });

  test('50 failures within 24 h hard-lock even between successes', () async {
    final pin = authority();
    await pin.setPin(_pin);
    for (var round = 0; round < 12; round++) {
      for (var i = 0; i < 4; i++) {
        final wrong = await check(pin, await attempt(pin, _wrong));
        expect(wrong.rejection!.code, RemoteErrorCode.pinInvalid);
      }
      expect((await check(pin, await attempt(pin, _pin))).ok, isTrue);
      clock.advance(const Duration(minutes: 5));
    }
    expect((await record()).failureTimes, hasLength(48));
    await check(pin, await attempt(pin, _wrong));
    final fiftieth = await check(pin, await attempt(pin, _wrong));
    expect(fiftieth.rejection!.code, RemoteErrorCode.pinHardLocked);
  });

  test('old failures leave the 24 h window', () async {
    final pin = authority();
    await pin.setPin(_pin);
    for (var i = 0; i < 4; i++) {
      await check(pin, await attempt(pin, _wrong));
    }
    expect((await check(pin, await attempt(pin, _pin))).ok, isTrue);
    clock.advance(const Duration(hours: 25));
    await check(pin, await attempt(pin, _wrong));
    expect((await record()).failureTimes, hasLength(1));
  });

  test(
    '10 concurrent proofs in two windows never test more guesses than allowed',
    () async {
      await authority().setPin(_pin);
      final windows = [authority(logging: true), authority(logging: true)];
      final attempts = [
        for (var i = 0; i < 10; i++) await attempt(windows[i % 2], _wrong),
      ];
      log.clear();
      final results = await Future.wait([
        for (var i = 0; i < 10; i++) check(windows[i % 2], attempts[i]),
      ]);
      final codes = [for (final r in results) r.rejection!.code];
      expect(codes.where((c) => c == RemoteErrorCode.pinInvalid), hasLength(4));
      expect(codes.where((c) => c == RemoteErrorCode.pinLocked), hasLength(6));
      expect((await record()).failures, 5);
      // Five guesses were tested: the verifier was opened five times, each
      // after the failure had been written.
      expect(log.where((e) => e == 'read key'), hasLength(5));
      for (var i = 0; i < log.length; i++) {
        if (log[i] == 'read key') {
          expect(log[i - 1], startsWith('write failures='));
        }
      }
    },
  );

  test(
    'a generation change between target_hello and pin_proof is PIN_CHANGED',
    () async {
      final pin = authority();
      await pin.setPin(_pin);
      final at = await attempt(pin, _pin);
      await authority().setPin(_wrong); // another window changes the PIN
      final result = await check(pin, at);
      expect(result.rejection!.code, RemoteErrorCode.pinChanged);
      expect((await record()).failures, 0, reason: 'not counted');

      final again = await attempt(pin, _wrong);
      await authority().disable();
      expect(
        (await check(pin, again)).rejection!.code,
        RemoteErrorCode.pinChanged,
      );
    },
  );

  test('verify counts toward the lockout and rolls back on success', () async {
    final pin = authority();
    await pin.setPin(_pin);
    expect(await pin.verify(_wrong), isFalse);
    expect(await pin.verify(_wrong), isFalse);
    expect((await record()).failures, 2);
    expect(await pin.verify(_pin), isTrue);
    final after = await record();
    expect(after.failures, 0);
    expect(after.failureTimes, hasLength(2));
  });

  test('a pin.json from another device is treated as absent', () async {
    final pin = authority();
    await pin.setPin(_pin);
    final json = Map<String, Object?>.from(
      jsonDecode(store.files[RemoteScopeFile.pin]!) as Map,
    );
    store.setRaw(
      RemoteScopeFile.pin,
      jsonEncode({...json, 'device_id': uuidN(0x55), 'hard_locked': true}),
    );
    final status = await pin.status();
    expect(status.state, RemotePinState.off);
    expect(status.generation, 0);
    expect((await pin.challenge(newPrivate)).enabled, isFalse);
    await pin.setPin(_pin);
    expect((await record()).deviceId, testTargetId);
  });

  test(
    'an undecryptable verifier or a missing key reads as hard-locked',
    () async {
      final pin = authority();
      await pin.setPin(_pin);
      // Another K_pin_store (for example the secure store was reset).
      secrets.values[scope.pinStoreKeyName] = RemoteCodec.b64u(fill(0x31));
      expect((await pin.status()).state, RemotePinState.hardLocked);
      final challenge = await pin.challenge(newPrivate);
      expect(challenge.rejection!.code, RemoteErrorCode.pinHardLocked);
      expect(challenge.publicB, isNull);

      secrets.values.clear();
      expect((await pin.status()).state, RemotePinState.hardLocked);
      await expectLater(
        pin.verify(_pin),
        throwsA(isA<RemoteAccessException>()),
      );

      // A local reset recovers; a new key is created with the next PIN.
      await pin.reset();
      await pin.setPin(_pin);
      expect((await pin.status()).state, RemotePinState.on);
      expect(await pin.verify(_pin), isTrue);
    },
  );

  test('a corrupt pin.json fails closed', () async {
    final pin = authority();
    await pin.setPin(_pin);
    for (final raw in [
      'garbage',
      jsonEncode({'v': 1, 'device_id': testTargetId, 'enabled': 'yes'}),
      jsonEncode({'v': 2, 'device_id': testTargetId}),
    ]) {
      store.setRaw(RemoteScopeFile.pin, raw);
      expect(
        (await pin.status()).state,
        RemotePinState.hardLocked,
        reason: raw,
      );
      expect(
        (await pin.challenge(newPrivate)).rejection!.code,
        RemoteErrorCode.pinHardLocked,
      );
    }
  });

  test('changes reach other windows', () async {
    final watcher = authority();
    final statuses = <RemotePinStatus>[];
    final sub = watcher.changes.listen(statuses.add);
    await Future<void>.delayed(Duration.zero);
    await authority().setPin(_pin);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await authority().disable();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await sub.cancel();
    expect(statuses.map((s) => s.state), [
      RemotePinState.on,
      RemotePinState.off,
    ]);
    expect(statuses.last.generation, 2);
  });

  test('records never print key material', () {
    final record = RemotePinRecord(
      deviceId: testTargetId,
      enabled: true,
      generation: 3,
      srpSalt: fill(1),
      verifierCt: fill(2, 272),
      verifierNonce: fill(3, 24),
      argonSalt: fill(4, 16),
      ops: 3,
      mem: RemoteSrp.argonMem,
    );
    final text = '$record';
    for (final secret in [fill(1), fill(2, 272), fill(4, 16)]) {
      expect(text, isNot(contains(RemoteCodec.b64u(secret))));
      expect(text, isNot(contains(RemoteCodec.hex(secret))));
    }
  });
}
