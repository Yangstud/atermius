import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../api/insecure_server.dart';
import '../../api/server_transport_io.dart';
import 'control_socket.dart';

/// Half of the 100 s idle limit: dart:io closes the socket when a ping is
/// not answered within one interval.
const _pingInterval = Duration(seconds: 50);

Future<RemoteSocket> connectPlatformRemoteSocket(
  Uri uri, {
  InsecureServerPermission? insecure,
}) async => _IoRemoteSocket(
  connectServerIoWebSocket(
    uri,
    insecure: insecure,
    pingInterval: _pingInterval,
  ),
);

Stream<void> platformConnectivityChanges() => const Stream<void>.empty();

class _IoRemoteSocket implements RemoteSocket {
  _IoRemoteSocket(this._channel);

  final IOWebSocketChannel _channel;

  @override
  Future<void> get ready async {
    try {
      await _channel.ready;
    } on WebSocketChannelException catch (error) {
      final cause = error.inner;
      if (cause is WebSocketException && cause.httpStatusCode != null) {
        throw RemoteSocketHandshakeException(cause.httpStatusCode!);
      }
      rethrow;
    }
  }

  @override
  Stream<Object?> get stream => _channel.stream;

  @override
  int? get closeCode => _channel.closeCode;

  @override
  String? get closeReason => _channel.closeReason;

  @override
  void sendText(String text) => _channel.sink.add(text);

  @override
  void sendBytes(Uint8List bytes) => _channel.sink.add(bytes);

  @override
  Future<void> close([int code = 1000, String? reason]) async {
    try {
      await _channel.sink.close(code, reason);
    } on Object {
      // Already closed.
    }
  }
}
