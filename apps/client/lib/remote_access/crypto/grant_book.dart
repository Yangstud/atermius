import 'dart:async';

import 'package:flutter/foundation.dart';

import '../contracts.dart';
import 'codec.dart';

/// Target-side grants of one instance, in memory only (design §7.12, I12).
///
/// - 8 h absolute lifetime; idle lifetime 30 min with no open link, 60 s for
///   Web requesters (whose grants are never resumable);
/// - at most 32 grants, evicting the least recently used idle grant first;
/// - each grant is bound to its requester, the `revocation_epoch` and the
///   PIN `generation` it was issued under; resume re-checks both.
final class RemoteGrantBookImpl extends ChangeNotifier
    implements RemoteGrantBook {
  RemoteGrantBookImpl({
    DateTime Function()? clock,
    Uint8List Function(int length)? randomBytes,
    this.absoluteTtl = const Duration(hours: 8),
    this.idleTtl = const Duration(minutes: 30),
    this.webIdleTtl = const Duration(seconds: 60),
    this.maxGrants = 32,
  }) : _clock = clock ?? DateTime.now,
       _random = randomBytes;

  final DateTime Function() _clock;
  final Uint8List Function(int length)? _random;
  final Duration absoluteTtl;
  final Duration idleTtl;
  final Duration webIdleTtl;
  final int maxGrants;

  final Map<String, _Grant> _grants = {};
  final StreamController<String> _revoked = StreamController.broadcast();
  Timer? _timer;
  bool _disposed = false;

  // Getters never mutate or notify (they may run during a build); expired
  // grants are hidden here and removed by the expiry timer.
  bool _live(_Grant grant) => _deadline(grant).isAfter(_clock());

  @override
  List<RemoteGrantView> get active => [
    for (final grant in _grants.values)
      if (_live(grant)) grant.view,
  ];

  @override
  bool isValid(String grantId, String requesterDeviceId) {
    final grant = _grants[grantId];
    return grant != null &&
        _live(grant) &&
        grant.requesterDeviceId == requesterDeviceId;
  }

  @override
  RemoteGrantView? grant(String grantId) {
    final grant = _grants[grantId];
    return grant != null && _live(grant) ? grant.view : null;
  }

  @override
  void touch(String grantId) {
    final grant = _grants[grantId];
    // An expired grant the timer has not removed yet stays expired.
    if (grant == null || !_live(grant)) return;
    grant.lastUsedAt = _clock();
    _schedule();
  }

  @override
  void linkOpened(String grantId) {
    final grant = _grants[grantId];
    if (grant == null || !_live(grant)) return;
    grant.openLinks++;
    grant.lastUsedAt = _clock();
    _schedule();
  }

  @override
  void linkClosed(String grantId) {
    final grant = _grants[grantId];
    if (grant == null) return;
    if (grant.openLinks > 0) grant.openLinks--;
    grant.lastUsedAt = _clock();
    _schedule();
  }

  @override
  void revoke(String grantId) {
    if (_remove(grantId)) notifyListeners();
  }

  @override
  void revokeDevice(String requesterDeviceId) {
    final ids = [
      for (final grant in _grants.values)
        if (grant.requesterDeviceId == requesterDeviceId) grant.id,
    ];
    var changed = false;
    for (final id in ids) {
      changed = _remove(id) || changed;
    }
    if (changed) notifyListeners();
  }

  @override
  void revokeAll() {
    final ids = _grants.keys.toList();
    for (final id in ids) {
      _remove(id);
    }
    if (ids.isNotEmpty) notifyListeners();
  }

  @override
  Stream<String> get revoked => _revoked.stream;

  /// Issues a grant after a full handshake. Its secret is derived by the
  /// handshake; Web grants are not [resumable].
  RemoteGrantView issue({
    required String requesterDeviceId,
    required RemoteRequesterTier tier,
    required bool pinVerified,
    required bool resumable,
    required int revocationEpoch,
    required int pinGeneration,
    required Uint8List grantSecret,
    @visibleForTesting String? grantId,
  }) {
    _expire();
    final now = _clock();
    while (_grants.length >= maxGrants) {
      _evictOne();
    }
    final id = grantId ?? _newId();
    final grant = _Grant(
      id: id,
      requesterDeviceId: requesterDeviceId,
      tier: tier,
      pinVerified: pinVerified,
      resumable: resumable,
      revocationEpoch: revocationEpoch,
      pinGeneration: pinGeneration,
      secret: Uint8List.fromList(grantSecret),
      issuedAt: now,
      expiresAt: now.add(absoluteTtl),
      idleTtl: resumable ? idleTtl : webIdleTtl,
    );
    _grants[id] = grant;
    _schedule();
    notifyListeners();
    return grant.view;
  }

  /// The secret and view of a resumable grant that is still valid for
  /// [requesterDeviceId] under the current epoch and PIN generation, or
  /// null (`GRANT_UNKNOWN`).
  ({Uint8List secret, RemoteGrantView view})? resume({
    required String grantId,
    required String requesterDeviceId,
    required int revocationEpoch,
    required int pinGeneration,
  }) {
    _expire();
    final grant = _grants[grantId];
    if (grant == null ||
        !grant.resumable ||
        grant.requesterDeviceId != requesterDeviceId) {
      return null;
    }
    if (grant.revocationEpoch != revocationEpoch ||
        grant.pinGeneration != pinGeneration) {
      revoke(grantId);
      return null;
    }
    grant.lastUsedAt = _clock();
    return (secret: Uint8List.fromList(grant.secret), view: grant.view);
  }

  /// Revokes every grant issued under another epoch or generation.
  void enforceBinding({int? revocationEpoch, int? pinGeneration}) {
    final stale = [
      for (final grant in _grants.values)
        if ((revocationEpoch != null &&
                grant.revocationEpoch != revocationEpoch) ||
            (pinGeneration != null && grant.pinGeneration != pinGeneration))
          grant.id,
    ];
    for (final id in stale) {
      _remove(id);
    }
    if (stale.isNotEmpty) notifyListeners();
  }

  String _newId() {
    final random = _random;
    if (random == null) {
      throw StateError('RemoteGrantBookImpl needs randomBytes to issue ids');
    }
    while (true) {
      final id = RemoteCodec.b64u(random(16));
      if (!_grants.containsKey(id)) return id;
    }
  }

  void _evictOne() {
    final grants = _grants.values.toList();
    final idle = grants.where((g) => g.openLinks == 0).toList();
    final pool = idle.isNotEmpty ? idle : grants;
    pool.sort((a, b) => a.lastUsedAt.compareTo(b.lastUsedAt));
    _remove(pool.first.id);
  }

  bool _remove(String grantId) {
    final grant = _grants.remove(grantId);
    if (grant == null) return false;
    remoteWipe(grant.secret);
    if (!_revoked.isClosed) _revoked.add(grantId);
    _schedule();
    return true;
  }

  DateTime _deadline(_Grant grant) {
    final idle = grant.openLinks == 0
        ? grant.lastUsedAt.add(grant.idleTtl)
        : null;
    if (idle != null && idle.isBefore(grant.expiresAt)) return idle;
    return grant.expiresAt;
  }

  void _expire() {
    if (_disposed) return;
    final now = _clock();
    final expired = [
      for (final grant in _grants.values)
        if (!_deadline(grant).isAfter(now)) grant.id,
    ];
    for (final id in expired) {
      _remove(id);
    }
    if (expired.isNotEmpty) notifyListeners();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (_disposed || _grants.isEmpty) return;
    final now = _clock();
    DateTime? next;
    for (final grant in _grants.values) {
      final deadline = _deadline(grant);
      if (next == null || deadline.isBefore(next)) next = deadline;
    }
    var delay = next!.difference(now);
    if (delay.isNegative) delay = Duration.zero;
    _timer = Timer(delay + const Duration(milliseconds: 10), () {
      _timer = null;
      _expire();
      _schedule();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    for (final grant in _grants.values) {
      remoteWipe(grant.secret);
    }
    _grants.clear();
    unawaited(_revoked.close());
    super.dispose();
  }
}

class _Grant {
  _Grant({
    required this.id,
    required this.requesterDeviceId,
    required this.tier,
    required this.pinVerified,
    required this.resumable,
    required this.revocationEpoch,
    required this.pinGeneration,
    required this.secret,
    required this.issuedAt,
    required this.expiresAt,
    required this.idleTtl,
  }) : lastUsedAt = issuedAt;

  final String id;
  final String requesterDeviceId;
  final RemoteRequesterTier tier;
  final bool pinVerified;
  final bool resumable;
  final int revocationEpoch;
  final int pinGeneration;
  final Uint8List secret;
  final DateTime issuedAt;
  final DateTime expiresAt;
  final Duration idleTtl;
  DateTime lastUsedAt;
  int openLinks = 0;

  RemoteGrantView get view => RemoteGrantView(
    grantId: id,
    requesterDeviceId: requesterDeviceId,
    issuedAt: issuedAt,
    expiresAt: expiresAt,
    lastUsedAt: lastUsedAt,
    pinVerified: pinVerified,
    tier: tier,
    resumable: resumable,
  );
}
