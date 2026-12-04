// Name resolution and TCP dialling for the target side of `egress.tcp`.
// The handler logic is pure Dart; the OS resolver and sockets live in
// egress_dialer_io.dart (native) and are refused on Web (never a target).
import 'package:flutter/foundation.dart';

import '../contracts.dart';
import 'egress_dialer_stub.dart'
    if (dart.library.io) 'egress_dialer_io.dart'
    as platform;

/// One resolved destination address.
@immutable
class RemoteEgressAddress {
  const RemoteEgressAddress({
    required this.raw,
    required this.text,
    this.handle,
  });

  /// 4 or 16 bytes; the egress floor is applied to these.
  final List<int> raw;
  final String text;

  /// Platform address object (keeps an IPv6 scope id), when there is one.
  final Object? handle;

  String get family => raw.length == 16 ? 'ipv6' : 'ipv4';
}

/// A connected TCP stream on the target, bridged to one channel by [run].
abstract interface class RemoteEgressConnection {
  /// Address actually connected to, for ACCEPT (`address`, `family`).
  String get address;
  String get family;

  /// Pumps bytes both ways until both directions ended or either side
  /// failed or closed, then releases the socket.
  Future<void> run(RemoteChannel channel);

  /// Drops the connection at once (an ACCEPT that never ran).
  void destroy();
}

/// OS resolver. Throws on failure; the handler maps it to DNS_FAILED.
typedef RemoteEgressResolver = Future<List<RemoteEgressAddress>> Function(
  String host,
);

/// Dials one address. Throws [RemoteAccessException], a TimeoutException
/// when [timeout] elapsed, or any other error for an unreachable target.
typedef RemoteEgressConnector = Future<RemoteEgressConnection> Function(
  RemoteEgressAddress address,
  int port,
  Duration timeout,
);

/// Whether this platform can serve `egress.tcp` (native only).
bool get remoteEgressDialSupported => platform.remoteEgressDialSupported;

Future<List<RemoteEgressAddress>> remoteEgressLookup(String host) =>
    platform.remoteEgressLookup(host);

Future<RemoteEgressConnection> remoteEgressConnect(
  RemoteEgressAddress address,
  int port,
  Duration timeout,
) => platform.remoteEgressConnect(address, port, timeout);
