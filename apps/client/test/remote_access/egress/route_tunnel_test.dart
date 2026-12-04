// The requester's route tunnel (design §7.6, I34): one loopback connection
// at a time over `egress.tcp`, close propagation, an RFB handshake through
// it, and the desktop session's use of it (ssh_tunnel_port for RDP).
import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/desktop/desktop_session.dart';
import 'package:aterm_client/desktop/direct/connection.dart';
import 'package:aterm_client/desktop/direct/rfb.dart';
import 'package:aterm_client/desktop/rdp_features.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/egress/egress_tcp_handler.dart';
import 'package:aterm_client/remote_access/egress/remote_egress_socket.dart';
import 'package:aterm_client/remote_access/egress/route_tunnel.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/rdp_local_volumes_fake.dart';
import 'support/egress_fakes.dart';

/// Buffered reads from a socket.
class _Reader {
  _Reader(Socket socket) {
    socket.listen(
      (chunk) {
        _buffer.addAll(chunk);
        _wake();
      },
      onDone: () {
        done = true;
        _wake();
      },
    );
  }

  final _buffer = Queue<int>();
  Completer<void>? _waiting;
  bool done = false;

  void _wake() {
    final waiting = _waiting;
    _waiting = null;
    waiting?.complete();
  }

  Future<List<int>> read(int count) async {
    while (_buffer.length < count) {
      if (done) throw StateError('closed after ${_buffer.length} bytes');
      await (_waiting ??= Completer<void>()).future.timeout(
        const Duration(seconds: 5),
      );
    }
    return [for (var i = 0; i < count; i++) _buffer.removeFirst()];
  }
}

/// Tunnel whose channels go through [MuxPair]s to [EgressTcpHandler] dialling
/// 127.0.0.1:[port].
class _Rig {
  _Rig(this.port);

  final int port;
  final requester = FakeSourceRequester(handler: EgressTcpHandler());
  Object? failure;

  RemoteRouteChannelOpener get opener => (cancel) async {
    final error = failure;
    if (error != null) throw error;
    return openRemoteEgressChannel(
      requester: requester,
      deviceId: 'dev-a',
      host: '127.0.0.1',
      port: port,
      protocol: 'vnc',
      cancel: cancel,
    );
  };

  Future<RemoteRouteTunnel> open() async {
    final tunnel = await openRemoteRouteTunnel(
      openChannel: opener,
      describeError: (error) => 'failed: $error',
    );
    addTearDown(tunnel.close);
    return tunnel;
  }
}

void main() {
  test('carries one connection at a time; the next waits', () async {
    final server = await LoopbackServer.echo();
    addTearDown(server.close);
    final rig = _Rig(server.port);
    final tunnel = await rig.open();

    final first = await Socket.connect(
      InternetAddress.loopbackIPv4,
      tunnel.port,
    );
    final firstReader = _Reader(first);
    first.add([1, 2, 3]);
    expect(await firstReader.read(3), [1, 2, 3]);

    final second = await Socket.connect(
      InternetAddress.loopbackIPv4,
      tunnel.port,
    );
    final secondReader = _Reader(second);
    second.add([4, 5, 6]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(tunnel.accepted, 1);
    expect(rig.requester.opens, hasLength(1));
    expect(secondReader._buffer, isEmpty);

    // The engine drops the first connection: its channel closes and the
    // second one is carried by a fresh channel.
    first.destroy();
    expect(await secondReader.read(3), [4, 5, 6]);
    expect(tunnel.accepted, 2);
    expect(rig.requester.opens, hasLength(2));
    final open = rig.requester.opens.first.$2;
    expect(open['kind'], RemoteChannelKind.egressTcp);
    expect(open['host'], '127.0.0.1');
    expect(open['port'], server.port);
    expect(open['protocol'], 'vnc');
    final firstPair = rig.requester.pairs.first;
    await waitFor(
      () =>
          firstPair.requester.activeCount == 0 &&
          firstPair.target.activeCount == 0,
      reason: 'first channel closed on both ends',
    );
    second.destroy();
  });

  test('the destination closing ends the engine connection', () async {
    final server = await LoopbackServer.start((client) {
      client.add([9, 9]);
      client.close();
    });
    addTearDown(server.close);
    final tunnel = await _Rig(server.port).open();
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      tunnel.port,
    );
    final reader = _Reader(socket);
    expect(await reader.read(2), [9, 9]);
    await waitFor(() => reader.done, reason: 'engine socket ended');
    socket.destroy();
    expect(tunnel.isClosed, isFalse, reason: 'the listener stays');
  });

  test('a channel that cannot open ends the tunnel with its text', () async {
    final rig = _Rig(1)
      ..failure = const RemoteAccessException(RemoteErrorCode.targetOffline);
    final tunnel = await rig.open();
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      tunnel.port,
    );
    final reader = _Reader(socket);
    expect(
      await tunnel.ended.timeout(const Duration(seconds: 5)),
      contains(RemoteErrorCode.targetOffline),
    );
    await waitFor(() => reader.done, reason: 'engine socket dropped');
    expect(tunnel.isClosed, isTrue);
    socket.destroy();
  });

  test('close drops the active connection and its channel', () async {
    final server = await LoopbackServer.echo();
    addTearDown(server.close);
    final rig = _Rig(server.port);
    final tunnel = await rig.open();
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      tunnel.port,
    );
    final reader = _Reader(socket);
    socket.add([7]);
    expect(await reader.read(1), [7]);
    await tunnel.close();
    expect(await tunnel.ended, isNull);
    await waitFor(() => reader.done, reason: 'engine socket dropped');
    final pair = rig.requester.pairs.single;
    await waitFor(
      () => pair.requester.activeCount == 0,
      reason: 'channel closed',
    );
    await expectLater(
      Socket.connect(InternetAddress.loopbackIPv4, tunnel.port),
      throwsA(isA<SocketException>()),
    );
    socket.destroy();
  });

  test('an RFB handshake and a frame pass through the tunnel', () async {
    final rfbServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(rfbServer.close);
    final accepted = rfbServer.first;
    final tunnel = await _Rig(rfbServer.port).open();
    final connection = RfbConnection.connect('127.0.0.1', tunnel.port, '');
    addTearDown(connection.close);
    final events = StreamIterator(connection.events);
    final socket = await accepted;
    addTearDown(socket.destroy);
    final client = _Reader(socket);
    socket.add('RFB 003.008\n'.codeUnits);
    expect(await client.read(12), 'RFB 003.008\n'.codeUnits);
    socket.add([1, 1]); // one security type: None
    expect(await client.read(1), [1]);
    socket.add([0, 0, 0, 0]); // SecurityResult OK
    expect(await client.read(1), [1]); // ClientInit shared
    final init = ByteData(24)
      ..setUint16(0, 2)
      ..setUint16(2, 2);
    socket.add(init.buffer.asUint8List());
    expect((await client.read(20))[0], 0); // SetPixelFormat
    expect((await client.read(28))[0], 2); // SetEncodings
    expect(await client.read(10), [3, 0, 0, 0, 0, 0, 0, 2, 0, 2]);
    final rect = ByteData(16)
      ..setUint16(2, 1)
      ..setUint16(8, 2)
      ..setUint16(10, 2);
    socket.add([...rect.buffer.asUint8List(), ...List.generate(16, (i) => i)]);
    DesktopFrame? frame;
    while (frame == null) {
      expect(
        await events.moveNext().timeout(const Duration(seconds: 5)),
        isTrue,
      );
      final event = events.current;
      if (event is DesktopFrame) frame = event;
    }
    expect((frame.width, frame.height), (2, 2));
    expect(frame.bgra.sublist(0, 4), [0, 1, 2, 255]);
    frame.onConsumed?.call();
    await events.cancel();
  });

  group('DesktopSession with a remote route', () {
    test('RDP dials the route listener and sets ssh_tunnel_port', () async {
      final endpoints = <HostRecord>[];
      final routed = <HostRecord>[];
      final closed = <int>[];
      final connection = _Connection();
      final session = DesktopSession(
        localDrives: await fakeLocalDrives(
          FakeLocalVolumes(os: null, windowsPaths: false),
        ),
        openRemoteRoute: (host, cancellation) async {
          routed.add(host);
          return DesktopSshTunnel(
            49152,
            () async => closed.add(49152),
            Completer<String?>().future,
          );
        },
        openSshTunnel: (_, _) async => throw StateError('no jump host here'),
        directConnectionForTesting: (endpoint) {
          endpoints.add(endpoint);
          return connection;
        },
      )..rdpFeaturesForTesting = const RdpFeatures(RdpFeatures.configV1);
      const host = HostRecord(
        id: 'win',
        name: 'Win',
        address: 'win.lan',
        port: 3389,
        protocol: HostProtocol.rdp,
      );
      await session.connectLocal(host);
      expect(routed.single.address, 'win.lan');
      expect(endpoints.single.endpoint, '127.0.0.1:49152');
      expect(session.rdpTunnelPort, 49152);
      expect(session.directEngineActive, isTrue);
      await session.close();
      session.dispose();
      expect(closed, [49152]);
      expect(session.directEngineActive, isFalse);
    });

    test('a jump host still uses its SSH tunnel', () async {
      final calls = <String>[];
      final session = DesktopSession(
        openRemoteRoute: (_, _) async {
          calls.add('route');
          return DesktopSshTunnel(1, () async {}, Completer<String?>().future);
        },
        openSshTunnel: (_, _) async {
          calls.add('jump');
          return DesktopSshTunnel(2, () async {}, Completer<String?>().future);
        },
        directConnectionForTesting: (_) => _Connection(),
      );
      await session.connectLocal(
        const HostRecord(
          id: 'vnc',
          name: 'VNC',
          address: 'vnc.lan',
          protocol: HostProtocol.vnc,
          jumpHostId: 'bastion',
        ),
      );
      expect(calls, ['jump']);
      await session.close();
      session.dispose();
    });

    test('a route that fails shows its error and dials nothing', () async {
      var dialled = 0;
      final session = DesktopSession(
        openRemoteRoute: (_, _) async =>
            throw StateError('Office PC is offline'),
        directConnectionForTesting: (_) {
          dialled++;
          return _Connection();
        },
      );
      await session.connectLocal(
        const HostRecord(
          id: 'vnc',
          name: 'VNC',
          address: 'vnc.lan',
          protocol: HostProtocol.vnc,
        ),
      );
      expect(dialled, 0);
      expect(session.state, 'disconnected');
      expect(session.error, 'Office PC is offline');
      session.dispose();
    });

    test(
      'VNC end to end: DesktopSession → route tunnel → egress → RFB',
      () async {
        final rfbServer = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(rfbServer.close);
        final accepted = rfbServer.first;
        final rig = _Rig(rfbServer.port);
        final dialled = <HostRecord>[];
        final session = DesktopSession(
          openRemoteRoute: (host, cancellation) async {
            final tunnel = await openRemoteRouteTunnel(
              openChannel: rig.opener,
              describeError: (error) => '$error',
            );
            return DesktopSshTunnel(tunnel.port, tunnel.close, tunnel.ended);
          },
          directConnectionForTesting: (endpoint) {
            dialled.add(endpoint);
            return RfbConnection.connect(endpoint.address, endpoint.port, '');
          },
        );
        final connecting = session.connectLocal(
          const HostRecord(
            id: 'vnc',
            name: 'VNC',
            address: 'vnc.lan',
            protocol: HostProtocol.vnc,
          ),
        );
        final socket = await accepted.timeout(const Duration(seconds: 5));
        addTearDown(socket.destroy);
        final client = _Reader(socket);
        socket.add('RFB 003.008\n'.codeUnits);
        expect(await client.read(12), 'RFB 003.008\n'.codeUnits);
        expect(dialled.single.address, '127.0.0.1');
        expect(rig.requester.opens.single.$2['host'], '127.0.0.1');
        await connecting;
        await session.close();
        session.dispose();
        await waitFor(
          () => rig.requester.pairs.single.requester.activeCount == 0,
          reason: 'egress channel closed with the session',
        );
      },
    );
  });
}

class _Connection implements DirectDesktopConnection {
  final controller = StreamController<DesktopEvent>();
  @override
  Stream<DesktopEvent> get events => controller.stream;
  @override
  Future<void> close() async {
    if (!controller.isClosed) await controller.close();
  }

  @override
  void send(List<Object> command) {}
  @override
  void paste(String text) {}
}
