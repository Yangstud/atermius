// Target side of `egress.tcp` (design §7.6, §7.9b, I13; protocol §14.1).
//
// The handler dials exactly what the OPEN (or, on a server-terminated link,
// the consumed server grant token) names. It never looks at host
// connection sources, never chains through another device or the server,
// and never opens a link itself (design §8.5). The C2 dispatcher has
// already checked Remote Access, the grant, the requester and the channel
// caps; this handler re-checks the server-terminated invariant itself.
import 'dart:async';

import 'package:clock/clock.dart';

import '../contracts.dart';
import 'egress_dialer.dart';
import 'egress_floor.dart';
import 'remote_egress_socket.dart' show remoteEgressWindow;

const remoteEgressProtocols = {'ssh', 'telnet', 'vnc', 'rdp', 'tcp'};

class EgressTcpHandler implements RemoteChannelHandler {
  EgressTcpHandler({
    RemoteEgressResolver? resolve,
    RemoteEgressConnector? connect,
    this.dnsTimeout = const Duration(seconds: 5),
    this.connectTimeout = const Duration(seconds: 15),
    this.startTimeout = const Duration(seconds: 10),
    this.window = remoteEgressWindow,
  }) : _resolve = resolve ?? remoteEgressLookup,
       _connect = connect ?? remoteEgressConnect;

  final RemoteEgressResolver _resolve;
  final RemoteEgressConnector _connect;
  final Duration dnsTimeout;
  final Duration connectTimeout;

  /// An accepted connection whose channel never starts (the link closed
  /// between ACCEPT and run) is dropped after this long.
  final Duration startTimeout;
  final int window;

  @override
  String get kind => RemoteChannelKind.egressTcp;

  @override
  Future<RemoteChannelAcceptance> accept(RemoteInboundOpen open) async {
    final target = remoteEgressTarget(open);
    final addresses = await _addresses(target.host);
    final connection = await _dial(addresses, target.port);
    var started = false;
    final expiry = Timer(startTimeout, () {
      if (!started) connection.destroy();
    });
    return RemoteChannelAcceptance(
      info: {'address': connection.address, 'family': connection.family},
      window: window,
      run: (channel) async {
        if (started) {
          await channel.close(RemoteErrorCode.protocolError);
          return;
        }
        started = true;
        expiry.cancel();
        await connection.run(channel);
      },
    );
  }

  Future<List<RemoteEgressAddress>> _addresses(String host) async {
    final literal = remoteEgressIpLiteral(host);
    List<RemoteEgressAddress> addresses;
    if (literal != null) {
      addresses = [RemoteEgressAddress(raw: literal, text: _bare(host))];
    } else {
      try {
        addresses = await _resolve(host).timeout(dnsTimeout);
      } on RemoteAccessException {
        rethrow;
      } on Object {
        throw const RemoteAccessException(RemoteErrorCode.dnsFailed);
      }
      if (addresses.isEmpty) {
        throw const RemoteAccessException(RemoteErrorCode.dnsFailed);
      }
    }
    final allowed = [
      for (final address in addresses)
        if (!remoteEgressAddressForbidden(address.raw)) address,
    ];
    if (allowed.isEmpty) {
      throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
    }
    return allowed;
  }

  Future<RemoteEgressConnection> _dial(
    List<RemoteEgressAddress> addresses,
    int port,
  ) async {
    final deadline = clock.now().add(connectTimeout);
    var timedOut = false;
    for (final address in addresses) {
      final left = deadline.difference(clock.now());
      if (left <= Duration.zero) {
        timedOut = true;
        break;
      }
      try {
        return await _connect(address, port, left);
      } on RemoteAccessException catch (error) {
        if (error.code == RemoteErrorCode.targetForbidden) rethrow;
        timedOut = false;
      } on TimeoutException {
        timedOut = true;
      } on Object {
        timedOut = false;
      }
    }
    throw RemoteAccessException(
      timedOut
          ? RemoteErrorCode.egressTimeout
          : RemoteErrorCode.targetUnreachable,
    );
  }
}

/// The destination of [open], validated. Throws [RemoteAccessException].
///
/// * Device-terminated OPEN: `host` (1–255 characters, no spaces or control
///   characters), `port` and `protocol` from the OPEN. A `serverGrant` there
///   breaks the dispatcher invariant and is refused.
/// * Server-terminated OPEN: host, port and protocol come only from the
///   consumed token. An OPEN that names another host or port is refused.
/// * Port 0 and literal addresses below the floor: TARGET_FORBIDDEN.
({String host, int port, String protocol}) remoteEgressTarget(
  RemoteInboundOpen open,
) {
  final params = open.params;
  if (params['kind'] != RemoteChannelKind.egressTcp) {
    throw const RemoteAccessException(RemoteErrorCode.unsupportedKind);
  }
  final grant = open.serverGrant;
  final String host;
  final int port;
  final String protocol;
  if (open.serverTerminated) {
    if (grant == null) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    final named = params['host'];
    final namedPort = params['port'];
    if ((named != null && named != grant.host) ||
        (namedPort != null && namedPort != grant.port)) {
      throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
    }
    host = grant.host;
    port = grant.port;
    protocol = grant.protocol;
  } else {
    if (grant != null) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    final named = params['host'];
    final namedPort = params['port'];
    final namedProtocol = params['protocol'];
    if (named is! String || namedPort is! int || namedProtocol is! String) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    host = named;
    port = namedPort;
    protocol = namedProtocol;
  }
  if (!_validHost(host) || !remoteEgressProtocols.contains(protocol)) {
    throw const RemoteAccessException(RemoteErrorCode.protocolError);
  }
  if (port < 0 || port > 65535) {
    throw const RemoteAccessException(RemoteErrorCode.protocolError);
  }
  if (!remoteEgressPortAllowed(port) || remoteEgressLiteralForbidden(host)) {
    throw const RemoteAccessException(RemoteErrorCode.targetForbidden);
  }
  return (host: host, port: port, protocol: protocol);
}

bool _validHost(String host) {
  if (host.isEmpty || host.length > 255) return false;
  for (final unit in host.codeUnits) {
    if (unit <= 0x20 || unit == 0x7f) return false;
  }
  return !host.contains('/') && !host.contains('\\') && !host.contains('@');
}

String _bare(String host) => host.startsWith('[') && host.endsWith(']')
    ? host.substring(1, host.length - 1)
    : host;
