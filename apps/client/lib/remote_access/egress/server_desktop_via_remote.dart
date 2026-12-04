// Web RDP/VNC through a remote client (design §7.9b, I34): the browser
// cannot dial TCP, so the server's guacd dials through a server-terminated
// link to the device. The browser asks the device for a one-use server
// grant token over its own authenticated link, exchanges it for a desktop
// ticket, and opens /remote/v1/desktop exactly like /desktop/v1/connect.
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../api/insecure_server.dart';
import '../../domain/models.dart';
import '../contracts.dart';
import '../core/remote_access_api.dart';

/// Where and with what the desktop socket is opened.
@immutable
class RemoteDesktopBridgeTicket {
  const RemoteDesktopBridgeTicket({
    required this.socketUri,
    required this.ticket,
    this.insecure,
  });

  final Uri socketUri;
  final String ticket;
  final InsecureServerPermission? insecure;

  @override
  String toString() => 'RemoteDesktopBridgeTicket($socketUri, <redacted>)';
}

/// Grant token from [deviceId] for [host], then a desktop ticket.
/// Throws [RemoteAccessException] (the device refused, the server has no
/// bridge, PIN cancelled, ...).
Future<RemoteDesktopBridgeTicket> openServerDesktopViaRemote({
  required RemoteAccessRequester requester,
  required RemoteAccessApi api,
  required String deviceId,
  required HostRecord host,
  RemotePinPrompt? pinPrompt,
  String Function()? requestId,
}) async {
  final protocol = switch (host.protocol) {
    HostProtocol.rdp => 'rdp',
    HostProtocol.vnc => 'vnc',
    _ => throw const RemoteAccessException(RemoteErrorCode.unsupportedKind),
  };
  final token = await requester.requestServerGrant(
    RemoteTargetRef(deviceId),
    protocol: protocol,
    host: host.address,
    port: host.port,
    pinPrompt: pinPrompt,
  );
  final ticket = await api.createDesktopTicket(
    targetDeviceId: deviceId,
    targetInstanceId: null,
    serverGrant: token,
    protocol: protocol,
    requestId: requestId?.call() ?? const Uuid().v4(),
  );
  if (!isRemoteTicket(ticket.ticket)) {
    throw const RemoteAccessException(RemoteErrorCode.protocolError);
  }
  return RemoteDesktopBridgeTicket(
    socketUri: api.webSocketUri(RemoteAccessProtocol.desktopPath),
    ticket: ticket.ticket,
    insecure: api.insecure,
  );
}
