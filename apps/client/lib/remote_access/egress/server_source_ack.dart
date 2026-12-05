// Server source acknowledgements (design I35). An explicit Server source
// sends credentials to the server (Server Sync, guacd), and the host
// manifest is synced and field-merged, so another device can switch a host
// to Server. This device sends nothing until it acknowledged Server for
// the host: its own editor set it, the user confirmed the one-time dialog,
// or the host was already Server when this version first ran in the scope
// (seeding: once per scope, from the Vault loaded then; Vaults loaded
// later are never seeded). Device-local; never synced.
//
// Native: `<app support>/connection-source-ack-v1.json`, 0600, written
// atomically under a process lock. Web: browser storage. Format:
// {"v": 1, "scopes": {<scope>: {"hosts": {<host id>: "server"},
//  "first_run": {"vault": <vault id>, "at": <ISO time>}}}}
// An older "seeded": [<vault id>, ...] list also marks the first run done.
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'server_source_ack_web.dart'
    if (dart.library.io) 'server_source_ack_native.dart'
    as platform;

const serverSourceAckFileName = 'connection-source-ack-v1.json';

/// At most this many hosts per scope are kept (oldest dropped first).
const serverSourceAckMaxHosts = 4096;

/// Scope of an acknowledgement: server space, account and device.
String serverSourceAckScope({
  required String serverSpaceId,
  required String accountId,
  required String deviceId,
}) => sha256
    .convert(
      utf8.encode('atermius-source-ack-v1|$serverSpaceId|$accountId|$deviceId'),
    )
    .toString()
    .substring(0, 32);

/// Where the JSON document lives.
abstract interface class ServerSourceAckBackend {
  /// The stored document, or null when absent or unreadable.
  Future<Map<String, Object?>?> read();

  /// Runs [update] on the current document under a cross-process lock and
  /// stores what it returns (null: leave unchanged).
  Future<void> update(
    Map<String, Object?>? Function(Map<String, Object?> current) update,
  );
}

class ServerSourceAckStore {
  ServerSourceAckStore(this._backend);

  /// The platform store; [appSupportPath] resolves lazily (null: memory).
  factory ServerSourceAckStore.platform(
    Future<String?> Function() appSupportPath,
  ) => ServerSourceAckStore(platform.serverSourceAckBackend(appSupportPath));

  /// In-memory store (tests, platforms without storage).
  factory ServerSourceAckStore.memory() =>
      ServerSourceAckStore(MemoryServerSourceAckBackend());

  final ServerSourceAckBackend _backend;
  final Map<String, Set<String>> _cache = {};

  /// Scopes whose first run is known to be recorded (no further I/O).
  final Set<String> _firstRunDone = {};

  /// Whether [hostId] is acknowledged in [scope], read from storage now
  /// (another window may have written it).
  Future<bool> isAcknowledged(String scope, String hostId) async {
    final document = await _backend.read();
    if (document != null) _remember(document);
    return _cache[scope]?.contains(hostId) ?? false;
  }

  /// The answer of the last read or write, without reading storage.
  bool isAcknowledgedCached(String scope, String hostId) =>
      _cache[scope]?.contains(hostId) ?? false;

  Future<void> acknowledge(String scope, String hostId) async {
    (_cache[scope] ??= {}).add(hostId);
    await _backend.update((document) {
      final hosts = _hosts(document, scope);
      if (hosts[hostId] == 'server') return null;
      hosts.remove(hostId);
      hosts[hostId] = 'server';
      while (hosts.length > serverSourceAckMaxHosts) {
        hosts.remove(hosts.keys.first);
      }
      return document;
    });
  }

  /// Seeds the first run of this version in [scope] (design I35): the
  /// first call ever made for the scope records the first-run marker and
  /// acknowledges [hostIds], the Server hosts of [vaultId] as loaded now
  /// (none is fine: the scope is marked all the same). Every later call is
  /// a no-op, for any Vault, so a host that turned Server after the first
  /// run (synced from another device or Vault member, or in a Vault this
  /// device loads for the first time later) always asks once. Returns
  /// whether this call seeded.
  Future<bool> seed(
    String scope,
    String vaultId,
    Iterable<String> hostIds,
  ) async {
    if (_firstRunDone.contains(scope)) return false;
    final ids = hostIds.toList(growable: false);
    var seeded = false;
    await _backend.update((document) {
      final entry = _scope(document, scope);
      if (_firstRunRecorded(entry)) {
        _remember(document);
        return null;
      }
      final hosts = _hostsOf(entry);
      for (final id in ids) {
        hosts[id] = 'server';
      }
      while (hosts.length > serverSourceAckMaxHosts) {
        hosts.remove(hosts.keys.first);
      }
      entry['first_run'] = {
        'vault': vaultId,
        'at': DateTime.now().toUtc().toIso8601String(),
      };
      seeded = true;
      _remember(document);
      return document;
    });
    _firstRunDone.add(scope);
    return seeded;
  }

  /// Whether the first run of this version was already recorded in
  /// [entry] (also by the per-Vault list of earlier builds).
  static bool _firstRunRecorded(Map<String, Object?> entry) {
    if (entry['first_run'] is Map) return true;
    final legacy = entry['seeded'];
    return legacy is List && legacy.isNotEmpty;
  }

  void _remember(Map<String, Object?> document) {
    final scopes = document['scopes'];
    if (scopes is! Map) return;
    for (final MapEntry(:key, :value) in scopes.entries) {
      if (key is! String || value is! Map) continue;
      if (_firstRunRecorded(Map<String, Object?>.from(value))) {
        _firstRunDone.add(key);
      }
      final hosts = value['hosts'];
      if (hosts is! Map) continue;
      final known = _cache[key] ??= {};
      for (final MapEntry(key: id, value: source) in hosts.entries) {
        if (id is String && source == 'server') known.add(id);
      }
    }
  }

  static Map<String, Object?> _scope(
    Map<String, Object?> document,
    String scope,
  ) {
    document['v'] = 1;
    final scopes = document['scopes'] is Map
        ? Map<String, Object?>.from(document['scopes'] as Map)
        : <String, Object?>{};
    document['scopes'] = scopes;
    final entry = scopes[scope] is Map
        ? Map<String, Object?>.from(scopes[scope] as Map)
        : <String, Object?>{};
    scopes[scope] = entry;
    return entry;
  }

  static Map<String, Object?> _hosts(
    Map<String, Object?> document,
    String scope,
  ) => _hostsOf(_scope(document, scope));

  static Map<String, Object?> _hostsOf(Map<String, Object?> entry) {
    final hosts = entry['hosts'] is Map
        ? Map<String, Object?>.from(entry['hosts'] as Map)
        : <String, Object?>{};
    entry['hosts'] = hosts;
    return hosts;
  }
}

/// Process-local backend.
class MemoryServerSourceAckBackend implements ServerSourceAckBackend {
  Map<String, Object?>? _document;
  Future<void> _tail = Future.value();

  @override
  Future<Map<String, Object?>?> read() async =>
      _document == null ? null : _copy(_document!);

  @override
  Future<void> update(
    Map<String, Object?>? Function(Map<String, Object?> current) update,
  ) {
    final next = _tail.then((_) {
      final changed = update(_document == null ? {} : _copy(_document!));
      if (changed != null) _document = _copy(changed);
    });
    _tail = next.catchError((Object _) {});
    return next;
  }

  static Map<String, Object?> _copy(Map<String, Object?> value) =>
      jsonDecode(jsonEncode(value)) as Map<String, Object?>;
}

/// Decodes a stored document; null when it is not a version 1 object.
Map<String, Object?>? decodeServerSourceAcks(String? text) {
  if (text == null) return null;
  try {
    final value = jsonDecode(text);
    if (value is! Map || value['v'] != 1) return null;
    return Map<String, Object?>.from(value);
  } on FormatException {
    return null;
  }
}
