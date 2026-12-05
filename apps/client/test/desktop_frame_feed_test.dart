// DesktopFrameFeed: what every mirror of a DesktopSession shares — the
// desktop-window broker and remote desktop attach (design §9 "Desktop attach
// codec"): the snapshot, frame-ack accounting, and input validation.

import 'dart:async';
import 'dart:typed_data';

import 'package:aterm_client/desktop/desktop_frame_feed.dart';
import 'package:aterm_client/desktop/desktop_session.dart';
import 'package:aterm_client/desktop/direct/connection.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/l10n_fixture.dart';

class _Connection implements DirectDesktopConnection {
  final controller = StreamController<DesktopEvent>();
  final sent = <List<Object>>[];
  final pasted = <String>[];
  @override
  Stream<DesktopEvent> get events => controller.stream;
  @override
  void send(List<Object> command) => sent.add(command);
  @override
  void paste(String text) => pasted.add(text);
  @override
  Future<void> close() async {
    if (!controller.isClosed) await controller.close();
  }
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
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<(DesktopSession, _Connection)> _connected() async {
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
    DesktopFrame(
      64,
      48,
      _solid(64, 48, 10, 20, 30),
      onConsumed: () => consumed++,
    ),
  );
  await _until(
    () => consumed == 1 && session.state == 'connected',
    what: 'frame',
  );
  return (session, connection);
}

void main() {
  useAppLocaleFixture('en');
  TestWidgetsFlutterBinding.ensureInitialized();

  late DesktopSession session;
  late _Connection connection;

  setUp(() async {
    (session, connection) = await _connected();
    connection.sent.clear();
  });

  tearDown(() async {
    await session.close();
    session.dispose();
  });

  test('snapshot is the desktop as painted, as RGBA', () async {
    final feed = DesktopFrameFeed(session);
    final snapshot = (await feed.snapshot())!;
    expect((snapshot.width, snapshot.height), (64, 48));
    expect(snapshot.rgba.length, 64 * 48 * 4);
    // BGRA (10, 20, 30) painted; RGBA read back.
    expect(snapshot.rgba.sublist(0, 4), [30, 20, 10, 255]);
    // Nothing painted yet: no snapshot.
    final empty = DesktopSession();
    expect(await takeDesktopSnapshot(empty), isNull);
    empty.dispose();
  });

  test('a snapshotter can stand in for the display', () async {
    final fake = DesktopFrameSnapshot(2, 2, Uint8List(16));
    final feed = DesktopFrameFeed(session, snapshotter: (_) async => fake);
    expect(await feed.snapshot(), same(fake));
  });

  test('ack accounting: limits, cumulative acks, invalid acks', () {
    final feed = DesktopFrameFeed(
      session,
      maxOutstandingFrames: 2,
      maxOutstandingBytes: 1000,
    );
    expect(feed.nextSequence, 1);
    expect(feed.hasRoomFor(1000), isTrue);
    expect(feed.hasRoomFor(1001), isFalse);
    expect(feed.record(400), 1);
    expect(feed.record(500), 2);
    expect(feed.outstandingFrames, 2);
    expect(feed.outstandingBytes, 900);
    // Frame limit reached even though bytes would fit.
    expect(feed.hasRoomFor(10), isFalse);
    expect(() => feed.acknowledge(3), throwsFormatException); // never sent
    expect(() => feed.acknowledge(0), throwsFormatException);
    expect(() => feed.acknowledge('1'), throwsFormatException);
    feed.acknowledge(2); // acknowledges 1 and 2
    expect(feed.outstandingFrames, 0);
    expect(feed.outstandingBytes, 0);
    expect(feed.acknowledged, 2);
    expect(() => feed.acknowledge(2), throwsFormatException); // repeated
    feed.record(100);
    feed.clearOutstanding();
    expect(feed.outstandingFrames, 0);
    expect(feed.nextSequence, 4);
  });

  test('message rate per second', () {
    var now = DateTime.utc(2026, 12, 5);
    withClock(Clock(() => now), () {
      final feed = DesktopFrameFeed(session, maxMessagesPerSecond: 3);
      expect(
        [for (var i = 0; i < 4; i++) feed.admitMessage()],
        [true, true, true, false],
      );
      now = now.add(const Duration(seconds: 1));
      expect(feed.admitMessage(), isTrue);
    });
  });

  test('keys: X11 keysyms, 0/1, held keys bounded and released', () {
    final feed = DesktopFrameFeed(session, maxKeysDown: 2);
    feed.key(0x61, 1);
    feed.key(0x1008ff13, 1); // 29-bit XF86 keysym
    expect(() => feed.key(0x62, 1), throwsFormatException); // third held key
    feed.key(0x61, 1); // repeat of a held key is fine
    for (final bad in <(Object?, Object?)>[
      (-1, 1),
      (0x20000000, 1),
      (0x61, 2),
      ('a', 1),
      (0x61, true),
    ]) {
      expect(() => feed.key(bad.$1, bad.$2), throwsFormatException);
    }
    expect(feed.keysDown, {0x61, 0x1008ff13});
    feed.key(0x61, 0);
    feed.releaseInput();
    expect(connection.sent, [
      ['key', 0x61, 1],
      ['key', 0x1008ff13, 1],
      ['key', 0x61, 1],
      ['key', 0x61, 0],
      ['key', 0x1008ff13, 0],
    ]);
    expect(feed.keysDown, isEmpty);
  });

  test('pointer inside the desktop; held buttons released', () {
    final feed = DesktopFrameFeed(session);
    feed.mouse(10, 12, 1);
    expect(feed.buttons, 1);
    for (final bad in <List<Object?>>[
      [65, 0, 0],
      [0, 49, 0],
      [-1, 0, 0],
      [0, 0, -1],
      [0, 0, 0x10000],
      [1.5, 0, 0],
    ]) {
      expect(() => feed.mouse(bad[0], bad[1], bad[2]), throwsFormatException);
    }
    feed.wheel(5, 5, 0, -120);
    expect(() => feed.wheel(5, 5, 'x', 0), throwsFormatException);
    expect(() => feed.wheel(100, 5, 0, 120), throwsFormatException);
    feed.releaseInput();
    expect(connection.sent, [
      ['mouse', 10, 12, 1],
      ['wheel', 5, 5, 0, -120],
      ['mouse', 10, 12, 0],
    ]);
    expect(feed.buttons, 0);
    // Nothing held: nothing to release.
    feed.releaseInput();
    expect(connection.sent, hasLength(3));
  });

  test('paste: text only; the session\'s refusal is returned', () {
    final feed = DesktopFrameFeed(session);
    expect(feed.paste('hello'), isNull);
    expect(connection.pasted, ['hello']);
    expect(() => feed.paste(42), throwsFormatException);
    final refused = feed.paste('x' * (64 * 1024 + 1));
    expect(refused, isNotNull);
    expect(connection.pasted, ['hello']);
  });

  test('clipboard changes are reported once, within 64 KiB', () {
    final feed = DesktopFrameFeed(session);
    expect(feed.clipboardChange(), isNull);
    session.display.clipboard = 'copied';
    expect(feed.clipboardChange(), 'copied');
    expect(feed.clipboardChange(), isNull);
    session.display.clipboard = 'y' * (64 * 1024 + 1);
    expect(feed.clipboardChange(), isNull);
  });
}
