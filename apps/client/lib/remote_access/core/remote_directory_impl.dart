// Requester-side directory (design §4.3, protocol §4.1, §6.4, §7, §10.9):
// `GET /api/v1/remote/devices`, keys pinned on first use from the account
// device list, advert signatures verified against the pinned key with the
// highest seq kept, `device.changed` / `device.removed` applied, session
// labels opened locally, and a ref-counted `devices` subscription.
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../contracts.dart';
import 'remote_security_suite.dart';

class _Subscription implements RemoteDirectorySubscription {
  _Subscription(this._directory);

  final RemoteDirectoryImpl _directory;
  bool _cancelled = false;

  @override
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _directory._unsubscribe();
  }
}

class RemoteDirectoryImpl extends ChangeNotifier implements RemoteDirectory {
  RemoteDirectoryImpl({
    required this.fetchDevices,
    required this.accountDevices,
    required this.selfDeviceId,
    required this.security,
    required this.labelKey,
    this.onSubscribersChanged,
  });

  /// `GET /api/v1/remote/devices` items.
  final Future<List<Map<String, dynamic>>> Function() fetchDevices;

  /// `GET /api/v1/devices` (signing keys for first-use pinning).
  final Future<List<Map<String, dynamic>>> Function() accountDevices;
  final String? Function() selfDeviceId;

  /// The C1 suite of the current scope; null before it is ready (adverts
  /// stay unverified then).
  final RemoteSecuritySuite? Function() security;
  final Future<Uint8List?> Function() labelKey;
  final void Function(int subscribers)? onSubscribersChanged;

  bool _serverSupported = false;
  List<RemoteDeviceView> _devices = const [];
  DateTime? _fetchedAt;
  int _subscribers = 0;
  Future<void>? _refreshing;
  int _generation = 0;
  bool _disposed = false;

  /// The verified advert used for the last view of each device.
  final Map<String, Map<String, Object?>> _verifiedAdverts = {};
  Map<String, Map<String, dynamic>> _accountKeys = const {};
  DateTime? _accountKeysAt;

  @override
  bool get serverSupported => _serverSupported;

  set serverSupported(bool value) {
    if (_serverSupported == value) return;
    _serverSupported = value;
    if (!value) {
      _devices = const [];
      _fetchedAt = null;
    }
    _notify();
  }

  @override
  List<RemoteDeviceView> get devices => _devices;

  @override
  RemoteDeviceView? device(String deviceId) {
    for (final view in _devices) {
      if (view.deviceId == deviceId) return view;
    }
    return null;
  }

  @override
  DateTime? get fetchedAt => _fetchedAt;

  int get subscribers => _subscribers;

  /// The pin-required flag of the highest verified advert (protocol §10.9).
  RemotePeerExpectation expectation(String deviceId) {
    final view = device(deviceId);
    final advert = _verifiedAdverts[deviceId];
    return RemotePeerExpectation(
      peerName: view?.name ?? deviceId,
      advertPinRequired: advert?['pin_required'] == true,
    );
  }

  @override
  Future<void> refresh() {
    if (!_serverSupported) return Future.value();
    return _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  }

  Future<void> _refresh() async {
    final generation = _generation;
    final items = await fetchDevices();
    await _loadAccountKeys(force: true);
    final views = <RemoteDeviceView>[];
    for (final item in items.take(256)) {
      final view = await _view(item);
      if (view != null) views.add(view);
    }
    if (generation != _generation || _disposed) return;
    _devices = List.unmodifiable(views);
    _fetchedAt = clock.now();
    _notify();
  }

  Future<void> _loadAccountKeys({bool force = false}) async {
    final at = _accountKeysAt;
    if (!force &&
        at != null &&
        clock.now().difference(at) < const Duration(minutes: 1)) {
      return;
    }
    try {
      final rows = await accountDevices();
      _accountKeys = {
        for (final row in rows)
          if (row['device_id'] is String) row['device_id'] as String: row,
      };
      _accountKeysAt = clock.now();
    } on Object {
      // Keep the previous keys; pins already stored still verify.
    }
  }

  /// Applies a `device.changed` frame.
  Future<void> applyChanged(Map<String, Object?> item) async {
    final generation = _generation;
    final id = item['device_id'];
    if (id is! String) return;
    if (!_accountKeys.containsKey(id)) await _loadAccountKeys();
    final view = await _view(item);
    if (view == null || generation != _generation || _disposed) return;
    final next = [
      for (final existing in _devices)
        if (existing.deviceId != view.deviceId) existing,
      view,
    ];
    _devices = List.unmodifiable(next);
    _notify();
  }

  /// Applies a `device.removed` frame.
  void applyRemoved(String deviceId) {
    final before = _devices.length;
    _devices = List.unmodifiable(
      _devices.where((view) => view.deviceId != deviceId),
    );
    _verifiedAdverts.remove(deviceId);
    if (_devices.length != before) _notify();
  }

  /// Forgets everything (sign-out, scope change).
  void reset() {
    _generation++;
    _devices = const [];
    _fetchedAt = null;
    _verifiedAdverts.clear();
    _accountKeys = const {};
    _accountKeysAt = null;
    _notify();
  }

  Future<RemoteDeviceView?> _view(Map<String, Object?> item) async {
    final deviceId = item['device_id'];
    if (deviceId is! String || deviceId.isEmpty || deviceId.length > 64) {
      return null;
    }
    final served = item['advert'];
    final signature = item['advert_signature'];
    final suite = security();
    final isSelf = item['self'] == true || deviceId == selfDeviceId();
    var keyFingerprint = '';
    var keyConfirmed = false;
    var platform = item['platform'] is String
        ? item['platform'] as String
        : 'unknown';
    Map<String, Object?>? advert;
    var verified = false;
    if (suite != null && !isSelf) {
      try {
        final account = _accountKeys[deviceId];
        final key = account?['signing_public_key'];
        RemotePeerPinView? pin;
        if (key is String) {
          pin = await suite.peerPins.observeDirectoryKey(
            deviceId,
            key,
            platform,
          );
        } else {
          pin = await suite.peerPins.lookup(deviceId);
        }
        if (pin != null) {
          keyFingerprint = pin.keyFingerprint;
          keyConfirmed = pin.confirmed && !pin.keyChanged;
          if (pin.platform == 'web') platform = 'web';
        }
        if (pin != null &&
            !pin.keyChanged &&
            served is Map<String, Object?> &&
            signature is String) {
          final accepted = await suite.peerPins.acceptAdvert(
            deviceId,
            served,
            signature,
          );
          if (accepted != null) {
            advert = accepted.advert;
            verified = true;
          }
        }
      } on Object {
        verified = false;
      }
    }
    if (verified && advert != null) {
      _verifiedAdverts[deviceId] = advert;
    } else {
      _verifiedAdverts.remove(deviceId);
    }
    // Unverified adverts still drive availability display, never the
    // handshake expectations (those read [_verifiedAdverts] only).
    final effective =
        advert ?? (served is Map<String, Object?> ? served : const {});
    final online = item['online'] == true;
    final features = <String>{
      for (final value
          in (effective['features'] is List
              ? effective['features'] as List
              : const []))
        if (value is String) value,
    };
    final name = item['name'];
    String? primary;
    final instances = item['instances'];
    if (instances is List) {
      for (final instance in instances) {
        if (instance is Map && instance['primary'] == true) {
          final id = instance['instance_id'];
          if (id is String) primary = id;
        }
      }
    }
    final sessions = <RemoteSessionInfo>[];
    final rawSessions = item['sessions'];
    if (rawSessions is List) {
      Uint8List? key;
      var keyLoaded = false;
      for (final raw in rawSessions.take(128)) {
        if (raw is! Map<String, Object?>) continue;
        RemoteSessionInfo info;
        try {
          info = RemoteSessionInfo.fromJson(raw);
        } on Object {
          continue;
        }
        final labelCt = info.labelCt;
        if (labelCt != null && suite != null) {
          if (!keyLoaded) {
            keyLoaded = true;
            try {
              key = await labelKey();
            } on Object {
              key = null;
            }
          }
          if (key != null) {
            String? label;
            try {
              label = suite.openSessionLabel(
                labelKey: key,
                deviceId: deviceId,
                sessionId: info.sessionId,
                labelCt: labelCt,
              );
            } on Object {
              label = null;
            }
            info = info.withLabel(label);
          }
        }
        sessions.add(info);
      }
    }
    final lastOnline = item['last_online_at'];
    return RemoteDeviceView(
      deviceId: deviceId,
      name: name is String && name.isNotEmpty ? name : deviceId,
      platform: effective['platform'] is String && !(platform == 'web')
          ? effective['platform'] as String
          : platform,
      online: online,
      remoteAccessEnabled: effective['remote_access'] == true,
      locked: effective['locked'] == true,
      sessionSync: effective['session_sync'] == true,
      pinRequired: effective['pin_required'] == true,
      pinLocked: effective['pin_locked'] == true,
      features: Set.unmodifiable(features),
      sessions: List.unmodifiable(sessions),
      isSelf: isSelf,
      keyFingerprint: keyFingerprint,
      lastOnlineAt: lastOnline is String ? DateTime.tryParse(lastOnline) : null,
      primaryInstanceId: primary,
      advertVerified: verified,
      keyConfirmed: keyConfirmed,
    );
  }

  @override
  RemoteDirectorySubscription subscribe() {
    _subscribers++;
    if (_subscribers == 1) onSubscribersChanged?.call(_subscribers);
    return _Subscription(this);
  }

  void _unsubscribe() {
    if (_subscribers == 0) return;
    _subscribers--;
    if (_subscribers == 0) onSubscribersChanged?.call(0);
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
