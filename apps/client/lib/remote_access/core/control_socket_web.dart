import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../api/insecure_server.dart';
import 'control_socket.dart';

Future<RemoteSocket> connectPlatformRemoteSocket(
  Uri uri, {
  InsecureServerPermission? insecure,
}) async {
  // The browser decides certificate trust and sets Origin itself.
  return _WebRemoteSocket(WebSocketChannel.connect(uri));
}

Stream<void> platformConnectivityChanges() {
  late final StreamController<void> controller;
  final listener = ((web.Event _) => controller.add(null)).toJS;
  controller = StreamController<void>.broadcast(
    onListen: () => web.window.addEventListener('online', listener),
    onCancel: () => web.window.removeEventListener('online', listener),
  );
  return controller.stream;
}

class _WebRemoteSocket implements RemoteSocket {
  _WebRemoteSocket(this._channel);

  final WebSocketChannel _channel;

  @override
  Future<void> get ready => _channel.ready;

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
