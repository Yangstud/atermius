import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sodium/sodium.dart';

import '../contracts.dart';
import '../storage/file_lock_names.dart';
import '../storage/scope.dart';
import '../storage/scope_files.dart';
import 'advert_signer.dart';
import 'codec.dart';
import 'fingerprint.dart';
import 'peer_key_pins_web.dart'
    if (dart.library.io) 'peer_key_pins_native.dart'
    as platform;

/// One peer's pinned signing key (protocol §10.9).
@immutable
class RemotePeerPin {
  const RemotePeerPin({
    required this.deviceId,
    required this.key,
    required this.platform,
    required this.source,
    required this.confirmed,
    required this.pinSeen,
    required this.firstSeen,
    this.advert,
    this.advertSignature,
    this.advertSeq = 0,
  });

  static const sourceEnrollment = 'enrollment';
  static const sourceDirectory = 'directory';

  final String deviceId;

  /// 32-byte Ed25519 public key.
  final Uint8List key;
  final String platform;
  final String source;

  /// Enrollment seeding, a PIN handshake or a user confirmation.
  final bool confirmed;

  /// Requester side: a PIN handshake with this target succeeded.
  final bool pinSeen;
  final DateTime firstSeen;

  /// Highest verified advert (§7), as signed.
  final Map<String, Object?>? advert;
  final String? advertSignature;
  final int advertSeq;

  String get fingerprint => remoteKeyFingerprint(key);

  RemoteAdvert? get parsedAdvert => RemoteAdvert.tryParse(advert);

  RemotePeerPin copyWith({
    String? source,
    bool? confirmed,
    bool? pinSeen,
    Map<String, Object?>? advert,
    String? advertSignature,
    int? advertSeq,
  }) => RemotePeerPin(
    deviceId: deviceId,
    key: key,
    platform: platform,
    source: source ?? this.source,
    confirmed: confirmed ?? this.confirmed,
    pinSeen: pinSeen ?? this.pinSeen,
    firstSeen: firstSeen,
    advert: advert ?? this.advert,
    advertSignature: advertSignature ?? this.advertSignature,
    advertSeq: advertSeq ?? this.advertSeq,
  );

  Map<String, Object?> toJson() => {
    'key': RemoteCodec.b64u(key),
    'platform': platform,
    'source': source,
    'confirmed': confirmed,
    'pin_seen': pinSeen,
    'advert': advert,
    'advert_signature': advertSignature,
    'advert_seq': advertSeq,
    'first_seen': RemoteCodec.timestamp(firstSeen),
  };

  static RemotePeerPin? fromJson(String deviceId, Object? json) {
    if (json is! Map) return null;
    final map = Map<String, Object?>.from(json);
    final key = RemoteCodec.tryB64u(map['key'], length: 32);
    final firstSeen = RemoteCodec.tryTimestamp(map['first_seen']);
    final platform = map['platform'];
    final source = map['source'];
    final advert = map['advert'];
    final seq = map['advert_seq'];
    if (key == null ||
        firstSeen == null ||
        platform is! String ||
        (source != sourceEnrollment && source != sourceDirectory) ||
        map['confirmed'] is! bool ||
        map['pin_seen'] is! bool ||
        (advert != null && advert is! Map) ||
        (map['advert_signature'] != null &&
            map['advert_signature'] is! String) ||
        seq is! int) {
      return null;
    }
    return RemotePeerPin(
      deviceId: deviceId,
      key: key,
      platform: platform,
      source: source! as String,
      confirmed: map['confirmed']! as bool,
      pinSeen: map['pin_seen']! as bool,
      firstSeen: firstSeen,
      advert: advert == null ? null : Map<String, Object?>.from(advert as Map),
      advertSignature: map['advert_signature'] as String?,
      advertSeq: seq,
    );
  }

  @override
  String toString() => 'RemotePeerPin($deviceId, $fingerprint)';
}

/// An entry of `GET /api/v1/devices` as the security core reads it.
@immutable
class RemoteAccountDevice {
  const RemoteAccountDevice({
    required this.deviceId,
    required this.signingPublicKey,
    required this.platform,
    required this.name,
    required this.active,
  });

  final String deviceId;
  final String signingPublicKey;
  final String platform;
  final String name;
  final bool active;

  static RemoteAccountDevice? parse(Map<String, dynamic> json) {
    final id = json['device_id'];
    final key = json['signing_public_key'];
    if (!RemoteCodec.isUuid(id) || key is! String) return null;
    final activity = json['activity'];
    var platform = 'unknown';
    String? activityName;
    if (activity is Map) {
      final value = activity['platform'];
      if (value is String && RemoteAdvert.platforms.contains(value)) {
        platform = value;
      }
      final name = activity['device_name'];
      if (name is String && name.isNotEmpty) activityName = name;
    }
    final name = json['name'];
    return RemoteAccountDevice(
      deviceId: id! as String,
      signingPublicKey: key,
      platform: platform,
      name:
          activityName ??
          (name is String && name.isNotEmpty ? name : id as String),
      active: json['status'] == 'active',
    );
  }

  /// Finds [deviceId] in a devices list.
  static RemoteAccountDevice? find(
    List<Map<String, dynamic>> devices,
    String deviceId,
  ) {
    for (final entry in devices) {
      if (entry['device_id'] != deviceId) continue;
      return parse(entry);
    }
    return null;
  }
}

/// peers.json (design §16, protocol §10.9): one key pin per peer device,
/// used by requesters for targets and by targets for requesters. Keys are
/// never unpinned; a different key for a pinned device id is
/// `PEER_KEY_CHANGED` for ever.
final class RemotePeerKeyPins {
  RemotePeerKeyPins({
    required this.files,
    required this.selfDeviceId,
    required this._sodium,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Files under the scope directory on native platforms, browser storage
  /// on the Web, memory without an app-support path.
  factory RemotePeerKeyPins.open({
    required RemoteAccessScope scope,
    required String? appSupportPath,
    required Sodium sodium,
    DateTime Function()? clock,
  }) => RemotePeerKeyPins(
    files: platform.openPeerScopeFiles(scope, appSupportPath),
    selfDeviceId: scope.deviceId,
    sodium: sodium,
    clock: clock,
  );

  static const maxPeers = 1024;

  final RemoteScopeFiles files;
  final String selfDeviceId;
  final Sodium _sodium;
  final DateTime Function() _clock;

  /// Fires when peers.json changes, whoever wrote it.
  Stream<void> get changes => files.watch(RemoteScopeFile.peers);

  Future<Map<String, RemotePeerPin>> all() async {
    final json = await files.readJson(RemoteScopeFile.peers);
    return _parse(json);
  }

  Future<RemotePeerPin?> pin(String deviceId) async => (await all())[deviceId];

  Map<String, RemotePeerPin> _parse(Map<String, Object?>? json) {
    if (json == null || json['v'] != 1 || json['device_id'] != selfDeviceId) {
      return {};
    }
    final peers = json['peers'];
    if (peers is! Map) return {};
    final out = <String, RemotePeerPin>{};
    for (final entry in peers.entries) {
      final id = entry.key;
      if (id is! String || !RemoteCodec.isUuid(id)) continue;
      final pin = RemotePeerPin.fromJson(id, entry.value);
      if (pin != null) out[id] = pin;
    }
    return out;
  }

  Future<T> _update<T>(T Function(Map<String, RemotePeerPin> pins) change) =>
      files.locked(RemoteLockName.peers, () async {
        final pins = await all();
        final before = {
          for (final e in pins.entries) e.key: e.value.toJson().toString(),
        };
        final result = change(pins);
        final after = {
          for (final e in pins.entries) e.key: e.value.toJson().toString(),
        };
        if (!mapEquals(before, after)) {
          await files.writeJson(RemoteScopeFile.peers, {
            'v': 1,
            'device_id': selfDeviceId,
            'peers': {for (final e in pins.entries) e.key: e.value.toJson()},
          });
        }
        return result;
      });

  static String _platformValue(String platform) =>
      RemoteAdvert.platforms.contains(platform) ? platform : 'unknown';

  /// Pins [signingPublicKey] (b64u) from verified enrollment material, as
  /// confirmed (protocol §10.9). Returns false when a different key is
  /// already pinned for [deviceId]; that pin is kept.
  Future<bool> seedFromEnrollment(
    String deviceId,
    String signingPublicKey,
    String platform,
  ) async {
    final key = RemoteCodec.tryB64u(signingPublicKey, length: 32);
    if (key == null ||
        !RemoteCodec.isUuid(deviceId) ||
        deviceId == selfDeviceId) {
      return false;
    }
    return _update((pins) {
      final existing = pins[deviceId];
      if (existing != null) {
        if (!remoteConstantTimeEquals(existing.key, key)) return false;
        pins[deviceId] = existing.copyWith(
          source: RemotePeerPin.sourceEnrollment,
          confirmed: true,
        );
        return true;
      }
      if (pins.length >= maxPeers) return false;
      pins[deviceId] = RemotePeerPin(
        deviceId: deviceId,
        key: key,
        platform: _platformValue(platform),
        source: RemotePeerPin.sourceEnrollment,
        confirmed: true,
        pinSeen: false,
        firstSeen: _clock(),
      );
      return true;
    });
  }

  /// The pin for a key read from the account directory: the existing pin
  /// when the key matches, a new unconfirmed pin (trust on first use), or
  /// `PEER_KEY_CHANGED` when it differs. Malformed keys are `PEER_UNKNOWN`.
  Future<RemotePeerPin> pinFromDirectory(RemoteAccountDevice device) async {
    final key = RemoteCodec.tryB64u(device.signingPublicKey, length: 32);
    if (key == null || device.deviceId == selfDeviceId) {
      throw RemoteAccessException(
        RemoteErrorCode.peerUnknown,
        deviceId: device.deviceId,
      );
    }
    return _update((pins) {
      final existing = pins[device.deviceId];
      if (existing != null) {
        if (!remoteConstantTimeEquals(existing.key, key)) {
          throw RemoteAccessException(
            RemoteErrorCode.peerKeyChanged,
            deviceId: device.deviceId,
          );
        }
        return existing;
      }
      if (pins.length >= maxPeers) {
        throw RemoteAccessException(
          RemoteErrorCode.peerUnknown,
          deviceId: device.deviceId,
        );
      }
      final pin = RemotePeerPin(
        deviceId: device.deviceId,
        key: key,
        platform: _platformValue(device.platform),
        source: RemotePeerPin.sourceDirectory,
        confirmed: false,
        pinSeen: false,
        firstSeen: _clock(),
      );
      pins[device.deviceId] = pin;
      return pin;
    });
  }

  Future<void> markConfirmed(String deviceId) => _update((pins) {
    final pin = pins[deviceId];
    if (pin != null) pins[deviceId] = pin.copyWith(confirmed: true);
  });

  /// A PIN handshake succeeded: `pin_seen` and `confirmed`.
  Future<void> markPinSeen(String deviceId) => _update((pins) {
    final pin = pins[deviceId];
    if (pin != null) {
      pins[deviceId] = pin.copyWith(confirmed: true, pinSeen: true);
    }
  });

  /// The user confirmed that the target's PIN was turned off.
  Future<void> clearPinSeen(String deviceId) => _update((pins) {
    final pin = pins[deviceId];
    if (pin != null) pins[deviceId] = pin.copyWith(pinSeen: false);
  });

  /// Verifies an advert of [deviceId] against its pinned key and keeps it
  /// when its `seq` is at least the highest verified so far (protocol §7).
  /// Returns the highest verified advert (the stored one when [json] is
  /// older or invalid), or null when there is none. Never pins a key.
  Future<RemoteAdvert?> recordAdvert(
    String deviceId,
    Map<String, Object?> json,
    String signature,
  ) => files.locked(RemoteLockName.peers, () async {
    final pins = await all();
    final pin = pins[deviceId];
    if (pin == null) return null;
    final advert = RemoteAdvertSigner.verify(
      _sodium,
      json: json,
      signature: signature,
      publicKey: pin.key,
    );
    if (advert == null ||
        advert.deviceId != deviceId ||
        advert.seq < pin.advertSeq) {
      return pin.parsedAdvert;
    }
    if (advert.seq > pin.advertSeq || pin.advert == null) {
      pins[deviceId] = pin.copyWith(
        advert: json,
        advertSignature: signature,
        advertSeq: advert.seq,
      );
      await files.writeJson(RemoteScopeFile.peers, {
        'v': 1,
        'device_id': selfDeviceId,
        'peers': {for (final e in pins.entries) e.key: e.value.toJson()},
      });
    }
    return pins[deviceId]!.parsedAdvert ?? advert;
  });

  /// The highest verified advert of [deviceId].
  Future<RemoteAdvert?> advert(String deviceId) async =>
      (await pin(deviceId))?.parsedAdvert;
}
