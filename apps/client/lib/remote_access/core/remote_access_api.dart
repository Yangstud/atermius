// HTTP endpoints of protocol §4, behind an interface so tests can use a fake
// server. Every ApiException becomes a RemoteAccessException carrying the
// server's code.
import 'package:flutter/foundation.dart';

import '../../api/api_client.dart';
import '../../api/insecure_server.dart';
import '../contracts.dart';
import 'link_frames.dart';

@immutable
class RemoteControlTicket {
  const RemoteControlTicket(this.ticket);
  final String ticket;

  @override
  String toString() => 'RemoteControlTicket(<redacted>)';
}

@immutable
class RemoteLinkTicket {
  const RemoteLinkTicket({
    required this.linkId,
    required this.ticket,
    required this.terminator,
    required this.targetDeviceId,
    required this.targetInstanceId,
  });

  final String linkId;
  final String ticket;
  final String terminator;
  final String targetDeviceId;
  final String? targetInstanceId;

  @override
  String toString() => 'RemoteLinkTicket($linkId)';
}

@immutable
class RemoteDesktopTicket {
  const RemoteDesktopTicket(this.ticket);
  final String ticket;

  @override
  String toString() => 'RemoteDesktopTicket(<redacted>)';
}

abstract interface class RemoteAccessApi {
  /// The scoped development-only permission of this server, for sockets.
  InsecureServerPermission? get insecure;

  /// `ws(s)://<server>/<path>` with the same rules as the relay URI.
  Uri webSocketUri(String path);

  Future<RemoteControlTicket> createControlTicket(String instanceId);

  Future<RemoteLinkTicket> createLink({
    required String targetDeviceId,
    required String? targetInstanceId,
    required String? requesterInstanceId,
    required String requestId,
  });

  Future<void> deleteLink(String linkId);

  Future<List<Map<String, dynamic>>> listLinks();

  /// `GET /api/v1/remote/devices` → the `devices` list.
  Future<List<Map<String, dynamic>>> devices();

  Future<RemoteDesktopTicket> createDesktopTicket({
    required String targetDeviceId,
    required String? targetInstanceId,
    required String serverGrant,
    required String protocol,
    required String requestId,
  });
}

final _ticketPattern = RegExp(r'^[A-Za-z0-9_-]{43}$');

bool isRemoteTicket(Object? value) =>
    value is String && _ticketPattern.hasMatch(value);

class ApiClientRemoteAccessApi implements RemoteAccessApi {
  ApiClientRemoteAccessApi(this.client);

  final ApiClient client;

  @override
  InsecureServerPermission? get insecure => client.insecureServer;

  @override
  Uri webSocketUri(String path) => client.serverWebSocketUri(path);

  Future<T> _call<T>(Future<T> Function() request) async {
    try {
      return await request();
    } on ApiException catch (error) {
      throw RemoteAccessException(
        error.code,
        retryAfter: error.retryAfterSeconds == null
            ? null
            : Duration(seconds: error.retryAfterSeconds!),
      );
    }
  }

  @override
  Future<RemoteControlTicket> createControlTicket(String instanceId) =>
      _call(() async {
        final body = await client.post('/api/v1/remote/control-tickets', {
          'instance_id': instanceId,
        });
        final ticket = body['ticket'];
        if (!isRemoteTicket(ticket)) {
          throw const RemoteAccessException(RemoteErrorCode.protocolError);
        }
        return RemoteControlTicket(ticket as String);
      });

  @override
  Future<RemoteLinkTicket> createLink({
    required String targetDeviceId,
    required String? targetInstanceId,
    required String? requesterInstanceId,
    required String requestId,
  }) => _call(() async {
    final body = await client.post('/api/v1/remote/links', {
      'target_device_id': targetDeviceId,
      'target_instance_id': targetInstanceId,
      'requester_instance_id': requesterInstanceId,
      'request_id': requestId,
    });
    final linkId = body['link_id'];
    final ticket = body['ticket'];
    final target = body['target'];
    final terminator = body['terminator'] ?? 'device';
    if (!isCanonicalUuid(linkId) ||
        !isRemoteTicket(ticket) ||
        target is! Map ||
        target['device_id'] != targetDeviceId ||
        terminator != 'device') {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    final instance = target['instance_id'];
    return RemoteLinkTicket(
      linkId: linkId as String,
      ticket: ticket as String,
      terminator: terminator as String,
      targetDeviceId: targetDeviceId,
      targetInstanceId: instance is String ? instance : null,
    );
  });

  @override
  Future<void> deleteLink(String linkId) => _call(() async {
    if (!isCanonicalUuid(linkId)) throw ArgumentError.value(linkId, 'linkId');
    await client.delete('/api/v1/remote/links/$linkId');
  });

  @override
  Future<List<Map<String, dynamic>>> listLinks() => _call(() async {
    final body = await client.get('/api/v1/remote/links');
    final links = body['links'];
    if (links is! List) return const [];
    return [
      for (final link in links)
        if (link is Map) Map<String, dynamic>.from(link),
    ];
  });

  @override
  Future<List<Map<String, dynamic>>> devices() => _call(() async {
    final body = await client.get('/api/v1/remote/devices');
    final devices = body['devices'];
    if (devices is! List) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    return [
      for (final device in devices)
        if (device is Map) Map<String, dynamic>.from(device),
    ];
  });

  @override
  Future<RemoteDesktopTicket> createDesktopTicket({
    required String targetDeviceId,
    required String? targetInstanceId,
    required String serverGrant,
    required String protocol,
    required String requestId,
  }) => _call(() async {
    final body = await client.post('/api/v1/remote/desktop-tickets', {
      'target_device_id': targetDeviceId,
      'target_instance_id': targetInstanceId,
      'server_grant': serverGrant,
      'protocol': protocol,
      'request_id': requestId,
    });
    final ticket = body['ticket'];
    if (!isRemoteTicket(ticket)) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    return RemoteDesktopTicket(ticket as String);
  });
}
