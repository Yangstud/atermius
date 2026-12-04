// Web has no loopback listeners; desktops through a remote client use the
// server bridge there (design §7.9b).
import '../contracts.dart';
import 'route_tunnel.dart';

Future<RemoteRouteTunnel> openRemoteRouteTunnel({
  required RemoteRouteChannelOpener openChannel,
  required String Function(Object error) describeError,
}) => Future.error(
  const RemoteAccessException(RemoteErrorCode.platformUnsupported),
);
