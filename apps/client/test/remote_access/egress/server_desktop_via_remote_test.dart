// Web RDP/VNC through a remote client (design §7.9b, I34): server grant
// from the device, desktop ticket, then /remote/v1/desktop exactly like
// /desktop/v1/connect.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/api/insecure_server.dart';
import 'package:aterm_client/desktop/desktop_session.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/remote_access_api.dart';
import 'package:aterm_client/remote_access/egress/server_desktop_via_remote.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/egress_fakes.dart';

const _office = '22222222-2222-4222-8222-222222222222';
final _ticket = 'T' * 43;

class _Api implements RemoteAccessApi {
  _Api(this.base);

  final Uri base;
  final tickets = <Map<String, Object?>>[];
  String ticket = _ticket;

  @override
  InsecureServerPermission? get insecure => null;

  @override
  Uri webSocketUri(String path) => base.replace(path: '/$path');

  @override
  Future<RemoteDesktopTicket> createDesktopTicket({
    required String targetDeviceId,
    required String? targetInstanceId,
    required String serverGrant,
    required String protocol,
    required String requestId,
  }) async {
    tickets.add({
      'target_device_id': targetDeviceId,
      'target_instance_id': targetInstanceId,
      'server_grant': serverGrant,
      'protocol': protocol,
      'request_id': requestId,
    });
    return RemoteDesktopTicket(ticket);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

const _rdp = HostRecord(
  id: 'desk',
  name: 'Desk',
  address: 'desk.lan',
  port: 3389,
  protocol: HostProtocol.rdp,
  username: 'alice',
);

Matcher _remoteError(String code) =>
    isA<RemoteAccessException>().having((e) => e.code, 'code', code);

void main() {
  test('grant from the device, then a ticket for that grant', () async {
    final requester = FakeSourceRequester();
    final api = _Api(Uri.parse('wss://server.test'));
    final bridge = await openServerDesktopViaRemote(
      requester: requester,
      api: api,
      deviceId: _office,
      host: _rdp,
      requestId: () => 'req-1',
    );
    expect(requester.grants.single, (_office, 'rdp', 'desk.lan', 3389));
    expect(api.tickets.single, {
      'target_device_id': _office,
      'target_instance_id': null,
      'server_grant': requester.grantToken,
      'protocol': 'rdp',
      'request_id': 'req-1',
    });
    expect(bridge.socketUri.toString(), 'wss://server.test/remote/v1/desktop');
    expect(bridge.ticket, _ticket);
    expect(bridge.toString(), isNot(contains(_ticket)));
    expect(requester.opens, isEmpty, reason: 'no egress channel from Web');
  });

  test('a refused grant creates no ticket', () async {
    final requester = FakeSourceRequester()
      ..grantError = const RemoteAccessException(
        RemoteErrorCode.targetForbidden,
      );
    final api = _Api(Uri.parse('wss://server.test'));
    await expectLater(
      openServerDesktopViaRemote(
        requester: requester,
        api: api,
        deviceId: _office,
        host: _rdp,
      ),
      throwsA(_remoteError(RemoteErrorCode.targetForbidden)),
    );
    expect(api.tickets, isEmpty);
  });

  test('a malformed ticket and a terminal host are refused', () async {
    final api = _Api(Uri.parse('wss://server.test'))..ticket = 'short';
    await expectLater(
      openServerDesktopViaRemote(
        requester: FakeSourceRequester(),
        api: api,
        deviceId: _office,
        host: _rdp,
      ),
      throwsA(_remoteError(RemoteErrorCode.protocolError)),
    );
    final requester = FakeSourceRequester();
    await expectLater(
      openServerDesktopViaRemote(
        requester: requester,
        api: api,
        deviceId: _office,
        host: const HostRecord(id: 's', name: 'S', address: 'ssh.lan'),
      ),
      throwsA(_remoteError(RemoteErrorCode.unsupportedKind)),
    );
    expect(requester.grants, isEmpty);
  });

  group('DesktopSession.connectViaRemoteServer', () {
    test(
      'sends the ticket, then the DesktopHello, on the bridge socket',
      () async {
        final frames = <Object?>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final paths = <String>[];
        WebSocket? bridgeSocket;
        server.listen((request) async {
          paths.add(request.uri.path);
          final socket = await WebSocketTransformer.upgrade(request);
          bridgeSocket = socket;
          socket.listen(frames.add, onDone: () => socket.close());
        });
        final api = _Api(Uri.parse('ws://127.0.0.1:${server.port}'));
        final requester = FakeSourceRequester();
        final session = DesktopSession();
        await session.connectViaRemoteServer(
          _rdp.copyWith(
            login: const HostLogin(kind: AuthKind.password, password: 'pw'),
          ),
          openBridge: (host) => openServerDesktopViaRemote(
            requester: requester,
            api: api,
            deviceId: _office,
            host: host,
          ),
          describeError: (error) => 'failed: $error',
        );
        await waitFor(() => frames.length >= 2, reason: 'ticket and hello');
        expect(paths, ['/remote/v1/desktop']);
        expect(frames.first, _ticket);
        final hello = jsonDecode(frames[1]! as String) as Map<String, Object?>;
        expect(hello['protocol'], 'rdp');
        expect(hello['username'], 'alice');
        expect(hello['password'], 'pw');
        expect(session.directEngineActive, isFalse, reason: 'guacd path');
        // The bridge ends the session (as guacd does after a disconnect).
        await bridgeSocket?.close();
        await session.close();
        session.dispose();
      },
    );

    test(
      'a failed grant shows the device reason; a jump host is refused',
      () async {
        var asked = 0;
        final session = DesktopSession();
        await session.connectViaRemoteServer(
          _rdp,
          openBridge: (_) async {
            asked++;
            throw const RemoteAccessException(RemoteErrorCode.targetOffline);
          },
          describeError: (error) => 'device says ${(error as dynamic).code}',
        );
        expect(asked, 1);
        expect(session.state, 'disconnected');
        expect(session.error, 'device says ${RemoteErrorCode.targetOffline}');
        session.dispose();

        final jump = DesktopSession();
        await jump.connectViaRemoteServer(
          _rdp.copyWith(jumpHostId: 'bastion'),
          openBridge: (_) async {
            asked++;
            throw StateError('unreachable');
          },
          describeError: (error) => '$error',
        );
        expect(asked, 1, reason: 'never asks the device');
        expect(jump.state, 'disconnected');
        jump.dispose();
      },
    );
  });
}
