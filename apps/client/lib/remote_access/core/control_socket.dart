// WebSocket seam for the remote-access control and link sockets. The control
// client and link connection only see [RemoteSocket], so tests drive them
// with in-memory sockets.
import 'dart:async';
import 'dart:typed_data';

import '../../api/insecure_server.dart';
import 'control_socket_web.dart'
    if (dart.library.io) 'control_socket_io.dart'
    as platform;

abstract interface class RemoteSocket {
  /// Completes when the WebSocket handshake finished. Throws
  /// [RemoteSocketHandshakeException] when the server refused the upgrade
  /// with a status the platform exposes.
  Future<void> get ready;

  /// Text frames as [String], binary frames as [List<int>].
  Stream<Object?> get stream;
  int? get closeCode;
  String? get closeReason;
  void sendText(String text);
  void sendBytes(Uint8List bytes);
  Future<void> close([int code = 1000, String? reason]);
}

class RemoteSocketHandshakeException implements Exception {
  const RemoteSocketHandshakeException(this.statusCode);

  final int statusCode;

  @override
  String toString() => 'RemoteSocketHandshakeException($statusCode)';
}

typedef RemoteSocketConnector = Future<RemoteSocket> Function(
  Uri uri, {
  InsecureServerPermission? insecure,
});

/// Native: dart:io WebSocket without an Origin header (the server accepts an
/// absent Origin, protocol §3) and with a ping interval, so a dead
/// connection is noticed within about 100 s even though the server's Pings
/// are invisible to the app. Web: the browser WebSocket.
Future<RemoteSocket> connectRemoteSocket(
  Uri uri, {
  InsecureServerPermission? insecure,
}) => platform.connectPlatformRemoteSocket(uri, insecure: insecure);

/// Fires when the platform reports that connectivity came back. Reconnects
/// then skip the backoff (design §4.2).
Stream<void> remoteConnectivityChanges() =>
    platform.platformConnectivityChanges();
