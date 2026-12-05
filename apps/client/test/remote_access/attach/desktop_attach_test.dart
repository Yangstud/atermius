// Desktop attach (design §7.8, §8.4, §9 "Desktop attach codec"; protocol
// §14.3): the target handler (snapshot then dirty regions, pacing, the
// pending bound, the controller lease, input only from the holder, never
// closing the session), the requester mirror (receiver bounds, acks, input
// while controlling) and the AppController wiring.

import 'dart:async';
import 'dart:io' show ZLibEncoder;
import 'dart:ui' as ui;

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/desktop/desktop_frame_feed.dart';
import 'package:aterm_client/desktop/desktop_session.dart';
import 'package:aterm_client/desktop/direct/connection.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/remote_access/attach/desktop_attach_client.dart';
import 'package:aterm_client/remote_access/attach/desktop_attach_handler.dart';
import 'package:aterm_client/remote_access/attach/desktop_frame_codec.dart';
import 'package:aterm_client/remote_access/attach/remote_pane_state.dart';
import 'package:aterm_client/remote_access/attach/remote_tab_binding.dart';
import 'package:aterm_client/remote_access/attach/session_reporter.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:clock/clock.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import '../../support/l10n_fixture.dart';
import 'support/attach_fakes.dart';

// ------------------------------------------------------------------ fakes

class _Connection implements DirectDesktopConnection {
  final controller = StreamController<DesktopEvent>();
  final sent = <List<Object>>[];
  final pasted = <String>[];
  bool closed = false;
  @override
  Stream<DesktopEvent> get events => controller.stream;
  @override
  void send(List<Object> command) => sent.add(command);
  @override
  void paste(String text) => pasted.add(text);
  @override
  Future<void> close() async {
    closed = true;
    if (!controller.isClosed) await controller.close();
  }

  List<List<Object>> get input =>
      sent.where((c) => c.first != 'disconnect' && c.first != 'size').toList();
}

Uint8List _solid(int w, int h, int b, int g, int r) {
  final out = Uint8List(w * h * 4);
  for (var i = 0; i < out.length; i += 4) {
    out[i] = b;
    out[i + 1] = g;
    out[i + 2] = r;
    out[i + 3] = 255;
  }
  return out;
}

Future<void> _until(
  bool Function() condition, {
  String what = 'condition',
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// A desktop session driven by a (fake) direct engine, as on A.
Future<(DesktopSession, _Connection)> _directSession({
  int w = 64,
  int h = 48,
}) async {
  final connection = _Connection();
  final session = DesktopSession(directConnectionForTesting: (_) => connection);
  await session.connectLocal(
    const HostRecord(
      id: 'v',
      name: 'V',
      address: 'v',
      protocol: HostProtocol.vnc,
    ),
  );
  var consumed = 0;
  connection.controller.add(
    DesktopFrame(w, h, _solid(w, h, 10, 20, 30), onConsumed: () => consumed++),
  );
  await _until(
    () => consumed == 1 && session.state == 'connected',
    what: 'first frame',
  );
  return (session, connection);
}

/// A target session for fake-clock tests: no image decoding, scripted
/// frame updates, recorded input.
class _FakeSession extends DesktopSession {
  _FakeSession(int w, int h) {
    resizeTo(w, h);
    state = 'connected';
  }

  final frames = StreamController<DesktopFrame>.broadcast(sync: true);
  bool engine = true;
  final input = <List<Object>>[];
  final pasted = <String>[];
  int closeCalls = 0;

  void changed() => notifyListeners();

  int get width => display.layer(0).width;
  int get height => display.layer(0).height;

  void resizeTo(int w, int h) {
    display.layer(0)
      ..width = w
      ..height = h;
  }

  /// A dirty region painted on A.
  void region(int x, int y, int w, int h, {int fill = 0}) => frames.add(
    DesktopFrame(
      width,
      height,
      Uint8List(w * h * 4)..fillRange(0, w * h * 4, fill),
      x: x,
      y: y,
      regionWidth: w,
      regionHeight: h,
    ),
  );

  @override
  Stream<DesktopFrame> get frameUpdates => frames.stream;

  @override
  bool get directEngineActive => engine && state != 'disconnected';

  @override
  void send(List<Object> values) {
    if (values.first != 'disconnect') input.add(values);
  }

  @override
  void paste(String text, {bool automatic = false}) => pasted.add(text);

  @override
  Future<void> close() {
    closeCalls++;
    return super.close();
  }
}

class _Desktop implements RemoteAttachableDesktop {
  _Desktop(this.sessionId, this.session);
  @override
  final String sessionId;
  @override
  final DesktopSession session;
  @override
  RemoteSessionProtocol get protocol => RemoteSessionProtocol.vnc;
  @override
  bool visible = false;
  bool tabAttachable = true;

  @override
  bool get attachable => tabAttachable && session.directEngineActive;
}

class _Host extends ChangeNotifier implements RemoteDesktopAttachHost {
  final desktops = <String, _Desktop>{};

  _Desktop add(_Desktop desktop) {
    desktops[desktop.sessionId] = desktop;
    notifyListeners();
    return desktop;
  }

  void remove(String id) {
    desktops.remove(id);
    notifyListeners();
  }

  void changed() => notifyListeners();

  @override
  RemoteAttachableDesktop? desktop(String sessionId) => desktops[sessionId];
}

/// A target end that notes when each frame end went out and can answer it
/// with an ack after [ackAfter] (null: never).
class _TargetChannel extends TestChannel {
  _TargetChannel(Map<String, Object?> open)
    : super(kind: RemoteChannelKind.attachDesktop, info: open);

  Duration? ackAfter;
  final frameEnds = <(int, DateTime)>[];
  int acked = 0;

  @override
  Future<void> send(Uint8List bytes) {
    if (bytes.length == DesktopAttachCodec.frameEndBytes &&
        bytes[0] == DesktopAttachCodec.recordFrameEnd) {
      final frame = ByteData.sublistView(bytes).getUint32(1);
      frameEnds.add((frame, clock.now()));
      final delay = ackAfter;
      if (delay != null) {
        Timer(delay, () {
          if (isClosed) return;
          acked = frame;
          receiveControl({'t': 'ack', 'frame': frame});
        });
      }
    }
    return super.send(bytes);
  }

  List<DesktopRecord> get records => [
    for (final item in sent)
      if (item is Uint8List) decodeDesktopRecord(item),
  ];

  List<DesktopRectFragment> rectsOf(int frame) => [
    for (final record in records)
      if (record is DesktopRectFragment &&
          record.frame == frame &&
          record.offset == 0)
        record,
  ];

  List<Map<String, Object?>> controls(String type) =>
      sentControls.where((m) => m['t'] == type).toList();
}

Map<String, Object?> _open(
  String sessionId, {
  String mode = 'view',
  int maxFps = 8,
  List<String> encodings = const ['raw'],
}) => {
  'kind': RemoteChannelKind.attachDesktop,
  'session_id': sessionId,
  'mode': mode,
  'max_fps': maxFps,
  'encodings': encodings,
  'window': 4 * 1024 * 1024,
};

T _now<T>(FakeAsync async, Future<T> future) {
  late T value;
  Object? error;
  var done = false;
  future.then(
    (v) {
      value = v;
      done = true;
    },
    onError: (Object e) {
      error = e;
      done = true;
    },
  );
  async.flushMicrotasks();
  if (!done) fail('future still pending');
  if (error != null) throw error!;
  return value;
}

Matcher _code(String code) =>
    throwsA(isA<RemoteAccessException>().having((e) => e.code, 'code', code));

/// Target-side fixture under a fake clock.
class _Target {
  _Target({int w = 64, int h = 48, int maxPendingBytes = 8 * 1024 * 1024})
    : session = _FakeSession(w, h) {
    attachments = RemoteDesktopAttachments(
      host: host,
      maxPendingBytes: maxPendingBytes,
      snapshotter: (s) async => DesktopFrameSnapshot(
        s.display.layer(0).width,
        s.display.layer(0).height,
        Uint8List(s.display.layer(0).width * s.display.layer(0).height * 4),
      ),
      deflate: (pixels) async => deflateDesktopPixelsSync(pixels),
    );
    handler = DesktopAttachHandler(attachments);
    desktop = host.add(_Desktop('tab-1', session));
  }

  final host = _Host();
  final _FakeSession session;
  late final _Desktop desktop;
  late final RemoteDesktopAttachments attachments;
  late final DesktopAttachHandler handler;

  _TargetChannel attach(
    FakeAsync async, {
    String requester = 'dev-b',
    String mode = 'view',
    int maxFps = 8,
    List<String> encodings = const ['raw'],
    RemoteRequesterTier tier = RemoteRequesterTier.strong,
    Duration? ackAfter = Duration.zero,
  }) {
    final open = _open(
      'tab-1',
      mode: mode,
      maxFps: maxFps,
      encodings: encodings,
    );
    final acceptance = _now(
      async,
      handler.accept(inboundOpen(open, requester: requester, tier: tier)),
    );
    final channel = _TargetChannel({...open, ...acceptance.info})
      ..ackAfter = ackAfter;
    unawaited(acceptance.run(channel));
    async.flushMicrotasks();
    return channel;
  }

  void dispose() {
    attachments.dispose();
    session.dispose();
  }
}

// ------------------------------------------------------------------ tests

void main() {
  useAppLocaleFixture('en');
  TestWidgetsFlutterBinding.ensureInitialized();

  group('target handler', () {
    test('OPEN checks: kind, params, tier, session, attachable', () async {
      fakeAsync((async) {
        final t = _Target();
        Future<RemoteChannelAcceptance> accept(
          Map<String, Object?> params, {
          RemoteRequesterTier tier = RemoteRequesterTier.strong,
          bool serverTerminated = false,
        }) => t.handler.accept(
          inboundOpen(params, tier: tier, serverTerminated: serverTerminated),
        );

        expect(t.handler.kind, RemoteChannelKind.attachDesktop);
        expect(
          () => _now(async, accept(_open('tab-1'), serverTerminated: true)),
          _code(RemoteErrorCode.unsupportedKind),
        );
        for (final bad in <Map<String, Object?>>[
          {..._open('tab-1'), 'session_id': 7},
          {..._open('tab-1'), 'session_id': ''},
          {..._open('tab-1'), 'mode': 'admin'},
          {..._open('tab-1'), 'max_fps': 0},
          {..._open('tab-1'), 'max_fps': 16},
          {..._open('tab-1'), 'max_fps': '8'},
          {..._open('tab-1'), 'encodings': <String>[]},
          {..._open('tab-1'), 'encodings': 'deflate'},
          {
            ..._open('tab-1'),
            'encodings': ['tight'],
          },
        ]) {
          expect(
            () => _now(async, accept(bad)),
            _code(RemoteErrorCode.protocolError),
            reason: '$bad',
          );
        }
        // A Web (limited) grant is view-only.
        expect(
          () => _now(
            async,
            accept(
              _open('tab-1', mode: 'control'),
              tier: RemoteRequesterTier.limited,
            ),
          ),
          _code(RemoteErrorCode.featureOff),
        );
        expect(
          () => _now(async, accept(_open('nope'))),
          _code(RemoteErrorCode.sessionNotFound),
        );
        // A guacd/gateway path (no direct engine): no frame stream.
        t.session.engine = false;
        expect(
          () => _now(async, accept(_open('tab-1'))),
          _code(RemoteErrorCode.sessionNotAttachable),
        );
        t.session.engine = true;
        t.desktop.tabAttachable = false;
        expect(
          () => _now(async, accept(_open('tab-1'))),
          _code(RemoteErrorCode.sessionNotAttachable),
        );
        t.desktop.tabAttachable = true;
        final ok = _now(async, accept(_open('tab-1', maxFps: 15)));
        expect(ok.info, {
          'width': 64,
          'height': 48,
          'encoding': 'raw',
          'controller': 'none',
          'protocol': 'vnc',
        });
        final deflate = _now(
          async,
          accept(_open('tab-1', encodings: ['deflate', 'raw'])),
        );
        expect(deflate.info['encoding'], 'deflate');
        t.dispose();
        async.flushTimers();
      });
    });

    test('a gateway (guacd) session is never attachable', () async {
      final gateway = DesktopSession()..state = 'connected';
      expect(gateway.directEngineActive, isFalse);
      final host = _Host()..add(_Desktop('g', gateway));
      final attachments = RemoteDesktopAttachments(host: host);
      await expectLater(
        DesktopAttachHandler(attachments).accept(inboundOpen(_open('g'))),
        _code(RemoteErrorCode.sessionNotAttachable),
      );
      attachments.dispose();
      gateway.dispose();
    });

    test('snapshot first, then dirty regions; never more than max_fps or '
        '2 unacknowledged frames', () {
      fakeAsync((async) {
        final t = _Target(w: 32, h: 16);
        final channel = t.attach(async, maxFps: 5);
        // Repaints every 10 ms for 3 s.
        final painter = Timer.periodic(
          const Duration(milliseconds: 10),
          (_) => t.session.region(1, 2, 3, 4),
        );
        async.elapse(const Duration(seconds: 3));
        painter.cancel();

        final first = channel.rectsOf(1).single;
        expect(first.format, DesktopAttachCodec.formatRgba);
        expect((first.x, first.y, first.width, first.height), (0, 0, 32, 16));
        final second = channel.rectsOf(2);
        expect(second, isNotEmpty);
        expect(
          second.every((r) => r.format == DesktopAttachCodec.formatBgra),
          isTrue,
        );
        expect(second.first.x, 1);

        final ends = channel.frameEnds;
        expect(ends.length, inInclusiveRange(12, 16));
        for (var i = 1; i < ends.length; i++) {
          expect(
            ends[i].$2.difference(ends[i - 1].$2),
            greaterThanOrEqualTo(const Duration(milliseconds: 200)),
          );
        }
        t.dispose();
        async.flushTimers();
      });
    });

    test('without acks at most 2 frames are in flight', () {
      fakeAsync((async) {
        final t = _Target(w: 32, h: 16);
        final channel = t.attach(async, maxFps: 15, ackAfter: null);
        final painter = Timer.periodic(
          const Duration(milliseconds: 10),
          (_) => t.session.region(0, 0, 2, 2),
        );
        async.elapse(const Duration(seconds: 2));
        expect(channel.frameEnds.map((e) => e.$1), [1, 2]);
        expect(
          t.attachments.viewerStateForTesting('tab-1', 'dev-b')!.outstanding,
          2,
        );
        // Slow acks: still never more than 2 outstanding.
        channel.ackAfter = const Duration(milliseconds: 700);
        channel.receiveControl({'t': 'ack', 'frame': 2});
        var maxOutstanding = 0;
        for (var i = 0; i < 300; i++) {
          async.elapse(const Duration(milliseconds: 10));
          final state = t.attachments.viewerStateForTesting('tab-1', 'dev-b')!;
          if (state.outstanding > maxOutstanding) {
            maxOutstanding = state.outstanding;
          }
        }
        painter.cancel();
        expect(maxOutstanding, 2);
        expect(channel.frameEnds.length, greaterThan(4));
        // An ack for a frame never sent is a protocol violation.
        channel.receiveControl({'t': 'ack', 'frame': 9999});
        async.flushMicrotasks();
        expect(channel.closeReason, RemoteErrorCode.protocolError);
        t.dispose();
        async.flushTimers();
      });
    });

    test('regions over 8 MiB while waiting collapse into one snapshot', () {
      fakeAsync((async) {
        // 2048 x 2048: a 16 MiB desktop, so the 8 MiB bound applies.
        final t = _Target(w: 2048, h: 2048);
        final channel = t.attach(
          async,
          encodings: const ['deflate', 'raw'],
          ackAfter: null,
        );
        async.elapse(const Duration(milliseconds: 1));
        expect(channel.frameEnds.map((e) => e.$1), [1]);
        t.session.region(0, 0, 4, 4);
        async.elapse(const Duration(milliseconds: 200));
        expect(channel.frameEnds.map((e) => e.$1), [1, 2]);

        // Two frames in flight: regions wait. 8 x 1 MiB fit.
        for (var i = 0; i < 8; i++) {
          t.session.region(i * 128, 0, 512, 512, fill: i + 1);
        }
        var state = t.attachments.viewerStateForTesting('tab-1', 'dev-b')!;
        expect(state.pendingBytes, 8 * 1024 * 1024);
        expect(state.pendingRegions, 8);
        expect(state.snapshotDue, isFalse);
        // One more byte region than the bound: the list is dropped.
        t.session.region(0, 600, 512, 512);
        state = t.attachments.viewerStateForTesting('tab-1', 'dev-b')!;
        expect(state.pendingBytes, 0);
        expect(state.pendingRegions, 0);
        expect(state.snapshotDue, isTrue);
        // Later regions are covered by the snapshot.
        t.session.region(0, 0, 8, 8);
        expect(
          t.attachments.viewerStateForTesting('tab-1', 'dev-b')!.pendingBytes,
          0,
        );

        channel.receiveControl({'t': 'ack', 'frame': 2});
        async.elapse(const Duration(milliseconds: 300));
        expect(channel.frameEnds.map((e) => e.$1), [1, 2, 3]);
        final third = channel.rectsOf(3);
        expect(third, hasLength(1));
        expect(third.single.format, DesktopAttachCodec.formatRgba);
        expect(
          (
            third.single.x,
            third.single.y,
            third.single.width,
            third.single.height,
          ),
          (0, 0, 2048, 2048),
        );
        t.dispose();
        async.flushTimers();
      });
    });

    test('a size change: CTRL size only with nothing in flight, then a '
        'snapshot of the new size', () {
      fakeAsync((async) {
        final t = _Target(w: 32, h: 16);
        final channel = t.attach(async, ackAfter: null);
        t.session.region(0, 0, 2, 2);
        async.elapse(const Duration(milliseconds: 200));
        expect(channel.frameEnds, hasLength(2));
        t.session.resizeTo(40, 20);
        t.session.region(0, 0, 40, 20);
        async.elapse(const Duration(seconds: 1));
        expect(channel.controls('size'), isEmpty);
        channel.receiveControl({'t': 'ack', 'frame': 1});
        async.elapse(const Duration(seconds: 1));
        expect(channel.controls('size'), isEmpty);
        channel.receiveControl({'t': 'ack', 'frame': 2});
        async.elapse(const Duration(milliseconds: 300));
        expect(channel.controls('size'), [
          {'t': 'size', 'width': 40, 'height': 20},
        ]);
        final sizeAt = channel.sent.indexWhere(
          (m) => m is Map && m['t'] == 'size',
        );
        final snapshotAt = channel.sent.indexWhere(
          (m) => m is Uint8List && decodeDesktopRecord(m).frame == 3,
        );
        expect(sizeAt, lessThan(snapshotAt));
        final end = channel.records.whereType<DesktopFrameEnd>().last;
        expect((end.frame, end.width, end.height), (3, 40, 20));
        expect(channel.rectsOf(3).single.format, DesktopAttachCodec.formatRgba);
        t.dispose();
        async.flushTimers();
      });
    });

    test('refresh sends a full snapshot', () {
      fakeAsync((async) {
        final t = _Target(w: 32, h: 16);
        final channel = t.attach(async);
        async.elapse(const Duration(milliseconds: 200));
        channel.receiveControl({'t': 'refresh'});
        async.elapse(const Duration(milliseconds: 200));
        expect(channel.rectsOf(2).single.format, DesktopAttachCodec.formatRgba);
        t.dispose();
        async.flushTimers();
      });
    });

    test('view-only input is dropped and answered at most once a second', () {
      fakeAsync((async) {
        final t = _Target();
        final channel = t.attach(async);
        expect(channel.info['controller'], 'none');
        channel
          ..receiveControl({'t': 'key', 'keysym': 0x61, 'down': true})
          ..receiveControl({'t': 'mouse', 'x': 1, 'y': 1, 'buttons': 1})
          ..receiveControl({'t': 'wheel', 'x': 1, 'y': 1, 'dx': 0, 'dy': 120})
          ..receiveControl({'t': 'paste', 'text': 'rm -rf /'});
        async.flushMicrotasks();
        expect(t.session.input, isEmpty);
        expect(t.session.pasted, isEmpty);
        expect(channel.controls('control'), [
          {
            't': 'control',
            'state': 'denied',
            'holder': 'none',
            'code': RemoteErrorCode.controlBusy,
          },
        ]);
        async.elapse(const Duration(seconds: 1));
        channel.receiveControl({'t': 'key', 'keysym': 0x61, 'down': false});
        async.flushMicrotasks();
        expect(channel.controls('control'), hasLength(2));
        expect(t.session.input, isEmpty);
        expect(channel.isClosed, isFalse);
        t.dispose();
        async.flushTimers();
      });
    });

    test('the holder\'s input is validated and relayed; violations close', () {
      fakeAsync((async) {
        final t = _Target();
        final channel = t.attach(async, mode: 'control');
        expect(channel.info['controller'], 'you');
        channel
          ..receiveControl({'t': 'key', 'keysym': 0xffe3, 'down': true})
          ..receiveControl({'t': 'mouse', 'x': 10, 'y': 12, 'buttons': 1})
          ..receiveControl({
            't': 'wheel',
            'x': 10,
            'y': 12,
            'dx': 0,
            'dy': -120,
          })
          ..receiveControl({'t': 'paste', 'text': 'hello'});
        async.flushMicrotasks();
        expect(t.session.input, [
          ['key', 0xffe3, 1],
          ['mouse', 10, 12, 1],
          ['wheel', 10, 12, 0, -120],
        ]);
        expect(t.session.pasted, ['hello']);
        // Out of the desktop: PROTOCOL_ERROR, and held input is released.
        channel.receiveControl({'t': 'mouse', 'x': 65, 'y': 0, 'buttons': 0});
        async.flushMicrotasks();
        expect(channel.closeReason, RemoteErrorCode.protocolError);
        expect(t.session.input.skip(3), [
          ['key', 0xffe3, 0],
          ['mouse', 10, 12, 0],
        ]);
        expect(t.session.closeCalls, 0);
        expect(t.attachments.remoteController('tab-1'), isFalse);

        for (final bad in <Map<String, Object?>>[
          {'t': 'key', 'keysym': 0x61, 'down': 1},
          {'t': 'key', 'keysym': -1, 'down': true},
          {'t': 'paste', 'text': 'x' * (64 * 1024 + 1)},
          {'t': 'paste', 'text': 5},
          {'t': 'ack', 'frame': 'one'},
        ]) {
          final c = t.attach(async, mode: 'control');
          c.receiveControl(bad);
          async.flushMicrotasks();
          expect(c.closeReason, RemoteErrorCode.protocolError, reason: '$bad');
        }
        // DATA from the requester is a violation too.
        final c = t.attach(async, mode: 'control');
        c.receive([1, 2, 3]);
        async.flushMicrotasks();
        expect(c.closeReason, RemoteErrorCode.protocolError);
        t.dispose();
        async.flushTimers();
      });
    });

    test('one controller: busy, explicit takeover, revoked, released', () {
      fakeAsync((async) {
        final t = _Target();
        final b = t.attach(async, requester: 'dev-b', mode: 'control');
        b.receiveControl({'t': 'key', 'keysym': 0x61, 'down': true});
        async.flushMicrotasks();
        final c = t.attach(async, requester: 'dev-c', mode: 'control');
        expect(c.info['controller'], 'other');
        expect(t.attachments.viewerCount('tab-1'), 2);
        expect(t.attachments.remoteController('tab-1'), isTrue);

        c.receiveControl({
          't': 'control',
          'action': 'request',
          'takeover': false,
        });
        async.flushMicrotasks();
        expect(c.controls('control').last, {
          't': 'control',
          'state': 'denied',
          'holder': 'other',
          'code': RemoteErrorCode.controlBusy,
        });
        c.receiveControl({
          't': 'control',
          'action': 'request',
          'takeover': true,
        });
        async.flushMicrotasks();
        expect(c.controls('control').last, {
          't': 'control',
          'state': 'granted',
          'holder': 'you',
        });
        expect(b.controls('control').last, {
          't': 'control',
          'state': 'revoked',
          'holder': 'other',
        });
        // B's held key is released for everyone; B is view-only now.
        expect(t.session.input, [
          ['key', 0x61, 1],
          ['key', 0x61, 0],
        ]);
        b.receiveControl({'t': 'key', 'keysym': 0x62, 'down': true});
        c.receiveControl({'t': 'key', 'keysym': 0x63, 'down': true});
        async.flushMicrotasks();
        expect(t.session.input.last, ['key', 0x63, 1]);
        expect(t.session.input, hasLength(3));

        c.receiveControl({'t': 'control', 'action': 'release'});
        async.flushMicrotasks();
        expect(t.attachments.remoteController('tab-1'), isFalse);
        expect(t.session.input.last, ['key', 0x63, 0]);
        expect(b.controls('control').last['holder'], 'none');
        t.dispose();
        async.flushTimers();
      });
    });

    test('Web (limited) viewers never get control', () {
      fakeAsync((async) {
        final t = _Target();
        final web = t.attach(async, tier: RemoteRequesterTier.limited);
        web.receiveControl({
          't': 'control',
          'action': 'request',
          'takeover': true,
        });
        async.flushMicrotasks();
        expect(
          web.controls('control').last['code'],
          RemoteErrorCode.featureOff,
        );
        expect(t.attachments.remoteController('tab-1'), isFalse);
        t.dispose();
        async.flushTimers();
      });
    });

    test('the clipboard goes to the holder only', () {
      fakeAsync((async) {
        final t = _Target();
        final holder = t.attach(async, requester: 'dev-b', mode: 'control');
        final viewer = t.attach(async, requester: 'dev-c');
        t.session.display.clipboard = 'secret';
        t.session.changed();
        async.flushMicrotasks();
        expect(holder.controls('clipboard'), [
          {'t': 'clipboard', 'text': 'secret'},
        ]);
        expect(viewer.controls('clipboard'), isEmpty);
        t.dispose();
        async.flushTimers();
      });
    });

    test('limits: 4 viewers; the same device replaces its older channel', () {
      fakeAsync((async) {
        final t = _Target();
        final first = t.attach(async, requester: 'dev-1');
        for (final device in ['dev-2', 'dev-3', 'dev-4']) {
          t.attach(async, requester: device);
        }
        expect(
          () => t.attach(async, requester: 'dev-5'),
          _code(RemoteErrorCode.channelLimit),
        );
        final again = t.attach(async, requester: 'dev-1');
        async.flushMicrotasks();
        expect(first.closeReason, 'replaced');
        expect(again.isClosed, isFalse);
        expect(t.attachments.viewerCount('tab-1'), 4);
        t.dispose();
        async.flushTimers();
      });
    });

    test('detach, link loss and dispose never close the session', () {
      fakeAsync((async) {
        final t = _Target();
        final b = t.attach(async, mode: 'control');
        b.receiveControl({'t': 'mouse', 'x': 3, 'y': 3, 'buttons': 4});
        async.flushMicrotasks();
        b.close('detached');
        async.flushMicrotasks();
        expect(t.attachments.viewerCount('tab-1'), 0);
        expect(t.session.input.last, ['mouse', 3, 3, 0]);
        final c = t.attach(async);
        c.drop();
        async.flushMicrotasks();
        t.attach(async);
        t.attachments.dispose();
        async.flushTimers();
        expect(t.session.closeCalls, 0);
        expect(t.session.state, 'connected');
        t.session.dispose();
      });
    });

    test('the session ending on A ends the viewers with `ended`', () {
      fakeAsync((async) {
        final t = _Target();
        final b = t.attach(async);
        t.session.state = 'disconnected';
        t.session.changed();
        async.flushMicrotasks();
        expect(b.controls('ended'), hasLength(1));
        expect(b.closeReason, 'ended');
        // The tab going away ends them too.
        final t2 = _Target();
        final c = t2.attach(async);
        t2.host.remove('tab-1');
        async.flushMicrotasks();
        expect(c.closeReason, 'ended');
        t.dispose();
        t2.dispose();
        async.flushTimers();
      });
    });

    test('a channel whose run never starts is dropped after 30 s', () {
      fakeAsync((async) {
        final t = _Target();
        _now(async, t.handler.accept(inboundOpen(_open('tab-1'))));
        expect(t.attachments.viewerCount('tab-1'), 1);
        async.elapse(const Duration(seconds: 31));
        expect(t.attachments.viewerCount('tab-1'), 0);
        t.dispose();
        async.flushTimers();
      });
    });
  });

  group('requester mirror', () {
    late DesktopSession session;
    late _Connection connection;
    late _Host host;
    late RemoteDesktopAttachments attachments;
    final targets = <TestChannel>[];

    setUp(() async {
      (session, connection) = await _directSession();
      host = _Host()..add(_Desktop('tab-1', session));
      attachments = RemoteDesktopAttachments(host: host);
      targets.clear();
    });

    tearDown(() async {
      attachments.dispose();
      await session.close();
      session.dispose();
    });

    Future<RemoteMirroredDesktop> attach({
      bool control = false,
      String requester = 'dev-b',
    }) async {
      final channel = await loopOpen(
        DesktopAttachHandler(attachments),
        remoteDesktopAttachOpen(sessionId: 'tab-1', control: control),
        requester: requester,
        onTarget: targets.add,
      );
      return RemoteMirroredDesktop.attach(channel);
    }

    Future<Uint8List> pixels(DesktopSession s) async =>
        (await takeDesktopSnapshot(s))!.rgba;

    test(
      'shows the snapshot, then live regions; acks keep it flowing',
      () async {
        final mirror = await attach();
        await _until(() => mirror.state == 'connected', what: 'snapshot');
        expect(mirror.display.size, const ui.Size(64, 48));
        expect((await pixels(mirror)).sublist(0, 4), [30, 20, 10, 255]);
        expect(mirror.followsWindowSize, isFalse);
        expect(mirror.protocolName, 'vnc');

        final updates = <DesktopFrame>[];
        final sub = mirror.frameUpdates.listen(updates.add);
        for (var i = 0; i < 5; i++) {
          var consumed = false;
          connection.controller.add(
            DesktopFrame(
              64,
              48,
              _solid(4, 4, 1, 2, 3 + i),
              x: 8 + i,
              y: 8,
              regionWidth: 4,
              regionHeight: 4,
              onConsumed: () => consumed = true,
            ),
          );
          await _until(() => consumed, what: 'paint on A');
        }
        await _until(
          () => updates.any((u) => u.x == 12),
          what: 'last region on the mirror',
        );
        final rgba = await pixels(mirror);
        const at = (8 * 64 + 12) * 4;
        expect(rgba.sublist(at, at + 4), [7, 2, 1, 255]);
        await _until(
          () =>
              attachments
                  .viewerStateForTesting('tab-1', 'dev-b')!
                  .outstanding ==
              0,
          what: 'acks',
        );
        await sub.cancel();
        await mirror.close();
        mirror.dispose();
      },
    );

    test('input only while holding control; detach leaves A running', () async {
      final viewer = await attach();
      await _until(() => viewer.state == 'connected', what: 'viewer');
      viewer.send(['key', 0x61, 1]);
      expect(() => viewer.paste('nope'), throwsFormatException);
      await pumpEventQueue();
      expect(connection.input, isEmpty);

      final controller = await attach(control: true, requester: 'dev-c');
      await _until(() => controller.state == 'connected', what: 'controller');
      expect(controller.control.value.holding, isTrue);
      controller.send(['key', 0x61, 1]);
      controller.send(['mouse', 5, 6, 1]);
      controller.send(['wheel', 5, 6, 0, 120]);
      // The target's view owns the size: never sent.
      controller.send(['size', 800, 600]);
      controller.paste('hi');
      await _until(() => connection.pasted.isNotEmpty, what: 'paste');
      expect(connection.input, [
        ['key', 0x61, 1],
        ['mouse', 5, 6, 1],
        ['wheel', 5, 6, 0, 120],
      ]);
      expect(connection.pasted, ['hi']);
      await _until(
        () => viewer.control.value.holder == 'other',
        what: 'holder update',
      );

      // The viewer takes over after confirming; the controller is revoked.
      await expectLater(
        viewer.requestControl(),
        _code(RemoteErrorCode.controlBusy),
      );
      await viewer.requestControl(takeover: true);
      expect(viewer.control.value.holding, isTrue);
      await _until(() => !controller.control.value.holding, what: 'revoked');
      // Keys and buttons the controller held are released on A.
      expect(connection.input.skip(3), [
        ['key', 0x61, 0],
        ['mouse', 5, 6, 0],
      ]);

      // Detaching closes only the channels.
      await controller.close();
      await viewer.close();
      expect(viewer.closeReason, 'detached');
      await _until(
        () => attachments.viewerCount('tab-1') == 0,
        what: 'viewers gone',
      );
      expect(session.state, 'connected');
      expect(connection.closed, isFalse);
      controller.dispose();
      viewer.dispose();
    });

    test('the session ending on A ends the mirror with its reason', () async {
      final channel = await loopOpen(
        DesktopAttachHandler(attachments),
        remoteDesktopAttachOpen(sessionId: 'tab-1', control: false),
        onTarget: targets.add,
      );
      final mirror = RemoteMirroredDesktop.attach(
        channel,
        describeClose: (reason) => 'closed: $reason',
      );
      await _until(() => mirror.state == 'connected', what: 'snapshot');
      connection.controller.addError(StateError('gone'));
      await _until(() => mirror.state == 'disconnected', what: 'ended');
      expect(mirror.endedReceived, isTrue);
      expect(mirror.closeReason, 'ended');
      expect(mirror.error, 'closed: ended');
      mirror.dispose();
    });

    group('receiver bounds close with PROTOCOL_ERROR', () {
      TestChannel channel({
        Object? width = 64,
        Object? height = 48,
        String encoding = 'raw',
      }) => TestChannel(
        kind: RemoteChannelKind.attachDesktop,
        info: {
          'width': width,
          'height': height,
          'encoding': encoding,
          'controller': 'none',
          'protocol': 'rdp',
          'window': 4096,
        },
      );

      test('an ACCEPT larger than 8192', () {
        for (final (w, h) in [(8193, 10), (10, 8193), (8192, 8192), (0, 1)]) {
          final c = channel(width: w, height: h);
          expect(
            () => RemoteMirroredDesktop.attach(c),
            _code(RemoteErrorCode.protocolError),
          );
          expect(c.closeReason, RemoteErrorCode.protocolError);
        }
        final c = channel(encoding: 'tight');
        expect(
          () => RemoteMirroredDesktop.attach(c),
          _code(RemoteErrorCode.protocolError),
        );
      });

      Future<void> expectClosed(
        TestChannel c,
        RemoteMirroredDesktop mirror,
      ) async {
        await _until(() => c.isClosed, what: 'close');
        expect(c.closeReason, RemoteErrorCode.protocolError);
        expect(mirror.state, 'disconnected');
        expect(mirror.closeReason, RemoteErrorCode.protocolError);
        mirror.dispose();
      }

      test('a frame larger than the ACCEPT size (no CTRL size)', () async {
        final c = channel();
        final mirror = RemoteMirroredDesktop.attach(c);
        c.receive(encodeDesktopFrameEnd(1, 65, 48));
        await expectClosed(c, mirror);
      });

      test('a rect outside the frame', () async {
        final c = channel();
        final mirror = RemoteMirroredDesktop.attach(c);
        c.receive(
          encodeDesktopRectFragment(
            frame: 1,
            rect: 0,
            x: 60,
            y: 0,
            width: 8,
            height: 1,
            encoding: 0,
            format: 0,
            totalLength: 32,
            offset: 0,
            bytes: Uint8List(32),
          ),
        );
        await expectClosed(c, mirror);
      });

      test('a zlib bomb', () async {
        final c = channel(encoding: 'deflate');
        final mirror = RemoteMirroredDesktop.attach(c);
        // 8 MiB of zeros in ~8 KiB, announced as a 64 x 48 rect (12 KiB).
        final bomb = Uint8List.fromList(
          ZLibEncoder(level: 9).convert(Uint8List(8 * 1024 * 1024)),
        );
        expect(bomb.length, lessThan(64 * 48 * 4 + 1024));
        for (final record in desktopRectRecords(
          frame: 1,
          rect: 0,
          x: 0,
          y: 0,
          width: 64,
          height: 48,
          encoding: DesktopAttachCodec.encodingDeflate,
          format: DesktopAttachCodec.formatBgra,
          payload: bomb,
        )) {
          if (c.isClosed) break;
          c.receive(record);
        }
        await expectClosed(c, mirror);
      });

      test('an offset beyond total_len', () async {
        final c = channel();
        final mirror = RemoteMirroredDesktop.attach(c);
        c.receive(
          encodeDesktopRectFragment(
            frame: 1,
            rect: 0,
            x: 0,
            y: 0,
            width: 4,
            height: 4,
            encoding: 0,
            format: 0,
            totalLength: 64,
            offset: 0xfffffff0,
            bytes: Uint8List(32),
          ),
        );
        await expectClosed(c, mirror);
      });

      test('a CTRL size beyond 8192', () async {
        final c = channel();
        final mirror = RemoteMirroredDesktop.attach(c);
        c.receiveControl({'t': 'size', 'width': 9000, 'height': 10});
        await expectClosed(c, mirror);
      });
    });

    test('a CTRL size that arrives after the first record of its snapshot '
        'is waited for once', () async {
      final c = TestChannel(
        kind: RemoteChannelKind.attachDesktop,
        info: const {
          'width': 64,
          'height': 48,
          'encoding': 'raw',
          'controller': 'none',
          'protocol': 'vnc',
        },
      );
      final mirror = RemoteMirroredDesktop.attach(c);
      final rgba = Uint8List(80 * 60 * 4)..fillRange(0, 80 * 60 * 4, 0x7f);
      final records = desktopRectRecords(
        frame: 1,
        rect: 0,
        x: 0,
        y: 0,
        width: 80,
        height: 60,
        encoding: DesktopAttachCodec.encodingRaw,
        format: DesktopAttachCodec.formatRgba,
        payload: rgba,
      ).toList();
      // The mux hands CTRL over a microtask later than DATA.
      c.receive(records.first);
      scheduleMicrotask(
        () => c.receiveControl({'t': 'size', 'width': 80, 'height': 60}),
      );
      for (final record in records.skip(1)) {
        c.receive(record);
      }
      c.receive(encodeDesktopFrameEnd(1, 80, 60));
      await _until(() => mirror.state == 'connected', what: 'painted');
      expect(mirror.display.size, const ui.Size(80, 60));
      expect(c.sentControls, contains(equals({'t': 'ack', 'frame': 1})));
      expect(c.isClosed, isFalse);
      await mirror.close();
      mirror.dispose();
    });
  });

  group('AppController', () {
    const vault = VaultDescriptor(
      id: 'vault-attach',
      role: 'owner',
      activeKeyEpoch: 'epoch',
      membershipVersion: 'membership',
    );
    const vnc = HostRecord(
      id: 'desk',
      name: 'Desk',
      address: 'desk.example',
      protocol: HostProtocol.vnc,
    );
    late SodiumSumo sodium;
    late AppController a, c;
    late ClientDatabase aDb, cDb;
    late List<_Connection> connections;

    setUpAll(() async {
      sodium = await SodiumSumoInit.init();
    });

    setUp(() {
      RemoteTerminalPanes.instance.reset();
      connections = [];
      aDb = ClientDatabase.forTesting(NativeDatabase.memory());
      cDb = ClientDatabase.forTesting(NativeDatabase.memory());
      final identity = DeviceIdentity.create(sodium);
      a =
          AppController(
              sodium: sodium,
              database: aDb,
              secureStore: ClientSecureStore(),
              desktopConnectionForTesting: (host) {
                final connection = _Connection();
                connections.add(connection);
                return connection;
              },
            )
            ..api = ApiClient(baseUrl: 'https://server.test')
            ..session = AuthSession(
              accountId: 'account-attach',
              accessToken: 'access',
              expiresIn: 3600,
              refreshToken: 'refresh',
              deviceId: identity.deviceId,
              vaults: const [],
            )
            ..identity = identity
            ..stage = ClientStage.workspace
            ..activeVault = vault
            ..hosts.add(vnc);
      c = AppController(
        sodium: sodium,
        database: cDb,
        secureStore: ClientSecureStore(),
      )..stage = ClientStage.workspace;
      c.remoteOpenChannelForTesting = (target, open, {pinPrompt, cancel}) {
        expect(target.deviceId, 'dev-a');
        return loopOpen(
          DesktopAttachHandler(a.remoteDesktopAttachments),
          open,
          requester: 'dev-c',
        );
      };
    });

    tearDown(() async {
      for (final app in [c, a]) {
        await app.disconnectAllTerminalTabs();
        app.dispose();
      }
      await aDb.close();
      await cDb.close();
      RemoteTerminalPanes.instance.reset();
    });

    Future<TerminalTabSession> vncOnA() async {
      await a.openTerminalTab(vnc);
      final tab = a.activeTerminalTab!;
      var consumed = false;
      connections.single.controller.add(
        DesktopFrame(
          64,
          48,
          _solid(64, 48, 1, 2, 3),
          onConsumed: () => consumed = true,
        ),
      );
      await _until(() => consumed && tab.state == 'connected', what: 'A tab');
      return tab;
    }

    RemoteSessionInfo info(String id) => RemoteSessionInfo(
      sessionId: id,
      protocol: RemoteSessionProtocol.vnc,
      kind: RemoteSessionKind.host,
      state: RemoteSessionState.connected,
      attachable: true,
      via: RemoteSessionVia.local,
      startedAt: DateTime.utc(2026, 12, 5),
      label: 'Desk',
    );

    test('only direct-engine desktops are attachable', () async {
      final tab = await vncOnA();
      expect(a.remoteSessionReporter.desktopAttachable(tab.desktop!), isTrue);
      final gateway = DesktopSession()..state = 'connected';
      expect(a.remoteSessionReporter.desktopAttachable(gateway), isFalse);

      // And as reported (a guacd RDP tab next to the direct VNC tab).
      final reportHost = _ReportHost(sodium)
        ..tabs = [
          RemoteReportedTab(
            sessionId: 'rdp',
            protocol: RemoteSessionProtocol.rdp,
            kind: RemoteSessionKind.host,
            state: RemoteSessionState.connected,
            label: 'rdp',
            ownsTransport: true,
            desktopSession: gateway,
          ),
          RemoteReportedTab(
            sessionId: 'vnc',
            protocol: RemoteSessionProtocol.vnc,
            kind: RemoteSessionKind.host,
            state: RemoteSessionState.connected,
            label: 'vnc',
            ownsTransport: true,
            desktopSession: tab.desktop,
          ),
        ];
      final reporter = SessionReporter(reportHost)
        ..desktopAttachable = a.remoteSessionReporter.desktopAttachable;
      final sessions = {for (final s in reporter.sessions) s.sessionId: s};
      expect(sessions['rdp']!.attachable, isFalse);
      expect(sessions['vnc']!.attachable, isTrue);
      reporter.dispose();
      gateway.dispose();
    });

    test('C views A\'s desktop, takes and releases control, detaches; A\'s '
        'session goes on', () async {
      final aTab = await vncOnA();
      final page = a.page;
      final id = (await c.openRemoteSession(
        const RemoteTargetRef('dev-a'),
        info(aTab.id),
        control: false,
      ))!;
      final view = c.terminalTabFor(id)!;
      expect(view.remote?.protocol, RemoteSessionProtocol.vnc);
      expect(view.remote?.mode, RemoteTabMode.view);
      expect(view.desktop, isA<RemoteMirroredDesktop>());
      await _until(() => view.state == 'connected', what: 'C tab');
      expect(view.desktop!.display.size, const ui.Size(64, 48));
      expect(RemoteTerminalPanes.instance.viewOnly(id), isNotNull);
      expect(a.remoteDesktopAttachments.viewerCount(aTab.id), 1);
      expect(a.page, page);

      // View only: nothing reaches A.
      view.desktop!.send(['key', 0x61, 1]);
      await pumpEventQueue();
      expect(connections.single.input, isEmpty);

      await c.takeRemoteControl(id);
      expect(view.remote?.mode, RemoteTabMode.control);
      expect(RemoteTerminalPanes.instance.viewOnly(id), isNull);
      expect(a.remoteDesktopAttachments.remoteController(aTab.id), isTrue);
      view.desktop!.send(['key', 0x61, 1]);
      await _until(() => connections.single.input.isNotEmpty, what: 'key');
      expect(connections.single.input, [
        ['key', 0x61, 1],
      ]);

      await c.releaseRemoteControl(id);
      await _until(
        () => !a.remoteDesktopAttachments.remoteController(aTab.id),
        what: 'released',
      );
      expect(connections.single.input.last, ['key', 0x61, 0]);
      expect(view.remote?.mode, RemoteTabMode.view);

      // Closing the tab on C detaches.
      await c.closeTerminalTab(id);
      await _until(
        () => a.remoteDesktopAttachments.viewerCount(aTab.id) == 0,
        what: 'detached',
      );
      expect(aTab.state, 'connected');
      expect(aTab.desktop!.state, 'connected');
      expect(connections.single.closed, isFalse);
    });

    test('a guacd-path desktop on A is refused', () async {
      final aTab = await vncOnA();
      // Stand-in for a gateway session in A's tab (no direct engine).
      final gateway = DesktopSession()..state = 'connected';
      final direct = aTab.desktop;
      aTab.desktop = gateway;
      await expectLater(
        c.openRemoteSession(
          const RemoteTargetRef('dev-a'),
          info(aTab.id),
          control: false,
        ),
        _code(RemoteErrorCode.sessionNotAttachable),
      );
      expect(c.terminalTabs, isEmpty);
      aTab.desktop = direct;
      gateway.dispose();
    });
  });
}

class _ReportHost extends ChangeNotifier implements RemoteSessionReporterHost {
  _ReportHost(this.sodium);
  @override
  final Sodium sodium;
  @override
  bool get reporting => true;
  @override
  String? get deviceId => 'dev-a';
  @override
  Uint8List? get labelKey => null;
  @override
  List<RemoteReportedTab> tabs = [];
}
