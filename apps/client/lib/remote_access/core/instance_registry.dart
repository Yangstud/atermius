// instances/<instance_id>.json (design §16, I15): each instance of the
// device publishes its inbound links, touched every 2 s while it has links,
// stale after 6 s, deleted on exit. Settings aggregates every instance.
import 'dart:async';

import 'package:clock/clock.dart';

import '../contracts.dart';
import 'settings_store.dart';

class RemoteInstanceRegistry {
  RemoteInstanceRegistry({
    required this.store,
    required this.instanceId,
    required this.links,
    this.touchInterval = const Duration(seconds: 2),
    this.staleAfter = const Duration(seconds: 6),
  });

  final RemoteScopeStore store;
  final String instanceId;
  final List<RemoteInboundLinkView> Function() links;
  final Duration touchInterval;
  final Duration staleAfter;

  Timer? _touch;
  bool _published = false;
  bool _closed = false;
  Future<void> _chain = Future.value();

  /// Rewrites this instance's record (or deletes it when there are no
  /// links). Writes are serialized.
  void changed() {
    if (_closed) return;
    final views = links();
    _chain = _chain.then((_) => _write(views)).catchError((Object _) {});
  }

  Future<void> _write(List<RemoteInboundLinkView> views) async {
    if (_closed) return;
    if (views.isEmpty) {
      _touch?.cancel();
      _touch = null;
      if (_published) {
        _published = false;
        await store.deleteInstance(instanceId);
      }
      return;
    }
    await store.writeInstance(instanceId, {
      'v': 1,
      'device_id': store.deviceId,
      'instance_id': instanceId,
      'updated_at': clock.now().toUtc().toIso8601String(),
      'links': [for (final view in views) linkViewToJson(view)],
    });
    _published = true;
    _touch ??= Timer.periodic(touchInterval, (_) {
      if (_closed || !_published) return;
      _chain = _chain
          .then((_) => store.touchInstance(instanceId))
          .catchError((Object _) {});
    });
  }

  /// This instance's links plus every live record of other instances.
  Future<List<RemoteInboundLinkView>> aggregate() async {
    final own = links();
    final others = await store.readInstances(
      staleAfter: staleAfter,
      excludeInstanceId: instanceId,
    );
    final result = [...own];
    for (final record in others) {
      final raw = record['links'];
      if (raw is! List) continue;
      for (final item in raw.take(64)) {
        final view = linkViewFromJson(item);
        if (view != null) result.add(view);
      }
    }
    return result;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _touch?.cancel();
    _touch = null;
    await _chain;
    try {
      await store.deleteInstance(instanceId);
    } on Object {
      // Stale records expire after 6 s anyway.
    }
  }
}

Map<String, Object?> linkViewToJson(RemoteInboundLinkView view) => {
  'link_id': view.linkId,
  'instance_id': view.instanceId,
  'requester_device_id': view.requesterDeviceId,
  'requester_name': view.requesterName,
  'requester_platform': view.requesterPlatform,
  'key_fingerprint': view.keyFingerprint,
  'authenticated_at': view.authenticatedAt.toUtc().toIso8601String(),
  'pin_verified': view.pinVerified,
  'tier': view.tier.name,
  'server_terminated': view.serverTerminated,
  'channels': [for (final channel in view.channels) channel.toJson()],
  'grant_id': view.grantId,
};

RemoteInboundLinkView? linkViewFromJson(Object? json) {
  if (json is! Map) return null;
  String? text(String key) {
    final value = json[key];
    return value is String && value.length <= 256 ? value : null;
  }

  final linkId = text('link_id');
  final instanceId = text('instance_id');
  final requester = text('requester_device_id');
  final authenticated = DateTime.tryParse(text('authenticated_at') ?? '');
  final tier = RemoteRequesterTier.values
      .where((value) => value.name == json['tier'])
      .firstOrNull;
  if (linkId == null ||
      instanceId == null ||
      requester == null ||
      authenticated == null ||
      tier == null) {
    return null;
  }
  final channels = <RemoteInboundChannelView>[];
  final rawChannels = json['channels'];
  if (rawChannels is List) {
    for (final item in rawChannels.take(16)) {
      if (item is! Map) continue;
      final id = item['channel_id'];
      final kind = item['kind'];
      final opened = item['opened_at'];
      final openedAt = opened is String ? DateTime.tryParse(opened) : null;
      if (id is! int || kind is! String || openedAt == null) continue;
      String? optional(String key) {
        final value = item[key];
        return value is String && value.length <= 256 ? value : null;
      }

      channels.add(
        RemoteInboundChannelView(
          channelId: id,
          kind: kind,
          openedAt: openedAt,
          protocol: optional('protocol'),
          sessionId: optional('session_id'),
          hostLabel: optional('host_label'),
          controlling: item['controlling'] == true,
        ),
      );
    }
  }
  return RemoteInboundLinkView(
    linkId: linkId,
    instanceId: instanceId,
    requesterDeviceId: requester,
    requesterName: text('requester_name') ?? '',
    requesterPlatform: text('requester_platform') ?? 'unknown',
    keyFingerprint: text('key_fingerprint') ?? '',
    authenticatedAt: authenticated,
    pinVerified: json['pin_verified'] == true,
    tier: tier,
    serverTerminated: json['server_terminated'] == true,
    channels: channels,
    grantId: text('grant_id') ?? '',
  );
}
