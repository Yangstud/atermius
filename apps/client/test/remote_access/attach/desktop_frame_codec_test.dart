// attach.desktop DATA records and the receiver bounds (protocol §14.3,
// design §9 "Desktop attach codec"): round trips raw and zlib, fragmenting
// and reassembly, and every bound closing with a violation before more than
// the bound is allocated.

import 'dart:io' show ZLibEncoder;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:aterm_client/remote_access/attach/desktop_frame_codec.dart';
import 'package:aterm_client/remote_access/attach/desktop_zlib_web.dart' as web;
import 'package:flutter_test/flutter_test.dart';

Uint8List _pattern(int length, [int seed = 1]) {
  final out = Uint8List(length);
  var v = seed;
  for (var i = 0; i < length; i++) {
    v = (v * 1103515245 + 12345) & 0x7fffffff;
    // Repetitive enough to compress, varied enough to be checked.
    out[i] = (i ~/ 16 + (v >> 28)) & 0xff;
  }
  return out;
}

Uint8List _zlib(List<int> bytes, {int level = 1}) =>
    Uint8List.fromList(ZLibEncoder(level: level).convert(bytes));

Matcher get _violation => throwsA(isA<DesktopCodecViolation>());
Matcher get _sizeMismatch => throwsA(isA<DesktopSizeMismatch>());

/// The records of one region as the target sends them.
List<Uint8List> _rect({
  required int frame,
  required int rect,
  required int x,
  required int y,
  required int width,
  required int height,
  required Uint8List pixels,
  bool deflate = false,
  int format = DesktopAttachCodec.formatBgra,
  int maxFragmentBytes = DesktopAttachCodec.maxFragmentBytes,
}) => desktopRectRecords(
  frame: frame,
  rect: rect,
  x: x,
  y: y,
  width: width,
  height: height,
  encoding: deflate
      ? DesktopAttachCodec.encodingDeflate
      : DesktopAttachCodec.encodingRaw,
  format: format,
  payload: deflate ? deflateDesktopPixelsSync(pixels) : pixels,
  maxFragmentBytes: maxFragmentBytes,
).toList();

Uint8List _fragment({
  int frame = 1,
  int rect = 0,
  int x = 0,
  int y = 0,
  int width = 4,
  int height = 4,
  int encoding = DesktopAttachCodec.encodingRaw,
  int format = DesktopAttachCodec.formatBgra,
  int? totalLength,
  int offset = 0,
  Uint8List? bytes,
}) {
  final data = bytes ?? Uint8List(width * height * 4);
  return encodeDesktopRectFragment(
    frame: frame,
    rect: rect,
    x: x,
    y: y,
    width: width,
    height: height,
    encoding: encoding,
    format: format,
    totalLength: totalLength ?? data.length,
    offset: offset,
    bytes: data,
  );
}

void main() {
  group('records', () {
    test('encode and decode are inverse; headers are big-endian', () {
      final bytes = Uint8List.fromList([9, 8, 7]);
      final encoded = _fragment(
        frame: 0x01020304,
        rect: 0x0506,
        x: 0x0708,
        y: 0x090a,
        width: 0x0b0c,
        height: 0x0d0e,
        encoding: 1,
        format: 1,
        totalLength: 0x11121314,
        offset: 0x15161718,
        bytes: bytes,
      );
      expect(encoded.sublist(0, 25), [
        0x01, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 1, 1, //
        0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18,
      ]);
      final record = decodeDesktopRecord(encoded) as DesktopRectFragment;
      expect(record.frame, 0x01020304);
      expect(record.rect, 0x0506);
      expect((record.x, record.y), (0x0708, 0x090a));
      expect((record.width, record.height), (0x0b0c, 0x0d0e));
      expect((record.encoding, record.format), (1, 1));
      expect(record.totalLength, 0x11121314);
      expect(record.offset, 0x15161718);
      expect(record.bytes, bytes);

      final end = encodeDesktopFrameEnd(7, 1920, 1080);
      expect(end, [0x02, 0, 0, 0, 7, 0x07, 0x80, 0x04, 0x38]);
      final decoded = decodeDesktopRecord(end) as DesktopFrameEnd;
      expect((decoded.frame, decoded.width, decoded.height), (7, 1920, 1080));
    });

    test('malformed records are violations', () {
      expect(() => decodeDesktopRecord(Uint8List(0)), _violation);
      expect(() => decodeDesktopRecord(Uint8List(32769)..[0] = 1), _violation);
      expect(() => decodeDesktopRecord(Uint8List(9)..[0] = 3), _violation);
      // A rect fragment carries at least one byte.
      expect(() => decodeDesktopRecord(Uint8List(25)..[0] = 1), _violation);
      // A frame end is exactly 9 bytes.
      expect(() => decodeDesktopRecord(Uint8List(10)..[0] = 2), _violation);
      expect(() => decodeDesktopRecord(Uint8List(8)..[0] = 2), _violation);
      expect(() => decodeDesktopRecord(_fragment(encoding: 2)), _violation);
      expect(() => decodeDesktopRecord(_fragment(format: 2)), _violation);
    });

    test('fragments fit one DATA payload; bands fit the rect bound', () {
      final payload = _pattern(100000);
      final records = desktopRectRecords(
        frame: 1,
        rect: 0,
        x: 0,
        y: 0,
        width: 250,
        height: 100,
        encoding: 0,
        format: 0,
        payload: payload,
      ).toList();
      expect(records, hasLength((100000 / (32768 - 25)).ceil()));
      for (final record in records) {
        expect(record.length, lessThanOrEqualTo(32768));
      }
      expect(desktopRectBands(8192, 4096), [
        (y: 0, height: 2048),
        (y: 2048, height: 2048),
      ]);
      expect(desktopRectBands(100, 10, maxBytes: 1200), [
        (y: 0, height: 3),
        (y: 3, height: 3),
        (y: 6, height: 3),
        (y: 9, height: 1),
      ]);
    });
  });

  group('round trip', () {
    for (final deflate in [false, true]) {
      test('${deflate ? 'zlib' : 'raw'}: an RGBA snapshot and BGRA regions, '
          'fragmented, reassemble exactly', () {
        const w = 64, h = 48;
        final assembler = DesktopFrameAssembler(
          width: w,
          height: h,
          deflate: deflate,
        );
        final rgba = _pattern(w * h * 4, 3);
        final records = _rect(
          frame: 1,
          rect: 0,
          x: 0,
          y: 0,
          width: w,
          height: h,
          pixels: rgba,
          deflate: deflate,
          format: DesktopAttachCodec.formatRgba,
          maxFragmentBytes: 333,
        );
        expect(records.length, greaterThan(1));
        for (final record in records) {
          expect(assembler.add(record), isNull);
        }
        final frame = assembler.add(encodeDesktopFrameEnd(1, w, h))!;
        expect((frame.frame, frame.width, frame.height), (1, w, h));
        expect(frame.rects, hasLength(1));
        final bgra = frame.rects.single.bgra;
        for (var i = 0; i < rgba.length; i += 4) {
          expect(
            [bgra[i], bgra[i + 1], bgra[i + 2], bgra[i + 3]],
            [rgba[i + 2], rgba[i + 1], rgba[i], rgba[i + 3]],
          );
        }

        // Two dirty regions in the next frame.
        final a = _pattern(10 * 5 * 4, 5), b = _pattern(7 * 9 * 4, 6);
        for (final record in [
          ..._rect(
            frame: 2,
            rect: 0,
            x: 3,
            y: 4,
            width: 10,
            height: 5,
            pixels: a,
            deflate: deflate,
            maxFragmentBytes: 17,
          ),
          ..._rect(
            frame: 2,
            rect: 1,
            x: 57,
            y: 39,
            width: 7,
            height: 9,
            pixels: b,
            deflate: deflate,
          ),
        ]) {
          expect(assembler.add(record), isNull);
        }
        final second = assembler.add(encodeDesktopFrameEnd(2, w, h))!;
        expect(second.rects.map((r) => (r.x, r.y, r.width, r.height)), [
          (3, 4, 10, 5),
          (57, 39, 7, 9),
        ]);
        expect(second.rects[0].bgra, a);
        expect(second.rects[1].bgra, b);
        expect(assembler.lastFrame, 2);
        expect(assembler.heldBytes, 0);
      });
    }

    test('an empty frame (refresh with nothing new) is just a frame end', () {
      final assembler = DesktopFrameAssembler(
        width: 8,
        height: 8,
        deflate: false,
      );
      final frame = assembler.add(encodeDesktopFrameEnd(3, 8, 8))!;
      expect(frame.rects, isEmpty);
    });

    test('the browser inflater decodes what the target sends', () {
      final pixels = _pattern(300 * 200 * 4, 9);
      final compressed = deflateDesktopPixelsSync(pixels);
      final inflater = web.BoundedArchiveInflater(
        pixels.length,
        compressed.length,
      );
      for (var i = 0; i < compressed.length; i += 1000) {
        inflater.add(
          Uint8List.sublistView(
            compressed,
            i,
            math.min(i + 1000, compressed.length),
          ),
        );
      }
      expect(inflater.finish(), pixels);
      // And the browser encoder is valid zlib for the native decoder.
      final browser = web.deflateDesktopPixelsSync(pixels);
      final native = newDesktopInflater(pixels.length, browser.length)
        ..add(browser);
      expect(native.finish(), pixels);
    });

    test('a frame assembled through the browser inflater', () {
      const w = 40, h = 30;
      final assembler = DesktopFrameAssembler(
        width: w,
        height: h,
        deflate: true,
        inflater: web.newDesktopInflater,
      );
      final pixels = _pattern(w * h * 4, 2);
      for (final record in _rect(
        frame: 1,
        rect: 0,
        x: 0,
        y: 0,
        width: w,
        height: h,
        pixels: pixels,
        deflate: true,
        maxFragmentBytes: 101,
      )) {
        assembler.add(record);
      }
      final frame = assembler.add(encodeDesktopFrameEnd(1, w, h))!;
      expect(frame.rects.single.bgra, pixels);
    });
  });

  group('receiver bounds', () {
    test('ACCEPT and CTRL size beyond 8192 or the paintable area', () {
      for (final (w, h) in [
        (8193, 100),
        (100, 8193),
        (0, 10),
        (10, 0),
        (8192, 8192), // more than 8192 x 4096 pixels
        (-1, 10),
      ]) {
        expect(
          () => DesktopFrameAssembler(width: w, height: h, deflate: false),
          _violation,
          reason: '$w x $h',
        );
      }
      expect(
        () => DesktopFrameAssembler(width: '64', height: 48, deflate: false),
        _violation,
      );
      final assembler = DesktopFrameAssembler(
        width: 8192,
        height: 4096,
        deflate: false,
      );
      expect(() => assembler.resize(8193, 1), _violation);
      expect(assembler.width, 8192);
    });

    test('a frame larger than the announced size', () {
      final assembler = DesktopFrameAssembler(
        width: 64,
        height: 48,
        deflate: false,
      );
      expect(
        () => assembler.add(encodeDesktopFrameEnd(1, 65, 48)),
        _sizeMismatch,
      );
      expect(
        () => assembler.add(encodeDesktopFrameEnd(1, 8193, 48)),
        _violation,
      );
      // A CTRL size first makes the same record valid (the retry path).
      assembler.resize(65, 48);
      expect(assembler.add(encodeDesktopFrameEnd(1, 65, 48)), isNotNull);
    });

    test('a rect outside the frame, before anything is allocated', () {
      final assembler = DesktopFrameAssembler(
        width: 64,
        height: 48,
        deflate: false,
      );
      expect(() => assembler.add(_fragment(x: 61, width: 4)), _sizeMismatch);
      expect(() => assembler.add(_fragment(y: 45, height: 4)), _sizeMismatch);
      // Maximal u16 geometry: refused on the rect bound, nothing allocated.
      expect(
        () => assembler.add(
          _fragment(
            x: 65535,
            y: 65535,
            width: 65535,
            height: 65535,
            totalLength: 0xffffffff,
            bytes: Uint8List(8),
          ),
        ),
        _violation,
      );
      expect(assembler.heldBytes, 0);
      expect(assembler.framePending, isFalse);
      // The state is untouched: a valid rect of the same frame still works.
      assembler.add(_fragment(x: 60, width: 4));
      expect(assembler.add(encodeDesktopFrameEnd(1, 64, 48)), isNotNull);
    });

    test('a rect larger than 64 MiB inflated', () {
      final assembler = DesktopFrameAssembler(
        width: 8192,
        height: 4096,
        deflate: true,
      );
      // 8192 x 2049 x 4 > 64 MiB.
      expect(
        () => assembler.add(
          _fragment(
            width: 8192,
            height: 2049,
            encoding: DesktopAttachCodec.encodingDeflate,
            totalLength: 1000,
            bytes: Uint8List(10),
          ),
        ),
        _violation,
      );
      expect(assembler.heldBytes, 0);
    });

    test('total_len must match: raw exactly w*h*4, zlib at most w*h*4 + '
        '1 KiB', () {
      final assembler = DesktopFrameAssembler(
        width: 64,
        height: 48,
        deflate: true,
      );
      expect(
        () => assembler.add(_fragment(totalLength: 65, bytes: Uint8List(65))),
        _violation,
      );
      expect(
        () => assembler.add(
          _fragment(
            encoding: DesktopAttachCodec.encodingDeflate,
            totalLength: 64 + 1025,
            bytes: Uint8List(10),
          ),
        ),
        _violation,
      );
      expect(
        () => assembler.add(
          _fragment(
            encoding: DesktopAttachCodec.encodingDeflate,
            totalLength: 0,
            bytes: Uint8List(1),
          ),
        ),
        _violation,
      );
      expect(assembler.heldBytes, 0);
    });

    test('zlib only when negotiated', () {
      final assembler = DesktopFrameAssembler(
        width: 64,
        height: 48,
        deflate: false,
      );
      final pixels = Uint8List(64);
      expect(
        () => assembler.add(
          _rect(
            frame: 1,
            rect: 0,
            x: 0,
            y: 0,
            width: 4,
            height: 4,
            pixels: pixels,
            deflate: true,
          ).single,
        ),
        _violation,
      );
    });

    test('offsets: a gap, an overlap, a wrap and data beyond total_len', () {
      DesktopFrameAssembler started() {
        final assembler = DesktopFrameAssembler(
          width: 64,
          height: 48,
          deflate: false,
        );
        assembler.add(
          _fragment(
            width: 8,
            height: 8,
            totalLength: 256,
            bytes: Uint8List(100),
          ),
        );
        return assembler;
      }

      Uint8List next({required int offset, int length = 10}) => _fragment(
        width: 8,
        height: 8,
        totalLength: 256,
        offset: offset,
        bytes: Uint8List(length),
      );

      expect(() => started().add(next(offset: 101)), _violation);
      expect(() => started().add(next(offset: 99)), _violation);
      expect(() => started().add(next(offset: 0xffffffff)), _violation);
      expect(() => started().add(next(offset: 0xfffffff0)), _violation);
      expect(() => started().add(next(offset: 100, length: 157)), _violation);
      // A first fragment larger than total_len.
      final assembler = DesktopFrameAssembler(
        width: 64,
        height: 48,
        deflate: true,
      );
      expect(
        () => assembler.add(
          _fragment(
            encoding: DesktopAttachCodec.encodingDeflate,
            totalLength: 10,
            bytes: Uint8List(11),
          ),
        ),
        _violation,
      );
      // A continuation of a different rect header.
      expect(
        () => started().add(
          _fragment(
            width: 8,
            height: 8,
            x: 1,
            totalLength: 256,
            offset: 100,
            bytes: Uint8List(10),
          ),
        ),
        _violation,
      );
      // A new rect before the previous one completed.
      expect(
        () => started().add(_fragment(rect: 1, width: 1, height: 1)),
        _violation,
      );
      // A frame end before the rect completed.
      expect(() => started().add(encodeDesktopFrameEnd(1, 64, 48)), _violation);
    });

    test('frame numbers increase; one frame at a time; rect ids once', () {
      final assembler = DesktopFrameAssembler(
        width: 64,
        height: 48,
        deflate: false,
      );
      assembler.add(_fragment(frame: 5, width: 1, height: 1));
      expect(
        () => assembler.add(_fragment(frame: 6, rect: 1, width: 1, height: 1)),
        _violation,
      );
      expect(
        () => assembler.add(_fragment(frame: 5, width: 1, height: 1)),
        _violation,
      );
      expect(assembler.add(encodeDesktopFrameEnd(5, 64, 48)), isNotNull);
      expect(() => assembler.add(encodeDesktopFrameEnd(5, 64, 48)), _violation);
      expect(() => assembler.add(encodeDesktopFrameEnd(4, 64, 48)), _violation);
      expect(assembler.add(encodeDesktopFrameEnd(9, 64, 48)), isNotNull);
    });

    test('the rects of one frame total at most twice the desktop', () {
      const w = 16, h = 16;
      final assembler = DesktopFrameAssembler(
        width: w,
        height: h,
        deflate: false,
      );
      // Two full-size rects are allowed, a third is not.
      for (final rect in [0, 1]) {
        assembler.add(_fragment(rect: rect, width: w, height: h));
      }
      expect(
        () => assembler.add(_fragment(rect: 2, width: 1, height: 1)),
        _sizeMismatch,
      );
      expect(assembler.heldBytes, 2 * w * h * 4);
    });

    for (final browser in [false, true]) {
      final name = browser ? 'browser' : 'native';
      test('$name: a zlib bomb stops at w*h*4', () {
        // 32 MiB of zeros compress to ~32 KiB; the rect announces 256 x 64.
        final bomb = _zlib(Uint8List(32 * 1024 * 1024), level: 9);
        const w = 256, h = 64, limit = w * h * 4;
        expect(bomb.length, lessThan(limit));
        final inflater = browser
            ? web.newDesktopInflater(limit, bomb.length)
            : newDesktopInflater(limit, bomb.length);
        expect(() {
          for (var i = 0; i < bomb.length; i += 32000) {
            inflater.add(
              Uint8List.sublistView(bomb, i, math.min(i + 32000, bomb.length)),
            );
          }
          inflater.finish();
        }, _violation);
        // Never more than one decoder chunk past the bound.
        expect(inflater.produced, lessThanOrEqualTo(limit + 256 * 1024));
        expect(inflater.produced, greaterThan(limit));

        // Through the assembler: the channel would be closed.
        final assembler = DesktopFrameAssembler(
          width: w,
          height: h,
          deflate: true,
          inflater: browser ? web.newDesktopInflater : null,
        );
        expect(() {
          for (final record in desktopRectRecords(
            frame: 1,
            rect: 0,
            x: 0,
            y: 0,
            width: w,
            height: h,
            encoding: DesktopAttachCodec.encodingDeflate,
            format: DesktopAttachCodec.formatBgra,
            payload: bomb,
          )) {
            assembler.add(record);
          }
        }, _violation);
      });

      test('$name: short, corrupt or trailing zlib data', () {
        const limit = 64;
        DesktopBoundedInflater inflater(int maxInput) => browser
            ? web.newDesktopInflater(limit, maxInput)
            : newDesktopInflater(limit, maxInput);

        final short = _zlib(Uint8List(limit - 1));
        expect(() => (inflater(short.length)..add(short)).finish(), _violation);
        final garbage = Uint8List.fromList(List.filled(40, 0x5a));
        expect(
          () => (inflater(garbage.length)..add(garbage)).finish(),
          _violation,
        );
        final ok = _zlib(_pattern(limit));
        final corrupt = Uint8List.fromList(ok)..[ok.length - 1] ^= 0xff;
        expect(
          () => (inflater(corrupt.length)..add(corrupt)).finish(),
          _violation,
        );
        expect((inflater(ok.length)..add(ok)).finish(), _pattern(limit));
      });
    }

    test('browser: input beyond total_len is refused', () {
      final inflater = web.newDesktopInflater(64, 10);
      expect(() => inflater.add(Uint8List(11)), _violation);
    });
  });
}
