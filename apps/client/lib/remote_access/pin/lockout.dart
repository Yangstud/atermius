import '../contracts.dart';
import 'pin_record.dart';

/// PIN lockout schedule (design §7.11), shared by every window through
/// pin.json:
///
/// | consecutive failures | effect |
/// |---|---|
/// | 1-4 | `PIN_INVALID` with `attempts_left` |
/// | 5th and later | locked for `30 s x 2^(n-5)`, at most 60 min (`PIN_LOCKED`) |
/// | 20 consecutive, or 50 within 24 h | hard lock (`PIN_HARD_LOCKED`) |
abstract final class RemotePinLockout {
  static const freeAttempts = 5;
  static const baseDelay = Duration(seconds: 30);
  static const maxDelay = Duration(minutes: 60);
  static const hardLockConsecutive = 20;
  static const hardLockWindowCount = 50;
  static const window = Duration(hours: 24);

  /// Lock duration after the [failures]-th consecutive failure (>= 5).
  static Duration delayFor(int failures) {
    if (failures < freeAttempts) return Duration.zero;
    final exponent = failures - freeAttempts;
    if (exponent >= 7) return maxDelay; // 30 s * 2^7 > 60 min
    final delay = baseDelay * (1 << exponent);
    return delay > maxDelay ? maxDelay : delay;
  }

  /// The record after one more failure at [now] (counted before the proof is
  /// verified, protocol §10.3).
  static RemotePinRecord recordFailure(RemotePinRecord record, DateTime now) {
    final failures = record.failures + 1;
    final times = [
      ...record.failureTimes.where((t) => now.difference(t) < window),
      now,
    ];
    final hard =
        record.hardLocked ||
        failures >= hardLockConsecutive ||
        times.length >= hardLockWindowCount;
    final delay = delayFor(failures);
    return record.copyWith(
      failures: failures,
      failureTimes: times,
      hardLocked: hard,
      lockedUntil: hard || delay == Duration.zero ? null : now.add(delay),
      clearLockedUntil: hard || delay == Duration.zero,
    );
  }

  /// The record after a success: the pre-attempt state with the consecutive
  /// counter reset (the 24 h entry added for this attempt is dropped).
  static RemotePinRecord recordSuccess(RemotePinRecord before) =>
      before.copyWith(failures: 0, clearLockedUntil: true);

  /// The rejection that applies before any proof is checked, or null.
  static RemoteAccessException? activeLock(
    RemotePinRecord record,
    DateTime now,
  ) {
    if (record.hardLocked) {
      return const RemoteAccessException(RemoteErrorCode.pinHardLocked);
    }
    final until = record.lockedUntil;
    if (until != null && until.isAfter(now)) {
      return RemoteAccessException(
        RemoteErrorCode.pinLocked,
        retryAfter: retryAfter(until, now),
      );
    }
    return null;
  }

  /// Whole seconds until [until], at least 1.
  static Duration retryAfter(DateTime until, DateTime now) {
    final micros = until.difference(now).inMicroseconds;
    final seconds =
        (micros + Duration.microsecondsPerSecond - 1) ~/
        Duration.microsecondsPerSecond;
    return Duration(seconds: seconds < 1 ? 1 : seconds);
  }

  /// The rejection for a failure that was just recorded in [after].
  static RemoteAccessException failure(RemotePinRecord after, DateTime now) {
    if (after.hardLocked) {
      return const RemoteAccessException(RemoteErrorCode.pinHardLocked);
    }
    final until = after.lockedUntil;
    if (until != null && until.isAfter(now)) {
      return RemoteAccessException(
        RemoteErrorCode.pinLocked,
        retryAfter: retryAfter(until, now),
      );
    }
    return RemoteAccessException(
      RemoteErrorCode.pinInvalid,
      attemptsLeft: freeAttempts - after.failures,
    );
  }
}
