import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sodium/sodium_sumo.dart';

import '../contracts.dart';
import '../crypto/codec.dart';
import '../crypto/srp_pin.dart';
import 'lockout.dart';
import 'pin_policy.dart';
import 'pin_record.dart';
import 'pin_store.dart';

/// What `target_hello` needs for `auth: "pin"` (protocol §10.2), or the lock
/// that applies before any SRP work.
@immutable
class RemotePinChallenge {
  const RemotePinChallenge._({
    required this.enabled,
    required this.generation,
    this.rejection,
    this.argonSalt,
    this.argonOps = 0,
    this.argonMem = 0,
    this.srpSalt,
    this.publicB,
  });

  /// The PIN is on, not locked, and B was computed from the verifier.
  bool get ready => enabled && rejection == null && publicB != null;

  final bool enabled;
  final int generation;

  /// `PIN_LOCKED` / `PIN_HARD_LOCKED` when a lock applies.
  final RemoteAccessException? rejection;
  final Uint8List? argonSalt;
  final int argonOps;
  final int argonMem;
  final Uint8List? srpSalt;

  /// `B`, 256 bytes.
  final Uint8List? publicB;

  @override
  String toString() =>
      'RemotePinChallenge(enabled: $enabled, generation: $generation)';
}

/// Outcome of a `pin_proof` (protocol §10.3).
@immutable
class RemotePinProofResult {
  const RemotePinProofResult._({this.rejection, this.m2, this.sessionKey});

  final RemoteAccessException? rejection;
  final Uint8List? m2;

  /// `K_srp`, mixed into the link keys.
  final Uint8List? sessionKey;

  bool get ok => rejection == null;

  @override
  String toString() => ok
      ? 'RemotePinProofResult(ok)'
      : 'RemotePinProofResult(${rejection!.code})';
}

/// [RemotePinAuthority] over pin.json (design §7.10, §7.11).
///
/// Every operation re-reads the record under the device-wide `pin` lock; the
/// verifier is decrypted only for the computation that needs it and is never
/// kept. `pin_proof` checks count the failure before verifying, compare `M1`
/// in constant time and roll the failure back on success.
final class RemotePinAuthorityImpl implements RemotePinAuthority {
  RemotePinAuthorityImpl({
    required SodiumSumo sodium,
    required this._store,
    required this._accountId,
    DateTime Function()? clock,
    Uint8List Function(int length)? randomBytes,
    @visibleForTesting this._argonOps = RemoteSrp.argonOps,
    @visibleForTesting this._argonMem = RemoteSrp.argonMem,
  }) : _sodium = sodium,
       _clock = clock ?? DateTime.now,
       _random = randomBytes ?? sodium.randombytes.buf;

  final SodiumSumo _sodium;
  final RemotePinStore _store;
  final String _accountId;
  final DateTime Function() _clock;
  final Uint8List Function(int length) _random;
  final int _argonOps;
  final int _argonMem;

  StreamController<RemotePinStatus>? _changes;
  StreamSubscription<void>? _watch;
  RemotePinStatus? _lastEmitted;
  bool _disposed = false;

  String get deviceId => _store.deviceId;
  String get accountId => _accountId;

  Uint8List get _identity => RemoteSrp.identity(_accountId, deviceId);

  @override
  Future<RemotePinStatus> status() async {
    final record = (await _store.readRecord()).record;
    return _statusOf(record, await _verifierUsable(record));
  }

  /// The current PIN `generation` (0 when there is no record).
  Future<int> generation() async =>
      (await _store.readRecord()).record.generation;

  Future<bool> _verifierUsable(RemotePinRecord record) async {
    if (!record.enabled || record.hardLocked) return true;
    final verifier = await _store.openVerifier(record);
    if (verifier == null) return false;
    remoteWipe(verifier);
    return true;
  }

  RemotePinStatus _statusOf(RemotePinRecord record, bool verifierUsable) {
    if (!record.enabled) {
      return RemotePinStatus(
        state: RemotePinState.off,
        generation: record.generation,
      );
    }
    if (record.hardLocked || !verifierUsable) {
      return RemotePinStatus(
        state: RemotePinState.hardLocked,
        consecutiveFailures: record.failures,
        generation: record.generation,
      );
    }
    final until = record.lockedUntil;
    if (until != null && until.isAfter(_clock())) {
      return RemotePinStatus(
        state: RemotePinState.locked,
        lockedUntil: until,
        consecutiveFailures: record.failures,
        generation: record.generation,
      );
    }
    return RemotePinStatus(
      state: RemotePinState.on,
      consecutiveFailures: record.failures,
      generation: record.generation,
    );
  }

  @override
  Stream<RemotePinStatus> get changes {
    final existing = _changes;
    if (existing != null) return existing.stream;
    late final StreamController<RemotePinStatus> controller;
    controller = StreamController<RemotePinStatus>.broadcast(
      onListen: () {
        _watch = _store.changes.listen((_) => unawaited(_emit()));
        unawaited(_prime());
      },
      onCancel: () {
        unawaited(_watch?.cancel());
        _watch = null;
      },
    );
    _changes = controller;
    return controller.stream;
  }

  Future<void> _prime() async {
    try {
      _lastEmitted ??= await status();
    } on Object {
      // Emitted on the next change.
    }
  }

  Future<void> _emit() async {
    final controller = _changes;
    if (controller == null || !controller.hasListener || _disposed) return;
    final RemotePinStatus next;
    try {
      next = await status();
    } on Object {
      return;
    }
    final last = _lastEmitted;
    if (last != null &&
        last.state == next.state &&
        last.generation == next.generation &&
        last.consecutiveFailures == next.consecutiveFailures &&
        last.lockedUntil == next.lockedUntil) {
      return;
    }
    _lastEmitted = next;
    if (!controller.isClosed) controller.add(next);
  }

  Future<T> _locked<T>(Future<T> Function() action) async {
    try {
      return await _store.locked(action);
    } finally {
      unawaited(_emit());
    }
  }

  Uint8List _stretch(
    String pin,
    Uint8List argonSalt, {
    required int ops,
    required int mem,
  }) => RemoteSrp.stretch(
    _sodium,
    pin: pin,
    argonSalt: argonSalt,
    ops: ops,
    mem: mem,
  );

  @override
  Future<void> setPin(String pin) async {
    final normalized = RemotePinPolicy.validate(pin);
    final argonSalt = _random(RemoteSrp.argonSaltBytes);
    final srpSalt = _random(RemoteSrp.srpSaltBytes);
    final password = _stretch(
      normalized,
      argonSalt,
      ops: _argonOps,
      mem: _argonMem,
    );
    final Uint8List verifier;
    try {
      verifier = RemoteSrp.pad(
        RemoteSrp.verifier(RemoteSrp.x(srpSalt, _identity, password)),
      );
    } finally {
      remoteWipe(password);
    }
    try {
      await _locked(() async {
        // Sealing under the lock keeps two windows from creating two keys.
        final sealed = await _store.sealVerifier(verifier);
        final current = (await _store.readRecord()).record;
        await _store.writeRecord(
          RemotePinRecord(
            deviceId: deviceId,
            enabled: true,
            generation: current.generation + 1,
            srpSalt: srpSalt,
            verifierCt: sealed.ciphertext,
            verifierNonce: sealed.nonce,
            argonSalt: argonSalt,
            ops: _argonOps,
            mem: _argonMem,
          ),
        );
      });
    } finally {
      remoteWipe(verifier);
    }
  }

  @override
  Future<bool> verify(String pin) => _locked(() async {
    final now = _clock();
    final before = (await _store.readRecord()).record;
    if (!before.enabled) return false;
    final lock = RemotePinLockout.activeLock(before, now);
    if (lock != null) throw lock;
    final after = RemotePinLockout.recordFailure(before, now);
    await _store.writeRecord(after);
    final stored = await _store.openVerifier(before);
    if (stored == null) {
      throw const RemoteAccessException(RemoteErrorCode.pinHardLocked);
    }
    final password = _stretch(
      pin,
      before.argonSalt!,
      ops: before.ops,
      mem: before.mem,
    );
    final Uint8List candidate;
    try {
      candidate = RemoteSrp.pad(
        RemoteSrp.verifier(RemoteSrp.x(before.srpSalt!, _identity, password)),
      );
    } finally {
      remoteWipe(password);
    }
    final ok = remoteConstantTimeEquals(candidate, stored);
    remoteWipe(candidate);
    remoteWipe(stored);
    if (ok) await _store.writeRecord(RemotePinLockout.recordSuccess(before));
    return ok;
  });

  @override
  Future<void> disable() => _wipe();

  @override
  Future<void> reset() => _wipe();

  Future<void> _wipe() => _locked(() async {
    final current = (await _store.readRecord()).record;
    await _store.writeRecord(
      RemotePinRecord.off(deviceId, generation: current.generation + 1),
    );
  });

  /// `target_hello` with the PIN on: computes `B = k*v + g^b` from a freshly
  /// decrypted verifier, or reports the lock that applies (not counted).
  /// [newPrivateB] is called only when B is computed.
  Future<RemotePinChallenge> challenge(BigInt Function() newPrivateB) =>
      _store.locked(() async {
        final record = (await _store.readRecord()).record;
        if (!record.enabled) {
          return RemotePinChallenge._(
            enabled: false,
            generation: record.generation,
          );
        }
        final lock = RemotePinLockout.activeLock(record, _clock());
        if (lock != null) {
          return RemotePinChallenge._(
            enabled: true,
            generation: record.generation,
            rejection: lock,
          );
        }
        final verifier = await _store.openVerifier(record);
        if (verifier == null) {
          return RemotePinChallenge._(
            enabled: true,
            generation: record.generation,
            rejection: const RemoteAccessException(
              RemoteErrorCode.pinHardLocked,
            ),
          );
        }
        final v = RemoteSrp.decode(verifier);
        remoteWipe(verifier);
        return RemotePinChallenge._(
          enabled: true,
          generation: record.generation,
          argonSalt: record.argonSalt,
          argonOps: record.ops,
          argonMem: record.mem,
          srpSalt: record.srpSalt,
          publicB: RemoteSrp.pad(RemoteSrp.publicB(v, newPrivateB())),
        );
      });

  /// `pin_proof` processing order of protocol §10.3.
  Future<RemotePinProofResult> checkProof({
    required int generation,
    required BigInt privateB,
    required Uint8List publicB,
    required Uint8List publicA,
    required Uint8List m1,
  }) => _locked(() async {
    final now = _clock();
    final before = (await _store.readRecord()).record;
    // 2. Generation and lockout, before anything is counted.
    if (!before.enabled || before.generation != generation) {
      return const RemotePinProofResult._(
        rejection: RemoteAccessException(RemoteErrorCode.pinChanged),
      );
    }
    final lock = RemotePinLockout.activeLock(before, now);
    if (lock != null) return RemotePinProofResult._(rejection: lock);
    // 3. Count the failure and persist it before verifying.
    final after = RemotePinLockout.recordFailure(before, now);
    await _store.writeRecord(after);
    final failure = RemotePinProofResult._(
      rejection: RemotePinLockout.failure(after, now),
    );
    // 4. Expected M1, compared on the 32 bytes in constant time.
    final a = RemoteSrp.decode(publicA);
    if (!RemoteSrp.validPublic(a)) return failure;
    final verifier = await _store.openVerifier(before);
    if (verifier == null) {
      return const RemotePinProofResult._(
        rejection: RemoteAccessException(RemoteErrorCode.pinHardLocked),
      );
    }
    final v = RemoteSrp.decode(verifier);
    remoteWipe(verifier);
    final b = RemoteSrp.decode(publicB);
    final u = RemoteSrp.u(a, b);
    if (u == BigInt.zero) return failure;
    final s = RemoteSrp.targetS(a: a, v: v, u: u, b: privateB);
    final expected = RemoteSrp.m1(a, b, s);
    final ok = remoteConstantTimeEquals(expected, m1);
    remoteWipe(expected);
    if (!ok) return failure;
    // 5. Success: roll the failure back.
    await _store.writeRecord(RemotePinLockout.recordSuccess(before));
    return RemotePinProofResult._(
      m2: RemoteSrp.m2(a, m1, s),
      sessionKey: RemoteSrp.sessionKey(s),
    );
  });

  void dispose() {
    _disposed = true;
    unawaited(_watch?.cancel());
    _watch = null;
    unawaited(_changes?.close());
  }
}
