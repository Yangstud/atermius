import 'dart:async';
import 'dart:io';

import '../contracts.dart';
import 'egress_pump_io.dart';
import 'route_tunnel.dart';

Future<RemoteRouteTunnel> openRemoteRouteTunnel({
  required RemoteRouteChannelOpener openChannel,
  required String Function(Object error) describeError,
}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  return _IoRouteTunnel(server, openChannel, describeError).._start();
}

class _IoRouteTunnel implements RemoteRouteTunnel {
  _IoRouteTunnel(this._server, this._openChannel, this._describeError);

  final ServerSocket _server;
  final RemoteRouteChannelOpener _openChannel;
  final String Function(Object error) _describeError;
  final _ended = Completer<String?>();
  late final StreamSubscription<Socket> _subscription;
  Socket? _active;
  RemoteChannel? _channel;
  Completer<void>? _cancelOpen;
  bool _closed = false;
  int _accepted = 0;

  @override
  int get port => _server.port;

  @override
  Future<String?> get ended => _ended.future;

  @override
  int get accepted => _accepted;

  @override
  bool get isClosed => _closed;

  void _start() {
    _subscription = _server.listen(
      _accept,
      onError: (Object error) => _end(_describeError(error)),
      onDone: () => _end(null),
    );
  }

  void _accept(Socket socket) {
    if (_closed || _active != null || !socket.remoteAddress.isLoopback) {
      socket.destroy();
      return;
    }
    // One connection at a time: later ones wait in the listen backlog.
    _subscription.pause();
    _active = socket;
    _accepted++;
    unawaited(
      _bridge(socket).whenComplete(() {
        _active = null;
        if (!_closed) _subscription.resume();
      }),
    );
  }

  Future<void> _bridge(Socket socket) async {
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } on Object {
      // Best effort.
    }
    final cancel = _cancelOpen = Completer<void>();
    final RemoteChannel channel;
    try {
      channel = await _openChannel(cancel.future);
    } on Object catch (error) {
      socket.destroy();
      if (!_closed) _end(_describeError(error));
      return;
    } finally {
      if (identical(_cancelOpen, cancel)) _cancelOpen = null;
    }
    if (_closed) {
      socket.destroy();
      await channel.close();
      return;
    }
    _channel = channel;
    try {
      await pumpRemoteChannelSocket(socket, channel);
    } finally {
      if (identical(_channel, channel)) _channel = null;
    }
  }

  void _end(String? reason) {
    if (!_ended.isCompleted) _ended.complete(reason);
    if (reason != null) unawaited(close());
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final cancel = _cancelOpen;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    await _subscription.cancel();
    await _server.close();
    _active?.destroy();
    final channel = _channel;
    if (channel != null && !channel.isClosed) await channel.close();
    if (!_ended.isCompleted) _ended.complete(null);
  }
}
