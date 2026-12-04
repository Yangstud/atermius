// The remote controller lease of one session (design I16, §8.4; protocol
// §14.2 CTRL `control`): A's local keyboard is always live; at most one
// remote viewer holds the lease; taking it from another viewer needs an
// explicit takeover, and the previous holder is told.

/// What a lease request did.
enum RemoteLeaseOutcome {
  /// The requester holds the lease now (it was free, or it held it).
  granted,

  /// Another viewer holds it and no takeover was asked.
  busy,

  /// The requester took it over from [RemoteLeaseResult.previous].
  takenOver,
}

class RemoteLeaseResult {
  const RemoteLeaseResult(this.outcome, {this.previous});
  final RemoteLeaseOutcome outcome;
  final Object? previous;
  bool get granted => outcome != RemoteLeaseOutcome.busy;
}

/// Lease of one session. Holders are opaque viewer keys.
class RemoteControlLease {
  Object? _holder;

  Object? get holder => _holder;
  bool get held => _holder != null;
  bool isHeldBy(Object viewer) => identical(_holder, viewer);

  RemoteLeaseResult request(Object viewer, {required bool takeover}) {
    final current = _holder;
    if (current == null || identical(current, viewer)) {
      _holder = viewer;
      return const RemoteLeaseResult(RemoteLeaseOutcome.granted);
    }
    if (!takeover) return const RemoteLeaseResult(RemoteLeaseOutcome.busy);
    _holder = viewer;
    return RemoteLeaseResult(RemoteLeaseOutcome.takenOver, previous: current);
  }

  /// Releases the lease if [viewer] holds it; true when it did.
  bool release(Object viewer) {
    if (!identical(_holder, viewer)) return false;
    _holder = null;
    return true;
  }

  /// The protocol `holder` / `controller` value for [viewer]: `you`, `other`,
  /// or, without a remote holder, `local` while A's tab is shown and `none`
  /// otherwise.
  String holderFor(Object viewer, {required bool localVisible}) {
    final current = _holder;
    if (current == null) return localVisible ? 'local' : 'none';
    return identical(current, viewer) ? 'you' : 'other';
  }
}
