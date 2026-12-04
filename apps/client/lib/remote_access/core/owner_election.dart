// Primary-instance election (design I15, §21.4). Pure Dart.
import 'dart:async';

import 'owner_election_stub.dart'
    if (dart.library.io) 'owner_election_native.dart'
    as platform;

/// One instance per device holds the election and becomes the primary: it
/// advertises, serves egress and spawn requests and keeps the device online.
abstract class RemoteOwnerElection {
  bool get isOwner;

  /// Called whenever [isOwner] changes.
  set onChanged(void Function(bool owner)? callback);

  /// Tries at once and then every retry interval until it holds the lock.
  void start();

  /// Releases the lock. [start] may be called again later.
  Future<void> stop();
}

/// The held `owner.lock` try-lock under [scopeDirectory] on native
/// platforms; an in-process election when [scopeDirectory] is null (tests
/// with the in-memory store); never the owner on Web.
RemoteOwnerElection createOwnerElection({
  required String? scopeDirectory,
  required String scopeKey,
  Duration retry = const Duration(seconds: 15),
}) {
  if (scopeDirectory == null) {
    return MemoryOwnerElection(scopeKey, retry: retry);
  }
  return platform.createPlatformOwnerElection(scopeDirectory, retry: retry);
}

/// In-process election keyed by scope; models several windows of one device
/// in fake-clock tests.
class MemoryOwnerElection implements RemoteOwnerElection {
  MemoryOwnerElection(
    this.scopeKey, {
    this.retry = const Duration(seconds: 15),
  });

  static final Map<String, MemoryOwnerElection> _holders = {};

  final String scopeKey;
  final Duration retry;
  void Function(bool owner)? _onChanged;
  Timer? _timer;
  bool _owner = false;

  @override
  bool get isOwner => _owner;

  @override
  set onChanged(void Function(bool owner)? callback) => _onChanged = callback;

  @override
  void start() {
    if (_owner || _timer != null) return;
    if (_attempt()) return;
    _timer = Timer.periodic(retry, (_) => _attempt());
  }

  bool _attempt() {
    if (_owner) return true;
    final holder = _holders[scopeKey];
    if (holder != null && !identical(holder, this)) return false;
    _holders[scopeKey] = this;
    _owner = true;
    _timer?.cancel();
    _timer = null;
    _onChanged?.call(true);
    return true;
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    if (!_owner) return;
    if (identical(_holders[scopeKey], this)) _holders.remove(scopeKey);
    _owner = false;
    _onChanged?.call(false);
  }
}
