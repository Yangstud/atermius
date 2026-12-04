/// `ProcessFileLock(<scope dir>)` namespaces (design §16).
///
/// Lock files live in the scope directory itself, so they are covered by the
/// same backup exclusion and device scoping as the JSON files they protect.
abstract final class RemoteLockName {
  /// settings.json (C2).
  static const settings = 'settings';

  /// pin.json and guard.json together (C1): PIN record, lockout counters,
  /// replay guard, in-flight handshakes and rate counters.
  static const pin = 'pin';

  /// peers.json (C1): peer key pins and the highest verified adverts.
  static const peers = 'peers';
}
