// Native resolver and TCP dialler for `egress.tcp` (protocol §14.1).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../contracts.dart';
import 'egress_dialer.dart';
import 'egress_floor.dart';
import 'egress_pump_io.dart';

bool get remoteEgressDialSupported => true;

Future<List<RemoteEgressAddress>> remoteEgressLookup(String host) async {
  final addresses = await InternetAddress.lookup(host);
  return [
    for (final address in addresses)
      if (address.type == InternetAddressType.IPv4 ||
          address.type == InternetAddressType.IPv6)
        RemoteEgressAddress(
          raw: address.rawAddress,
          text: address.address,
          handle: address,
        ),
  ];
}

Future<RemoteEgressConnection> remoteEgressConnect(
  RemoteEgressAddress address,
  int port,
  Duration timeout,
) async {
  final handle = address.handle;
  final target = handle is InternetAddress
      ? handle
      : InternetAddress.tryParse(address.text) ??
            InternetAddress.fromRawAddress(Uint8List.fromList(address.raw));
  // The floor again on exactly what is dialled.
  if (remoteEgressAddressForbidden(target.rawAddress) ||
      !remoteEgressPortAllowed(port)) {
    throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
  }
  final task = await Socket.startConnect(target, port);
  final socket = await task.socket.timeout(
    timeout,
    onTimeout: () {
      task.cancel();
      throw TimeoutException('egress connect');
    },
  );
  try {
    socket.setOption(SocketOption.tcpNoDelay, true);
  } on Object {
    // Best effort.
  }
  final remote = socket.remoteAddress;
  if (remoteEgressAddressForbidden(remote.rawAddress)) {
    socket.destroy();
    throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
  }
  return _IoEgressConnection(socket, remote);
}

class _IoEgressConnection implements RemoteEgressConnection {
  _IoEgressConnection(this._socket, this._remote);

  final Socket _socket;
  final InternetAddress _remote;

  @override
  String get address => _remote.address;

  @override
  String get family =>
      _remote.type == InternetAddressType.IPv6 ? 'ipv6' : 'ipv4';

  @override
  Future<void> run(RemoteChannel channel) =>
      pumpRemoteChannelSocket(_socket, channel);

  @override
  void destroy() => _socket.destroy();
}
