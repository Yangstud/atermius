import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/channel_mux.dart';
import 'package:aterm_client/remote_access/core/link_frames.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// Two multiplexers joined by an asynchronous in-memory wire that records
/// every frame and counts the DATA bytes in flight per channel.
class _Wire {
  _Wire() {
    requester = ChannelMux(
      isRequester: true,
      send: (type, channel, body) => _deliver(true, type, channel, body),
      failLink: (code) => requesterFailures.add(code),
    );
    target = ChannelMux(
      isRequester: false,
      send: (type, channel, body) => _deliver(false, type, channel, body),
      failLink: (code) => targetFailures.add(code),
    );
  }

  late final ChannelMux requester;
  late final ChannelMux target;
  final requesterFailures = <String>[];
  final targetFailures = <String>[];
  final frames =
      <(bool fromRequester, int type, int channel, Uint8List body)>[];

  /// Unacknowledged DATA bytes from the target, per channel.
  final targetInFlight = <int, int>{};
  int maxTargetInFlight = 0;
  bool paused = false;

  void _deliver(bool fromRequester, int type, int channel, Uint8List body) {
    final copy = Uint8List.fromList(body);
    frames.add((fromRequester, type, channel, copy));
    if (!fromRequester && type == LinkFrameType.data) {
      final value = (targetInFlight[channel] ?? 0) + copy.length;
      targetInFlight[channel] = value;
      if (value > maxTargetInFlight) maxTargetInFlight = value;
    }
    if (fromRequester && type == LinkFrameType.window) {
      final increment = ByteData.sublistView(copy).getUint32(0);
      targetInFlight[channel] = (targetInFlight[channel] ?? 0) - increment;
    }
    scheduleMicrotask(() {
      (fromRequester ? target : requester).handle(type, channel, copy);
    });
  }

  int countOf(int type, {bool? fromRequester}) => frames
      .where(
        (f) => f.$2 == type && (fromRequester == null || f.$1 == fromRequester),
      )
      .length;
}

RemoteChannelAcceptance _accept({
  int window = 65536,
  Future<void> Function(RemoteChannel channel)? run,
}) => RemoteChannelAcceptance(
  info: const {'ok': true},
  window: window,
  run: run ?? (channel) async {},
);

void main() {
  test('OPEN uses odd ids, ACCEPT carries info and the window', () async {
    final wire = _Wire();
    final opened = <Map<String, Object?>>[];
    wire.target.onOpen = (id, payload) async {
      opened.add(payload);
      return _accept();
    };
    final first = await wire.requester.open({'kind': 'egress.tcp'});
    final second = await wire.requester.open({
      'kind': 'egress.tcp',
      'window': 8192,
    });
    expect(first.id, 1);
    expect(second.id, 3);
    expect(first.info['ok'], true);
    expect(opened.first['window'], 1024 * 1024, reason: 'egress default');
    expect(opened.last['window'], 8192);
  });

  test('a target never sends more than the granted window and a paused '
      'reader stops the credit (backpressure)', () async {
    final wire = _Wire();
    const window = 8192;
    late RemoteChannel targetChannel;
    final ready = Completer<void>();
    wire.target.onOpen = (id, payload) async => _accept(window: window);
    wire.target.onAccepted = (channel, acceptance) {
      targetChannel = channel;
      ready.complete();
    };
    final channel = await wire.requester.open({
      'kind': 'attach.terminal',
      'window': window,
    });
    await ready.future;
    final received = <int>[];
    final subscription = channel.data.listen(
      (chunk) => received.add(chunk.length),
    );
    subscription.pause();
    // The target wants to send 64 KiB; only one window may be in flight.
    final sent = targetChannel.send(Uint8List(65536));
    await pump();
    expect(wire.maxTargetInFlight, lessThanOrEqualTo(window));
    expect(received, isEmpty);
    final mux = channel as MuxChannel;
    expect(mux.bufferedBytes, window, reason: 'paused: buffered, no credit');
    var completed = false;
    unawaited(sent.then((_) => completed = true));
    await pump();
    expect(completed, isFalse, reason: 'the sender waits for credit');
    subscription.resume();
    await sent;
    await pump();
    expect(received.fold<int>(0, (a, b) => a + b), 65536);
    expect(wire.maxTargetInFlight, lessThanOrEqualTo(window));
    expect(wire.requesterFailures, isEmpty);
    expect(wire.targetFailures, isEmpty);
    await subscription.cancel();
  });

  test('payloads are split at 32768 bytes', () async {
    final wire = _Wire();
    wire.target.onOpen = (id, payload) async => _accept(window: 1 << 20);
    final channel = await wire.requester.open({
      'kind': 'egress.tcp',
      'window': 1 << 20,
    });
    await channel.send(Uint8List(70000));
    final sizes = [
      for (final f in wire.frames)
        if (f.$1 && f.$2 == LinkFrameType.data) f.$4.length,
    ];
    expect(sizes, [32768, 32768, 70000 - 65536]);
  });

  test('DATA beyond the granted credit resets the channel with '
      'PROTOCOL_ERROR', () async {
    final wire = _Wire();
    wire.target.onOpen = (id, payload) async => _accept(window: 4096);
    final channel = await wire.requester.open({
      'kind': 'egress.tcp',
      'window': 4096,
    });
    // A misbehaving target ignores the credit.
    wire.requester.handle(LinkFrameType.data, channel.id, Uint8List(4096));
    wire.requester.handle(LinkFrameType.data, channel.id, Uint8List(1));
    expect(await channel.done, RemoteErrorCode.protocolError);
    final close = wire.frames.lastWhere(
      (f) => f.$1 && f.$2 == LinkFrameType.close,
    );
    expect(jsonDecode(utf8.decode(close.$4))['code'], 'PROTOCOL_ERROR');
  });

  test('WINDOW frames are batched per quarter window', () async {
    final wire = _Wire();
    late RemoteChannel targetChannel;
    final ready = Completer<void>();
    wire.target.onOpen = (id, payload) async => _accept(window: 65536);
    wire.target.onAccepted = (channel, acceptance) {
      targetChannel = channel;
      ready.complete();
    };
    final channel = await wire.requester.open({
      'kind': 'egress.tcp',
      'window': 65536,
    });
    await ready.future;
    final sub = channel.data.listen((_) {});
    for (var i = 0; i < 64; i++) {
      await targetChannel.send(Uint8List(1024));
    }
    await pump();
    expect(wire.countOf(LinkFrameType.window, fromRequester: true), 4);
    await sub.cancel();
  });

  test('at most 16 channels; ids are never reused; even ids are a '
      'violation', () async {
    final wire = _Wire();
    wire.target.onOpen = (id, payload) async => _accept();
    final channels = <RemoteChannel>[];
    for (var i = 0; i < 16; i++) {
      channels.add(await wire.requester.open({'kind': 'egress.tcp'}));
    }
    expect(
      () => wire.requester.open({'kind': 'egress.tcp'}),
      throwsA(
        isA<RemoteAccessException>().having(
          (e) => e.code,
          'code',
          RemoteErrorCode.channelLimit,
        ),
      ),
    );
    await channels.first.close();
    await pump();
    final next = await wire.requester.open({'kind': 'egress.tcp'});
    expect(next.id, 33);
    wire.target.handle(LinkFrameType.open, 2, encodeJsonBody({'kind': 'x'}));
    expect(wire.targetFailures, ['PROTOCOL_ERROR']);
  });

  test('half close: both CLOSEs end the channel and data received before '
      'the CLOSE stays readable', () async {
    final wire = _Wire();
    late RemoteChannel targetChannel;
    final ready = Completer<void>();
    wire.target.onOpen = (id, payload) async => _accept();
    wire.target.onAccepted = (channel, acceptance) {
      targetChannel = channel;
      ready.complete();
    };
    final channel = await wire.requester.open({'kind': 'egress.tcp'});
    await ready.future;
    await targetChannel.send(Uint8List.fromList([1, 2, 3]));
    await targetChannel.close('eof');
    final bytes = await channel.data.expand((chunk) => chunk).toList();
    expect(bytes, [1, 2, 3]);
    expect(await channel.done, 'eof');
    expect(await targetChannel.done, 'eof');
    expect(wire.countOf(LinkFrameType.close), 2);
  });

  test('REJECT fails the open with its code; a crossing CLOSE is '
      'tolerated once', () async {
    final wire = _Wire();
    wire.target.onOpen = (id, payload) async =>
        throw const RemoteAccessException(RemoteErrorCode.featureOff);
    await expectLater(
      wire.requester.open({'kind': 'spawn.console'}),
      throwsA(
        isA<RemoteAccessException>().having(
          (e) => e.code,
          'code',
          RemoteErrorCode.featureOff,
        ),
      ),
    );
    wire.target.handle(LinkFrameType.close, 1, encodeJsonBody({'code': 'x'}));
    expect(wire.targetFailures, isEmpty);
    wire.target.handle(LinkFrameType.close, 1, encodeJsonBody({'code': 'x'}));
    expect(wire.targetFailures, ['PROTOCOL_ERROR']);
  });

  test('channel CTRL reaches the listener; filters may drop it', () async {
    final wire = _Wire();
    late RemoteChannel targetChannel;
    final ready = Completer<void>();
    wire.target.onOpen = (id, payload) async => _accept();
    wire.target.onAccepted = (channel, acceptance) {
      targetChannel = channel;
      ready.complete();
    };
    wire.target.ctrlFilter = (channel, message) => message['t'] != 'drop';
    final channel = await wire.requester.open({'kind': 'attach.terminal'});
    await ready.future;
    final got = <Map<String, Object?>>[];
    final sub = targetChannel.control.listen(got.add);
    await channel.sendControl({'t': 'drop'});
    await channel.sendControl({'t': 'resize', 'cols': 80});
    await pump();
    expect(got, [
      {'t': 'resize', 'cols': 80},
    ]);
    await sub.cancel();
  });

  test('closeAll ends every channel without frames', () async {
    final wire = _Wire();
    wire.target.onOpen = (id, payload) async => _accept();
    final channel = await wire.requester.open({'kind': 'egress.tcp'});
    final before = wire.frames.length;
    wire.requester.closeAll(RemoteErrorCode.deviceLocked);
    expect(await channel.done, RemoteErrorCode.deviceLocked);
    expect(wire.frames.length, before);
    expect(
      () => wire.requester.open({'kind': 'egress.tcp'}),
      throwsA(isA<RemoteAccessException>()),
    );
  });
}
