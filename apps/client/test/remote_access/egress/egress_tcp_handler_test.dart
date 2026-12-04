// Target-side egress handler (design §7.6, §7.9b, I13; protocol §14.1):
// the server-terminated invariant, the floor on every resolved address,
// DNS and connect limits, and the TCP bridge.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/egress/egress_dialer.dart';
import 'package:aterm_client/remote_access/egress/egress_tcp_handler.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/egress_fakes.dart';

RemoteInboundOpen _open(
  Map<String, Object?> params, {
  bool serverTerminated = false,
  RemoteServerGrantUse? grant,
}) => RemoteInboundOpen(
  linkId: 'link-1',
  grantId: 'grant-1',
  requesterDeviceId: 'dev-b',
  requesterPlatform: serverTerminated ? 'web' : 'linux',
  tier: RemoteRequesterTier.strong,
  serverTerminated: serverTerminated,
  params: {'kind': RemoteChannelKind.egressTcp, 'window': 1 << 20, ...params},
  serverGrant: grant,
);

Matcher _rejects(String code) =>
    throwsA(isA<RemoteAccessException>().having((e) => e.code, 'code', code));

class _Dialled implements RemoteEgressConnection {
  _Dialled(this.target);
  final RemoteEgressAddress target;
  bool destroyed = false;
  RemoteChannel? ran;

  @override
  String get address => target.text;

  @override
  String get family => target.family;

  @override
  Future<void> run(RemoteChannel channel) async => ran = channel;

  @override
  void destroy() => destroyed = true;
}

class _Recorder {
  final lookups = <String>[];
  final dials = <(String, int)>[];
  final connections = <_Dialled>[];
  Map<String, List<RemoteEgressAddress>> names = {};
  Object? Function(RemoteEgressAddress address)? failure;

  Future<List<RemoteEgressAddress>> resolve(String host) async {
    lookups.add(host);
    final result = names[host];
    if (result == null) throw const SocketException('no such host');
    return result;
  }

  Future<RemoteEgressConnection> connect(
    RemoteEgressAddress address,
    int port,
    Duration timeout,
  ) async {
    dials.add((address.text, port));
    final error = failure?.call(address);
    if (error != null) throw error;
    final connection = _Dialled(address);
    connections.add(connection);
    return connection;
  }

  EgressTcpHandler handler({
    Duration dnsTimeout = const Duration(seconds: 5),
    Duration connectTimeout = const Duration(seconds: 15),
    Duration startTimeout = const Duration(seconds: 10),
  }) => EgressTcpHandler(
    resolve: resolve,
    connect: connect,
    dnsTimeout: dnsTimeout,
    connectTimeout: connectTimeout,
    startTimeout: startTimeout,
  );
}

RemoteEgressAddress _address(String text) =>
    RemoteEgressAddress(raw: InternetAddress(text).rawAddress, text: text);

void main() {
  late _Recorder recorder;
  setUp(() => recorder = _Recorder());

  group('device-terminated OPEN', () {
    test('dials the named host and reports address and family', () async {
      recorder.names['db.lan'] = [_address('10.0.0.5')];
      final acceptance = await recorder.handler().accept(
        _open({'host': 'db.lan', 'port': 22, 'protocol': 'ssh'}),
      );
      expect(recorder.dials, [('10.0.0.5', 22)]);
      expect(acceptance.info, {'address': '10.0.0.5', 'family': 'ipv4'});
      expect(acceptance.window, 1024 * 1024);
    });

    test('refuses an OPEN that carries a server grant', () async {
      await expectLater(
        recorder.handler().accept(
          _open(
            {'host': 'db.lan', 'port': 22, 'protocol': 'ssh'},
            grant: const RemoteServerGrantUse(
              protocol: 'rdp',
              host: 'db.lan',
              port: 22,
            ),
          ),
        ),
        _rejects(RemoteErrorCode.protocolError),
      );
      expect(recorder.lookups, isEmpty);
      expect(recorder.dials, isEmpty);
    });

    test('port 0 is forbidden; malformed fields are protocol errors', () async {
      final handler = recorder.handler();
      await expectLater(
        handler.accept(
          _open({'host': '10.0.0.5', 'port': 0, 'protocol': 'ssh'}),
        ),
        _rejects(RemoteErrorCode.targetForbidden),
      );
      for (final params in <Map<String, Object?>>[
        {'host': '10.0.0.5', 'port': 70000, 'protocol': 'ssh'},
        {'host': '10.0.0.5', 'port': '22', 'protocol': 'ssh'},
        {'host': '', 'port': 22, 'protocol': 'ssh'},
        {'host': 'a b', 'port': 22, 'protocol': 'ssh'},
        {'host': 'x' * 256, 'port': 22, 'protocol': 'ssh'},
        {'port': 22, 'protocol': 'ssh'},
        {'host': '10.0.0.5', 'port': 22, 'protocol': 'ftp'},
        {'host': '10.0.0.5', 'port': 22},
      ]) {
        await expectLater(
          handler.accept(_open(params)),
          _rejects(RemoteErrorCode.protocolError),
          reason: '$params',
        );
      }
      expect(recorder.dials, isEmpty);
    });

    test('forbidden literals are refused without DNS or a dial', () async {
      final handler = recorder.handler();
      for (final host in [
        '169.254.169.254',
        '100.100.100.200',
        'fd00:ec2::254',
        '::ffff:169.254.169.254',
        '224.0.0.1',
        '255.255.255.255',
        '0.0.0.0',
        '::',
      ]) {
        await expectLater(
          handler.accept(_open({'host': host, 'port': 80, 'protocol': 'tcp'})),
          _rejects(RemoteErrorCode.targetForbidden),
          reason: host,
        );
      }
      expect(recorder.lookups, isEmpty);
      expect(recorder.dials, isEmpty);
    });

    test('loopback and link-local literals are allowed', () async {
      final handler = recorder.handler();
      for (final host in ['127.0.0.1', '::1', 'fe80::1']) {
        await handler.accept(
          _open({'host': host, 'port': 22, 'protocol': 'ssh'}),
        );
      }
      expect(recorder.dials.map((d) => d.$1), ['127.0.0.1', '::1', 'fe80::1']);
    });

    test('the floor applies to every resolved address', () async {
      recorder.names['metadata.test'] = [
        _address('169.254.169.254'),
        _address('::ffff:169.254.169.254'),
      ];
      recorder.names['mixed.test'] = [
        _address('169.254.169.254'),
        _address('224.0.0.9'),
        _address('192.0.2.7'),
      ];
      final handler = recorder.handler();
      await expectLater(
        handler.accept(
          _open({'host': 'metadata.test', 'port': 80, 'protocol': 'tcp'}),
        ),
        _rejects(RemoteErrorCode.targetForbidden),
      );
      expect(recorder.dials, isEmpty);
      await handler.accept(
        _open({'host': 'mixed.test', 'port': 80, 'protocol': 'tcp'}),
      );
      expect(recorder.dials, [('192.0.2.7', 80)]);
    });

    test('DNS failure, empty answers and a 5 s DNS timeout', () async {
      final handler = recorder.handler(
        dnsTimeout: const Duration(milliseconds: 50),
      );
      await expectLater(
        handler.accept(
          _open({'host': 'nx.test', 'port': 22, 'protocol': 'ssh'}),
        ),
        _rejects(RemoteErrorCode.dnsFailed),
      );
      recorder.names['empty.test'] = [];
      await expectLater(
        handler.accept(
          _open({'host': 'empty.test', 'port': 22, 'protocol': 'ssh'}),
        ),
        _rejects(RemoteErrorCode.dnsFailed),
      );
      final slow = EgressTcpHandler(
        resolve: (_) => Completer<List<RemoteEgressAddress>>().future,
        connect: recorder.connect,
        dnsTimeout: const Duration(milliseconds: 50),
      );
      await expectLater(
        slow.accept(
          _open({'host': 'slow.test', 'port': 22, 'protocol': 'ssh'}),
        ),
        _rejects(RemoteErrorCode.dnsFailed),
      );
      expect(recorder.dials, isEmpty);
    });

    test(
      'connect failures: next address, then UNREACHABLE or TIMEOUT',
      () async {
        recorder.names['two.test'] = [
          _address('192.0.2.1'),
          _address('192.0.2.2'),
        ];
        recorder.failure = (address) => address.text == '192.0.2.1'
            ? const SocketException('refused')
            : null;
        await recorder.handler().accept(
          _open({'host': 'two.test', 'port': 22, 'protocol': 'ssh'}),
        );
        expect(recorder.dials, [('192.0.2.1', 22), ('192.0.2.2', 22)]);

        recorder.failure = (_) => const SocketException('refused');
        await expectLater(
          recorder.handler().accept(
            _open({'host': 'two.test', 'port': 22, 'protocol': 'ssh'}),
          ),
          _rejects(RemoteErrorCode.targetUnreachable),
        );
        recorder.failure = (_) => TimeoutException('slow');
        await expectLater(
          recorder.handler().accept(
            _open({'host': '192.0.2.9', 'port': 22, 'protocol': 'ssh'}),
          ),
          _rejects(RemoteErrorCode.egressTimeout),
        );
      },
    );

    test('a connection whose channel never runs is dropped', () async {
      final acceptance = await recorder
          .handler(startTimeout: const Duration(milliseconds: 30))
          .accept(_open({'host': '10.0.0.5', 'port': 22, 'protocol': 'ssh'}));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(recorder.connections.single.destroyed, isTrue);
      expect(acceptance.window, greaterThan(0));
    });
  });

  group('server-terminated OPEN (only from the token, §7.9b)', () {
    const grant = RemoteServerGrantUse(
      protocol: 'rdp',
      host: 'desk.lan',
      port: 3389,
    );

    test('dials the token target; the OPEN carries no host', () async {
      recorder.names['desk.lan'] = [_address('10.1.1.9')];
      final acceptance = await recorder.handler().accept(
        _open(const {}, serverTerminated: true, grant: grant),
      );
      expect(recorder.lookups, ['desk.lan']);
      expect(recorder.dials, [('10.1.1.9', 3389)]);
      expect(acceptance.info['address'], '10.1.1.9');
    });

    test('an OPEN naming the token target itself is served', () async {
      recorder.names['desk.lan'] = [_address('10.1.1.9')];
      await recorder.handler().accept(
        _open(
          const {'host': 'desk.lan', 'port': 3389},
          serverTerminated: true,
          grant: grant,
        ),
      );
      expect(recorder.dials, [('10.1.1.9', 3389)]);
    });

    test('refuses an OPEN whose host or port differ from the token', () async {
      recorder.names['desk.lan'] = [_address('10.1.1.9')];
      recorder.names['other.lan'] = [_address('10.1.1.10')];
      final handler = recorder.handler();
      for (final params in <Map<String, Object?>>[
        {'host': 'other.lan', 'port': 3389},
        {'host': 'desk.lan', 'port': 22},
        {'port': 5900},
        {'host': '169.254.169.254'},
      ]) {
        await expectLater(
          handler.accept(_open(params, serverTerminated: true, grant: grant)),
          _rejects(RemoteErrorCode.targetForbidden),
          reason: '$params',
        );
      }
      expect(recorder.lookups, isEmpty);
      expect(recorder.dials, isEmpty);
    });

    test('a server-terminated OPEN without a token is refused', () async {
      await expectLater(
        recorder.handler().accept(
          _open(const {
            'host': 'desk.lan',
            'port': 3389,
          }, serverTerminated: true),
        ),
        _rejects(RemoteErrorCode.protocolError),
      );
      expect(recorder.dials, isEmpty);
    });

    test('the floor applies again at dial time', () async {
      recorder.names['desk.lan'] = [_address('169.254.169.254')];
      await expectLater(
        recorder.handler().accept(
          _open(const {}, serverTerminated: true, grant: grant),
        ),
        _rejects(RemoteErrorCode.targetForbidden),
      );
      expect(recorder.dials, isEmpty);
    });

    test('a token for a forbidden literal is refused', () async {
      await expectLater(
        recorder.handler().accept(
          _open(
            const {},
            serverTerminated: true,
            grant: const RemoteServerGrantUse(
              protocol: 'vnc',
              host: '100.100.100.200',
              port: 5900,
            ),
          ),
        ),
        _rejects(RemoteErrorCode.targetForbidden),
      );
    });
  });

  group('real sockets', () {
    test('bridges TCP both ways with half-close and CLOSE eof', () async {
      // The server answers only after the client's EOF.
      final received = <int>[];
      final server = await LoopbackServer.start((client) {
        client.listen(
          received.addAll,
          onDone: () {
            client.add(utf8.encode('got ${received.length}'));
            client.close();
          },
        );
      });
      addTearDown(server.close);
      final pair = MuxPair(handler: EgressTcpHandler());
      final channel = await pair.requester.open({
        'kind': RemoteChannelKind.egressTcp,
        'host': '127.0.0.1',
        'port': server.port,
        'protocol': 'tcp',
        'window': 1 << 20,
      });
      expect(channel.info['address'], '127.0.0.1');
      expect(channel.info['family'], 'ipv4');
      final reply = <int>[];
      final ended = Completer<void>();
      channel.data.listen(reply.addAll, onDone: ended.complete);
      final controls = <Map<String, Object?>>[];
      channel.control.listen(controls.add);
      await channel.send(pattern(100000));
      await channel.sendControl(const {'t': 'eof'});
      await waitFor(() => controls.any((m) => m['t'] == 'eof'), reason: 'eof');
      expect(utf8.decode(reply), 'got 100000');
      expect(received, pattern(100000));
      await channel.close('eof');
      expect(await channel.done, 'eof');
      await Future.wait(pair.runs);
      expect(pair.requesterFailures, isEmpty);
      expect(pair.targetFailures, isEmpty);
    });

    test('closing the channel drops the TCP connection', () async {
      final closed = Completer<void>();
      final server = await LoopbackServer.start((client) {
        client.listen(
          (_) {},
          onDone: closed.complete,
          onError: (_) {
            if (!closed.isCompleted) closed.complete();
          },
        );
      });
      addTearDown(server.close);
      final pair = MuxPair(handler: EgressTcpHandler());
      final channel = await pair.requester.open({
        'kind': RemoteChannelKind.egressTcp,
        'host': '127.0.0.1',
        'port': server.port,
        'protocol': 'tcp',
        'window': 1 << 20,
      });
      await channel.send(Uint8List.fromList([1, 2, 3]));
      await channel.close();
      await closed.future.timeout(const Duration(seconds: 5));
    });

    test('refused connection: TARGET_UNREACHABLE', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      final pair = MuxPair(handler: EgressTcpHandler());
      await expectLater(
        pair.requester.open({
          'kind': RemoteChannelKind.egressTcp,
          'host': '127.0.0.1',
          'port': port,
          'protocol': 'tcp',
          'window': 1 << 20,
        }),
        _rejects(RemoteErrorCode.targetUnreachable),
      );
    });

    test('a target that stops reading pauses the TCP read (credit)', () async {
      // The destination floods; the requester does not read at first.
      final server = await LoopbackServer.start((client) async {
        for (var i = 0; i < 64; i++) {
          client.add(pattern(128 * 1024, i));
          await client.flush();
        }
        await client.close();
      });
      addTearDown(server.close);
      final pair = MuxPair(handler: EgressTcpHandler());
      final channel = await pair.requester.open({
        'kind': RemoteChannelKind.egressTcp,
        'host': '127.0.0.1',
        'port': server.port,
        'protocol': 'tcp',
        'window': 256 * 1024,
      });
      var total = 0;
      final subscription = channel.data.listen(
        (chunk) => total += chunk.length,
      );
      subscription.pause();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(pair.maxTargetInFlight, lessThanOrEqualTo(256 * 1024));
      expect(total, 0);
      subscription.resume();
      await waitFor(() => total == 64 * 128 * 1024, reason: 'all data');
      expect(pair.maxTargetInFlight, lessThanOrEqualTo(256 * 1024));
      expect(pair.requesterFailures, isEmpty);
      await channel.close();
    });
  });
}
