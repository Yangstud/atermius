// TerminalAttachFeed (design §9, "Terminal attach on A"): subscribe before
// snapshot (no gap, no duplicate), input caps and the per-subscriber backlog
// shared by the live-window broker and remote attach.
import 'dart:convert';
import 'dart:typed_data';

import 'package:aterm_client/console/local_console_contract.dart';
import 'package:aterm_client/terminal/mirrored_terminal.dart';
import 'package:aterm_client/terminal/terminal_attach_feed.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

class _Raw implements LocalConsoleRawBytes {
  final ring = LocalConsoleRawRing();
  @override
  Stream<Uint8List> get rawOutput => ring.stream;
  @override
  int get rawSequence => ring.sequence;
  @override
  ({Uint8List bytes, int sequence}) rawHistory() => ring.history();
  @override
  void inputBytes(Uint8List bytes) {}
}

void main() {
  group('mirrored feed', () {
    test('history plus live chunks is the whole output exactly once, at any '
        'join point', () {
      for (var join = 0; join <= 20; join++) {
        final terminal = MirroredTerminal(maxLines: 1000);
        final all = StringBuffer();
        void out(String text) {
          all.write(text);
          terminal.write(text);
        }

        for (var i = 0; i < join; i++) {
          out('line $i\r\n');
        }
        final live = <MirroredTerminalChunk>[];
        late TerminalAttachFeed<MirroredTerminalChunk, MirroredTerminalSnapshot>
        feed;
        feed = TerminalAttachFeed.mirrored(terminal, onChunk: live.add);
        for (var i = join; i < 20; i++) {
          out('line $i\r\n');
        }
        expect(feed.snapshot.sequence, join);
        expect(
          live.every((chunk) => chunk.sequence > feed.snapshot.sequence),
          isTrue,
        );
        // Sequences continue right after the snapshot: no gap.
        expect([
          for (final chunk in live) chunk.sequence,
        ], [for (var s = join + 1; s <= 20; s++) s]);
        expect(
          feed.snapshot.history.join() + live.map((c) => c.data).join(),
          all.toString(),
        );
      }
    });

    test('snapshot carries truncation and size; done ends the feed', () async {
      final terminal = MirroredTerminal(maxLines: 100, maxHistoryBytes: 1024)
        ..write('x' * 2000)
        ..resize(100, 30);
      var done = false;
      final feed = TerminalAttachFeed.mirrored(
        terminal,
        onChunk: (_) {},
        onDone: () => done = true,
      );
      expect(feed.snapshot.truncated, isTrue);
      expect(feed.snapshot.columns, 100);
      expect(feed.snapshot.rows, 30);
      await terminal.closeMirror();
      expect(done, isTrue);
    });
  });

  group('raw feed', () {
    test('subscribes before the ring snapshot and numbers live chunks after '
        'it', () {
      final raw = _Raw();
      raw.ring.add([0, 1, 2]);
      raw.ring.add([255]);
      final live = <RawTerminalChunk>[];
      final feed = TerminalAttachFeed.raw(raw, onChunk: live.add);
      raw.ring.add([3, 4]);
      expect(feed.snapshot.bytes, [0, 1, 2, 255]);
      expect(feed.snapshot.sequence, 2);
      expect(live.single.sequence, 3);
      expect(live.single.bytes, [3, 4]);
    });

    test('the ring keeps at most its bound, newest bytes last', () {
      final ring = LocalConsoleRawRing(maxBytes: 10);
      ring.add(List.generate(8, (i) => i));
      ring.add(List.generate(8, (i) => 100 + i));
      final history = ring.history();
      expect(history.bytes, hasLength(10));
      expect(history.bytes.sublist(2), List.generate(8, (i) => 100 + i));
      expect(history.sequence, 2);
      ring.add(List.generate(30, (i) => i));
      expect(ring.history().bytes, List.generate(10, (i) => 20 + i));
    });
  });

  group('input caps', () {
    test('remote: 8 KiB per frame and 64 KiB per second', () {
      fakeAsync((async) {
        final meter = TerminalInputMeter(
          TerminalInputCaps.remote,
          now: () => DateTime(2026).add(async.elapsed),
        );
        expect(meter.admit(8 * 1024 + 1), TerminalInputVerdict.frameTooLarge);
        for (var i = 0; i < 8; i++) {
          expect(meter.admit(8 * 1024), TerminalInputVerdict.accepted);
        }
        expect(meter.admit(1), TerminalInputVerdict.overRate);
        // Not counted: the same frame is admitted in the next window.
        async.elapse(meter.untilNextWindow);
        expect(meter.admit(8 * 1024), TerminalInputVerdict.accepted);
      });
    });

    test('live window: 64 KiB messages, 256 KiB and 512 messages per '
        'second', () {
      fakeAsync((async) {
        final meter = TerminalInputMeter(
          TerminalInputCaps.liveWindow,
          now: () => DateTime(2026).add(async.elapsed),
        );
        for (var i = 0; i < 512; i++) {
          expect(meter.countMessage(), isTrue);
        }
        expect(meter.countMessage(), isFalse);
        async.elapse(const Duration(seconds: 1));
        expect(meter.countMessage(), isTrue);
        for (var i = 0; i < 4; i++) {
          expect(
            meter.admit(64 * 1024, commitOverRate: true),
            TerminalInputVerdict.accepted,
          );
        }
        expect(
          meter.admit(1, commitOverRate: true),
          TerminalInputVerdict.overRate,
        );
      });
    });
  });

  group('backlog', () {
    test('refuses what would pass the bound and releases on ack', () {
      final backlog = TerminalOutputBacklog(maxBytes: 100, maxEntries: 3);
      expect(backlog.tryAdd(1, 60), isTrue);
      expect(backlog.tryAdd(2, 41), isFalse);
      expect(backlog.tryAdd(2, 40), isTrue);
      expect(backlog.bytes, 100);
      backlog.acknowledge(1);
      expect(backlog.bytes, 40);
      expect(backlog.tryAdd(3, 10), isTrue);
      expect(backlog.tryAdd(4, 10), isTrue);
      expect(backlog.tryAdd(5, 1), isFalse, reason: 'entry cap');
      backlog.acknowledge(10);
      expect(backlog.isEmpty, isTrue);
    });

    test('512 KiB default bound', () {
      final backlog = TerminalOutputBacklog();
      expect(backlog.tryAdd(1, 512 * 1024), isTrue);
      expect(backlog.tryAdd(2, 1), isFalse);
    });
  });

  test('UTF-8 history survives multi-byte text', () {
    final terminal = MirroredTerminal(maxLines: 100)..write('héllo 世界 🙂');
    final feed = TerminalAttachFeed.mirrored(terminal, onChunk: (_) {});
    expect(
      utf8.decode(utf8.encode(feed.snapshot.history.join())),
      'héllo 世界 🙂',
    );
  });
}
