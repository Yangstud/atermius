import 'icloud_sync_store_native.dart'
    if (dart.library.js_interop) 'icloud_sync_store_web.dart'
    as platform;

/// Persisted checkpoint metadata for incremental CloudKit zone sync.
///
/// Stores only non-secret cursor tokens, last-synced timestamps, and pushed
/// revision digests; encryption keys and record payloads never touch this file.
class ICloudSyncCheckpoint {
  const ICloudSyncCheckpoint({
    this.keyId,
    this.serverChangeTokenBase64,
    this.lastSyncedAtMs,
    this.pushedFingerprints = const {},
  });

  final String? keyId;
  final String? serverChangeTokenBase64;
  final int? lastSyncedAtMs;

  /// Maps `recordName` (`rec_<id>` or `kh_<id>`) -> pushed state digest.
  final Map<String, String> pushedFingerprints;

  ICloudSyncCheckpoint copyWith({
    String? keyId,
    bool clearServerChangeToken = false,
    String? serverChangeTokenBase64,
    int? lastSyncedAtMs,
    Map<String, String>? pushedFingerprints,
  }) => ICloudSyncCheckpoint(
    keyId: keyId ?? this.keyId,
    serverChangeTokenBase64: clearServerChangeToken
        ? null
        : (serverChangeTokenBase64 ?? this.serverChangeTokenBase64),
    lastSyncedAtMs: lastSyncedAtMs ?? this.lastSyncedAtMs,
    pushedFingerprints: pushedFingerprints ?? this.pushedFingerprints,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    if (keyId != null) 'key_id': keyId,
    if (serverChangeTokenBase64 != null)
      'server_change_token': serverChangeTokenBase64,
    if (lastSyncedAtMs != null) 'last_synced_at_ms': lastSyncedAtMs,
    'pushed': pushedFingerprints,
  };

  static ICloudSyncCheckpoint fromJson(Map<String, dynamic> json) {
    if (json['version'] != 1) return const ICloudSyncCheckpoint();
    final rawPushed = json['pushed'];
    final pushed = <String, String>{};
    if (rawPushed is Map) {
      for (final entry in rawPushed.entries) {
        if (entry.key is String && entry.value is String) {
          pushed[entry.key as String] = entry.value as String;
        }
      }
    }
    return ICloudSyncCheckpoint(
      keyId: json['key_id'] as String?,
      serverChangeTokenBase64: json['server_change_token'] as String?,
      lastSyncedAtMs: (json['last_synced_at_ms'] as num?)?.toInt(),
      pushedFingerprints: Map.unmodifiable(pushed),
    );
  }
}

abstract interface class ICloudSyncCheckpointStore {
  Future<ICloudSyncCheckpoint> read();
  Future<void> write(ICloudSyncCheckpoint checkpoint);
  Future<void> clear();
}

class InMemoryICloudSyncCheckpointStore implements ICloudSyncCheckpointStore {
  ICloudSyncCheckpoint _value = const ICloudSyncCheckpoint();

  @override
  Future<ICloudSyncCheckpoint> read() async => _value;

  @override
  Future<void> write(ICloudSyncCheckpoint checkpoint) async {
    _value = checkpoint;
  }

  @override
  Future<void> clear() async {
    _value = const ICloudSyncCheckpoint();
  }
}

ICloudSyncCheckpointStore createICloudSyncCheckpointStore() =>
    platform.createCheckpointStore();
