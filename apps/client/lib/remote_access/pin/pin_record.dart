import 'package:flutter/foundation.dart';

import '../crypto/codec.dart';

/// pin.json (design §16): `{v, device_id, enabled, generation, srp_salt,
/// verifier_ct, verifier_nonce, argon_salt, ops, mem, failures,
/// failure_times[], locked_until, hard_locked}`.
///
/// The SRP verifier exists only as `verifier_ct`, sealed with K_pin_store
/// from the platform secure store. [toString] never prints key material.
@immutable
class RemotePinRecord {
  const RemotePinRecord({
    required this.deviceId,
    required this.enabled,
    required this.generation,
    this.srpSalt,
    this.verifierCt,
    this.verifierNonce,
    this.argonSalt,
    this.ops = 0,
    this.mem = 0,
    this.failures = 0,
    this.failureTimes = const [],
    this.lockedUntil,
    this.hardLocked = false,
  });

  /// An absent record (PIN off, generation 0).
  const RemotePinRecord.off(this.deviceId, {this.generation = 0})
    : enabled = false,
      srpSalt = null,
      verifierCt = null,
      verifierNonce = null,
      argonSalt = null,
      ops = 0,
      mem = 0,
      failures = 0,
      failureTimes = const [],
      lockedUntil = null,
      hardLocked = false;

  static const version = 1;

  final String deviceId;
  final bool enabled;
  final int generation;
  final Uint8List? srpSalt;
  final Uint8List? verifierCt;
  final Uint8List? verifierNonce;
  final Uint8List? argonSalt;
  final int ops;
  final int mem;

  /// Consecutive failures.
  final int failures;

  /// Failures within the last 24 h.
  final List<DateTime> failureTimes;
  final DateTime? lockedUntil;
  final bool hardLocked;

  bool get hasVerifier =>
      srpSalt != null &&
      verifierCt != null &&
      verifierNonce != null &&
      argonSalt != null;

  RemotePinRecord copyWith({
    bool? enabled,
    int? generation,
    Uint8List? srpSalt,
    Uint8List? verifierCt,
    Uint8List? verifierNonce,
    Uint8List? argonSalt,
    int? ops,
    int? mem,
    int? failures,
    List<DateTime>? failureTimes,
    DateTime? lockedUntil,
    bool clearLockedUntil = false,
    bool? hardLocked,
    bool clearVerifier = false,
  }) => RemotePinRecord(
    deviceId: deviceId,
    enabled: enabled ?? this.enabled,
    generation: generation ?? this.generation,
    srpSalt: clearVerifier ? null : (srpSalt ?? this.srpSalt),
    verifierCt: clearVerifier ? null : (verifierCt ?? this.verifierCt),
    verifierNonce: clearVerifier ? null : (verifierNonce ?? this.verifierNonce),
    argonSalt: clearVerifier ? null : (argonSalt ?? this.argonSalt),
    ops: clearVerifier ? 0 : (ops ?? this.ops),
    mem: clearVerifier ? 0 : (mem ?? this.mem),
    failures: failures ?? this.failures,
    failureTimes: failureTimes ?? this.failureTimes,
    lockedUntil: clearLockedUntil ? null : (lockedUntil ?? this.lockedUntil),
    hardLocked: hardLocked ?? this.hardLocked,
  );

  Map<String, Object?> toJson() => {
    'v': version,
    'device_id': deviceId,
    'enabled': enabled,
    'generation': generation,
    'srp_salt': srpSalt == null ? null : RemoteCodec.b64u(srpSalt!),
    'verifier_ct': verifierCt == null ? null : RemoteCodec.b64u(verifierCt!),
    'verifier_nonce': verifierNonce == null
        ? null
        : RemoteCodec.b64u(verifierNonce!),
    'argon_salt': argonSalt == null ? null : RemoteCodec.b64u(argonSalt!),
    'ops': ops,
    'mem': mem,
    'failures': failures,
    'failure_times': [for (final t in failureTimes) RemoteCodec.timestamp(t)],
    'locked_until': lockedUntil == null
        ? null
        : RemoteCodec.timestamp(lockedUntil!),
    'hard_locked': hardLocked,
  };

  /// Parses a record for [deviceId]. See [RemotePinRecordRead].
  static RemotePinRecordRead read(Map<String, Object?>? json, String deviceId) {
    if (json == null) return RemotePinRecordRead.absent(deviceId);
    final owner = json['device_id'];
    if (owner is String && owner != deviceId) {
      // A copy restored from another device is ignored as absent (§16).
      return RemotePinRecordRead.absent(deviceId);
    }
    try {
      if (json['v'] != version || owner != deviceId) {
        throw const FormatException();
      }
      Uint8List? bytes(String key, int? length) {
        final value = json[key];
        if (value == null) return null;
        final decoded = RemoteCodec.tryB64u(value, length: length);
        if (decoded == null) throw const FormatException();
        return decoded;
      }

      int integer(String key) {
        final value = json[key];
        if (value is! int || value < 0) throw const FormatException();
        return value;
      }

      bool flag(String key) {
        final value = json[key];
        if (value is! bool) throw const FormatException();
        return value;
      }

      final times = json['failure_times'];
      if (times is! List) throw const FormatException();
      final failureTimes = [
        for (final t in times)
          RemoteCodec.tryTimestamp(t) ?? (throw const FormatException()),
      ];
      final locked = json['locked_until'];
      final record = RemotePinRecord(
        deviceId: deviceId,
        enabled: flag('enabled'),
        generation: integer('generation'),
        srpSalt: bytes('srp_salt', 32),
        verifierCt: bytes('verifier_ct', null),
        verifierNonce: bytes('verifier_nonce', 24),
        argonSalt: bytes('argon_salt', 16),
        ops: integer('ops'),
        mem: integer('mem'),
        failures: integer('failures'),
        failureTimes: failureTimes,
        lockedUntil: locked == null
            ? null
            : (RemoteCodec.tryTimestamp(locked) ??
                  (throw const FormatException())),
        hardLocked: flag('hard_locked'),
      );
      if (record.enabled && !record.hasVerifier) throw const FormatException();
      return RemotePinRecordRead(record, corrupt: false);
    } on FormatException {
      // Ours but unreadable: fail closed (the PIN reads as hard-locked).
      final generation = json['generation'];
      return RemotePinRecordRead(
        RemotePinRecord(
          deviceId: deviceId,
          enabled: true,
          generation: generation is int && generation >= 0 ? generation : 0,
          hardLocked: true,
        ),
        corrupt: true,
      );
    }
  }

  @override
  String toString() =>
      'RemotePinRecord(enabled: $enabled, generation: $generation, '
      'failures: $failures, hardLocked: $hardLocked)';
}

/// Result of reading pin.json.
@immutable
class RemotePinRecordRead {
  const RemotePinRecordRead(this.record, {required this.corrupt});

  RemotePinRecordRead.absent(String deviceId)
    : record = RemotePinRecord.off(deviceId),
      corrupt = false;

  final RemotePinRecord record;

  /// The file belongs to this device but could not be parsed; the PIN is
  /// treated as hard-locked until a local reset.
  final bool corrupt;
}
