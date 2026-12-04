// Requester side of `egress.tcp` (design §7.6, protocol §14.1): the
// SSHSocket over one channel respects credit both ways, keeps order,
// half-closes with CTRL eof and closes with `eof` once both ended.
import 'dart:async';
import 'dart:typed_data';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/egress/remote_egress_socket.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/egress_fakes.dart';

/// Target handler driven by the test.
class _Script implements RemoteChannelHandler {
  _Script(this.run, {this.window = 65536});

  final Future<void> Function(RemoteChannel channel) run;
  final int window;

  @override
  String get kind => RemoteChannelKind.egressTcp;

  @override
  Future<RemoteChannelAcceptance> accept(RemoteInboundOpen open) async =>
      RemoteChannelAcceptance(
        info: const {'address': '10.0.0.5', 'family': 'ipv4'},
        window: window,
        run: run,
      );
}

Future<(RemoteEgressSocket, MuxPair)> _connect(
  _Script handler, {
  int window = 65536,
}) async {
  final pair = MuxPair(handler: handler);
  final channel = await pair.requester.open({
    ...remoteEgressOpen(host: 'db.lan', port: 22, protocol: 'ssh'),
    'window': window,
  });
  return (RemoteEgressSocket(channel), pair);
}

void main() {
  test('OPEN payload follows protocol §14.1', () {
    expect(remoteEgressOpen(host: 'db.lan', port: 22, protocol: 'ssh'), {
      'kind': RemoteChannelKind.egressTcp,
      'host': 'db.lan',
      'port': 22,
      'protocol': 'ssh',
      'window': 1024 * 1024,
    });
  });

  test('connectRemoteEgress opens through the requester', () async {
    final requester = FakeSourceRequester(
      handler: _Script((channel) => channel.done),
    );
    final socket = await connectRemoteEgress(
      requester: requester,
      deviceId: 'dev-a',
      host: 'db.lan',
      port: 2222,
      protocol: 'ssh',
    );
    expect(requester.opens.single.$1, 'dev-a');
    expect(requester.opens.single.$2['port'], 2222);
    expect(socket.info['address'], '10.0.0.5');
    socket.destroy();
    await socket.done;
  });

  test('writes never exceed the credit the target granted', () async {
    final received = <int>[];
    final reading = Completer<void>();
    final (socket, pair) = await _connect(
      _Script((channel) async {
        final subscription = channel.data.listen(received.addAll);
        subscription.pause();
        await reading.future;
        subscription.resume();
        await channel.done;
      }, window: 16384),
    );
    final payload = pattern(300 * 1000, 3);
    for (var offset = 0; offset < payload.length; offset += 7000) {
      socket.sink.add(
        payload.sublist(
          offset,
          offset + 7000 > payload.length ? payload.length : offset + 7000,
        ),
      );
    }
    final flushed = socket.flush();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(pair.requesterInFlight, lessThanOrEqualTo(16384));
    expect(received, isEmpty);
    reading.complete();
    await flushed;
    await waitFor(() => received.length == payload.length, reason: 'all data');
    expect(received, payload);
    expect(pair.maxRequesterInFlight, lessThanOrEqualTo(16384));
    expect(pair.requesterFailures, isEmpty);
    expect(pair.targetFailures, isEmpty);
    socket.destroy();
  });

  test('a paused reader returns no credit to the target', () async {
    final (socket, pair) = await _connect(
      _Script((channel) async {
        for (var i = 0; i < 40; i++) {
          await channel.send(pattern(8192, i));
        }
        await channel.sendControl(const {'t': 'eof'});
        await channel.done;
      }),
      window: 16384,
    );
    final received = <int>[];
    final subscription = socket.stream.listen(received.addAll);
    subscription.pause();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(pair.targetInFlight, lessThanOrEqualTo(16384));
    final before = received.length;
    expect(before, lessThanOrEqualTo(16384));
    final ended = Completer<void>();
    subscription.onDone(ended.complete);
    subscription.resume();
    await ended.future.timeout(const Duration(seconds: 5));
    expect(received.length, 40 * 8192);
    expect(pair.maxTargetInFlight, lessThanOrEqualTo(16384));
    expect(socket.remoteEof, isTrue);
    socket.destroy();
  });

  test('the target eof ends the stream after every byte before it', () async {
    final (socket, pair) = await _connect(
      _Script((channel) async {
        await channel.send(pattern(50000, 1));
        await channel.sendControl(const {'t': 'eof'});
        await channel.done;
      }),
    );
    final received = <int>[];
    await socket.stream.forEach(received.addAll);
    expect(received, pattern(50000, 1));
    await socket.close();
    await socket.done;
    expect(pair.closeCodes.map((c) => c.$2), contains('eof'));
    expect(pair.requesterFailures, isEmpty);
  });

  test('close: pending writes, then eof, then CLOSE eof after the peer '
      'eof', () async {
    final received = <int>[];
    final (socket, pair) = await _connect(
      _Script((channel) async {
        channel.data.listen(received.addAll);
        await channel.control.firstWhere((m) => m['t'] == 'eof');
        await channel.send(Uint8List.fromList([42]));
        await channel.sendControl(const {'t': 'eof'});
        await channel.done;
      }),
    );
    final reply = <int>[];
    final readDone = socket.stream.forEach(reply.addAll);
    socket.sink.add(pattern(40000, 2));
    await socket.close();
    await readDone;
    expect(received, pattern(40000, 2));
    expect(reply, [42]);
    await socket.done;
    final fromRequester = [
      for (final (requester, code) in pair.closeCodes)
        if (requester) code,
    ];
    expect(fromRequester, ['eof']);
    // The eof CTRL went after the data.
    expect(pair.controls.where((c) => c.$1).length, 1);
  });

  test(
    'destroy closes the channel at once; writes after it are dropped',
    () async {
      final (socket, pair) = await _connect(_Script((channel) => channel.done));
      socket.destroy();
      socket.sink.add([1, 2, 3]);
      await socket.done;
      await waitFor(
        () => pair.target.activeCount == 0,
        reason: 'target closed',
      );
      expect(pair.closeCodes.first, (true, 'closed'));
      expect(pair.requesterInFlight, 0);
    },
  );

  test('the target closing completes done and ends the stream', () async {
    final (socket, _) = await _connect(
      _Script((channel) async {
        await channel.send(Uint8List.fromList([5]));
        await channel.close(RemoteErrorCode.targetUnreachable);
      }),
    );
    final received = <int>[];
    await socket.stream.forEach(received.addAll);
    expect(received, [5]);
    await socket.done.timeout(const Duration(seconds: 5));
  });
}
