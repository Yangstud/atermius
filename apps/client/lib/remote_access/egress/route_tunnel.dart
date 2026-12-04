// The requester's route tunnel (design §7.6): a loopback listener whose
// connections are carried, one at a time, by `egress.tcp` channels through
// a remote client. Native RDP/VNC engines and the local guacd dial
// 127.0.0.1:<port> exactly as they dial a jump-host tunnel today.
import '../contracts.dart';
import 'route_tunnel_stub.dart'
    if (dart.library.io) 'route_tunnel_io.dart'
    as platform;

/// Opens the egress channel for one accepted connection. [cancel]
/// completes when the tunnel closes while the channel is being opened.
typedef RemoteRouteChannelOpener = Future<RemoteChannel> Function(
  Future<void> cancel,
);

abstract interface class RemoteRouteTunnel {
  /// Loopback port the engine dials.
  int get port;

  /// Completes once the tunnel stops: null after [close], otherwise the
  /// text of the error that ended it (a channel that could not be opened).
  Future<String?> get ended;

  /// Accepted connections so far.
  int get accepted;

  bool get isClosed;

  /// Stops listening and drops the active connection and its channel.
  Future<void> close();
}

/// Binds `127.0.0.1:0`. Throws [RemoteAccessException] with
/// PLATFORM_UNSUPPORTED on Web. [describeError] turns an open failure into
/// the text [RemoteRouteTunnel.ended] completes with.
Future<RemoteRouteTunnel> openRemoteRouteTunnel({
  required RemoteRouteChannelOpener openChannel,
  required String Function(Object error) describeError,
}) => platform.openRemoteRouteTunnel(
  openChannel: openChannel,
  describeError: describeError,
);
