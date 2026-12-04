// Web: a browser is never a remote-access target (design I5).
import '../contracts.dart';
import 'egress_dialer.dart';

bool get remoteEgressDialSupported => false;

Future<List<RemoteEgressAddress>> remoteEgressLookup(String host) =>
    Future.error(
      const RemoteAccessException(RemoteErrorCode.platformUnsupported),
    );

Future<RemoteEgressConnection> remoteEgressConnect(
  RemoteEgressAddress address,
  int port,
  Duration timeout,
) => Future.error(
  const RemoteAccessException(RemoteErrorCode.platformUnsupported),
);
