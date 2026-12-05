// `attach.desktop` DATA records (protocol §14.3, design §9 "Desktop attach
// codec"): rect fragments and frame ends, fragmenting on the target, and the
// receiver bounds on the requester. All integers are big-endian.
//
//   0x01 rect fragment: u8 0x01, u32 frame, u16 rect, u16 x, u16 y, u16 w,
//        u16 h, u8 enc (0 raw, 1 zlib), u8 format (0 BGRA, 1 RGBA),
//        u32 total_len, u32 offset, bytes...
//   0x02 frame end:     u8 0x02, u32 frame, u16 width, u16 height
//
// A record has no length field: one DATA payload carries exactly one record,
// so a record is at most one DATA payload (32 KiB).
//
// The receiver ([DesktopFrameAssembler]) never allocates more than the
// bounds allow: a rect's buffer is allocated only after its geometry passed
// the checks, raw data is written in place, and zlib data is inflated by a
// bounded, chunked decoder that stops as soon as the output would exceed
// `w * h * 4` (dart:io ZLibDecoder on native, a bounded package:archive
// inflater in the browser).
import 'dart:math' as math;
import 'dart:typed_data';

import 'desktop_zlib_io.dart'
    if (dart.library.js_interop) 'desktop_zlib_web.dart'
    as platform;

abstract final class DesktopAttachCodec {
  static const recordRect = 0x01;
  static const recordFrameEnd = 0x02;
  static const rectHeaderBytes = 25;
  static const frameEndBytes = 9;

  /// One DATA payload (RemoteAccessProtocol.maxFramePayload).
  static const maxRecordBytes = 32768;
  static const maxFragmentBytes = maxRecordBytes - rectHeaderBytes;

  static const encodingRaw = 0;
  static const encodingDeflate = 1;
  static const formatBgra = 0;
  static const formatRgba = 1;

  /// Width and height of ACCEPT, CTRL `size` and frame ends: 1 to 8192.
  static const maxDimension = 8192;

  /// The largest desktop DesktopDisplay paints (8192 x 4096).
  static const maxArea = 8192 * 4096;

  /// Inflated size of one rect; larger regions are split by the sender.
  static const maxRectBytes = 64 * 1024 * 1024;

  /// A zlib rect may be this much larger than its pixels.
  static const deflateSlack = 1024;
}

/// A record or a sequence of records broke the receiver bounds (protocol
/// §14.3): the channel is closed with PROTOCOL_ERROR.
class DesktopCodecViolation implements Exception {
  const DesktopCodecViolation(this.message);
  final String message;

  @override
  String toString() => 'DesktopCodecViolation($message)';
}

/// A violation that depends on the announced desktop size. CTRL `size` and
/// DATA travel on separate streams of the channel, so the receiver may see a
/// record before the size that precedes it on the wire: it lets pending
/// control messages through once and tries the record again before treating
/// this as a [DesktopCodecViolation].
class DesktopSizeMismatch extends DesktopCodecViolation {
  const DesktopSizeMismatch(super.message);
}

sealed class DesktopRecord {
  const DesktopRecord(this.frame);
  final int frame;
}

final class DesktopRectFragment extends DesktopRecord {
  const DesktopRectFragment({
    required int frame,
    required this.rect,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.encoding,
    required this.format,
    required this.totalLength,
    required this.offset,
    required this.bytes,
  }) : super(frame);

  final int rect;
  final int x, y, width, height;
  final int encoding;
  final int format;
  final int totalLength;
  final int offset;
  final Uint8List bytes;

  bool sameRect(DesktopRectFragment other) =>
      other.frame == frame &&
      other.rect == rect &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height &&
      other.encoding == encoding &&
      other.format == format &&
      other.totalLength == totalLength;
}

final class DesktopFrameEnd extends DesktopRecord {
  const DesktopFrameEnd({
    required int frame,
    required this.width,
    required this.height,
  }) : super(frame);
  final int width, height;
}

Uint8List encodeDesktopRectFragment({
  required int frame,
  required int rect,
  required int x,
  required int y,
  required int width,
  required int height,
  required int encoding,
  required int format,
  required int totalLength,
  required int offset,
  required Uint8List bytes,
}) {
  final out = Uint8List(DesktopAttachCodec.rectHeaderBytes + bytes.length);
  ByteData.sublistView(out)
    ..setUint8(0, DesktopAttachCodec.recordRect)
    ..setUint32(1, frame)
    ..setUint16(5, rect)
    ..setUint16(7, x)
    ..setUint16(9, y)
    ..setUint16(11, width)
    ..setUint16(13, height)
    ..setUint8(15, encoding)
    ..setUint8(16, format)
    ..setUint32(17, totalLength)
    ..setUint32(21, offset);
  out.setRange(DesktopAttachCodec.rectHeaderBytes, out.length, bytes);
  return out;
}

Uint8List encodeDesktopFrameEnd(int frame, int width, int height) {
  final out = Uint8List(DesktopAttachCodec.frameEndBytes);
  ByteData.sublistView(out)
    ..setUint8(0, DesktopAttachCodec.recordFrameEnd)
    ..setUint32(1, frame)
    ..setUint16(5, width)
    ..setUint16(7, height);
  return out;
}

/// Parses one DATA payload. Throws [DesktopCodecViolation].
DesktopRecord decodeDesktopRecord(Uint8List data) {
  if (data.isEmpty || data.length > DesktopAttachCodec.maxRecordBytes) {
    throw const DesktopCodecViolation('record size');
  }
  final view = ByteData.sublistView(data);
  switch (data[0]) {
    case DesktopAttachCodec.recordRect:
      if (data.length <= DesktopAttachCodec.rectHeaderBytes) {
        throw const DesktopCodecViolation('empty rect fragment');
      }
      final encoding = view.getUint8(15), format = view.getUint8(16);
      if (encoding > DesktopAttachCodec.encodingDeflate ||
          format > DesktopAttachCodec.formatRgba) {
        throw const DesktopCodecViolation('rect encoding');
      }
      return DesktopRectFragment(
        frame: view.getUint32(1),
        rect: view.getUint16(5),
        x: view.getUint16(7),
        y: view.getUint16(9),
        width: view.getUint16(11),
        height: view.getUint16(13),
        encoding: encoding,
        format: format,
        totalLength: view.getUint32(17),
        offset: view.getUint32(21),
        bytes: Uint8List.sublistView(data, DesktopAttachCodec.rectHeaderBytes),
      );
    case DesktopAttachCodec.recordFrameEnd:
      if (data.length != DesktopAttachCodec.frameEndBytes) {
        throw const DesktopCodecViolation('frame end size');
      }
      return DesktopFrameEnd(
        frame: view.getUint32(1),
        width: view.getUint16(5),
        height: view.getUint16(7),
      );
    default:
      throw const DesktopCodecViolation('record type');
  }
}

/// The records of one rect whose encoded [payload] is sent in fragments of
/// at most [DesktopAttachCodec.maxFragmentBytes], in offset order.
Iterable<Uint8List> desktopRectRecords({
  required int frame,
  required int rect,
  required int x,
  required int y,
  required int width,
  required int height,
  required int encoding,
  required int format,
  required Uint8List payload,
  int maxFragmentBytes = DesktopAttachCodec.maxFragmentBytes,
}) sync* {
  for (var offset = 0; offset < payload.length; offset += maxFragmentBytes) {
    final end = math.min(offset + maxFragmentBytes, payload.length);
    yield encodeDesktopRectFragment(
      frame: frame,
      rect: rect,
      x: x,
      y: y,
      width: width,
      height: height,
      encoding: encoding,
      format: format,
      totalLength: payload.length,
      offset: offset,
      bytes: Uint8List.sublistView(payload, offset, end),
    );
  }
}

/// Splits a [width] x [height] region into horizontal bands of whole rows
/// whose pixels each fit [maxBytes] (protocol §14.3: larger rects are split
/// by the sender).
List<({int y, int height})> desktopRectBands(
  int width,
  int height, {
  int maxBytes = DesktopAttachCodec.maxRectBytes,
}) {
  final rows = math.max(1, maxBytes ~/ (width * 4));
  return [
    for (var y = 0; y < height; y += rows)
      (y: y, height: math.min(rows, height - y)),
  ];
}

/// zlib (level 1) of [pixels], off the UI isolate for large regions where
/// the platform allows it.
Future<Uint8List> deflateDesktopPixels(Uint8List pixels) =>
    platform.deflateDesktopPixels(pixels);

/// zlib (level 1) of [pixels] on this isolate.
Uint8List deflateDesktopPixelsSync(Uint8List pixels) =>
    platform.deflateDesktopPixelsSync(pixels);

/// A zlib decoder whose output can never exceed [limit] bytes.
abstract interface class DesktopBoundedInflater {
  /// The exact inflated size the rect must have (`w * h * 4`).
  int get limit;

  /// Bytes the decoder produced so far, including a final chunk that would
  /// have exceeded [limit] (diagnostics and tests).
  int get produced;

  /// Inflates the next compressed fragment. Throws [DesktopCodecViolation]
  /// when the output would exceed [limit] or the data is not valid zlib.
  void add(Uint8List compressed);

  /// Ends the stream: exactly [limit] bytes, or [DesktopCodecViolation].
  Uint8List finish();

  /// Drops the decoder without a result.
  void abort();
}

typedef DesktopInflaterFactory = DesktopBoundedInflater Function(
  int limit,
  int maxInput,
);

/// The platform's bounded inflater: dart:io ZLibDecoder in chunked mode on
/// native, a bounded package:archive inflater in the browser.
DesktopBoundedInflater newDesktopInflater(int limit, int maxInput) =>
    platform.newDesktopInflater(limit, maxInput);

/// One rect of an assembled frame, converted to BGRA.
class DesktopAssembledRect {
  const DesktopAssembledRect(
    this.x,
    this.y,
    this.width,
    this.height,
    this.bgra,
  );
  final int x, y, width, height;
  final Uint8List bgra;
}

/// A frame whose `frame end` arrived: paint [rects] in order, then ack.
class DesktopAssembledFrame {
  const DesktopAssembledFrame(this.frame, this.width, this.height, this.rects);
  final int frame;
  final int width, height;
  final List<DesktopAssembledRect> rects;
}

class _RectInProgress {
  _RectInProgress(this.header, {this.buffer, this.inflater});
  final DesktopRectFragment header;
  final Uint8List? buffer;
  final DesktopBoundedInflater? inflater;
  int received = 0;
}

/// Requester side: reassembles DATA records into frames and enforces the
/// receiver bounds of protocol §14.3. Every method throws
/// [DesktopCodecViolation] on a violation; the caller then closes the
/// channel with PROTOCOL_ERROR. A [DesktopSizeMismatch] leaves the state
/// unchanged, so the same record can be tried again after a CTRL `size`.
///
/// Rect fragments must arrive in offset order, one rect after the other (the
/// target always sends them so); a gap or an overlap is a violation.
class DesktopFrameAssembler {
  DesktopFrameAssembler({
    required Object? width,
    required Object? height,
    required this.deflate,
    this.maxRectBytes = DesktopAttachCodec.maxRectBytes,
    this.maxArea = DesktopAttachCodec.maxArea,
    DesktopInflaterFactory? inflater,
  }) : _inflater = inflater ?? newDesktopInflater {
    resize(width, height);
  }

  /// Whether zlib rects were negotiated (ACCEPT `encoding: deflate`).
  final bool deflate;
  final int maxRectBytes;
  final int maxArea;
  final DesktopInflaterFactory _inflater;

  int _width = 0, _height = 0;
  int _lastFrame = 0;
  int? _frame;
  final List<DesktopAssembledRect> _rects = [];
  final Set<int> _rectIds = {};
  _RectInProgress? _current;
  int _totalLength = 0;
  int _pixelBytes = 0;

  /// The announced desktop size (ACCEPT, then CTRL `size`).
  int get width => _width;
  int get height => _height;

  /// The last completed frame.
  int get lastFrame => _lastFrame;

  /// Bytes held for the pending frame (rect buffers), for tests.
  int get heldBytes =>
      _pixelBytes +
      (_current?.buffer?.length ?? _current?.inflater?.limit ?? 0);

  /// A frame has records that were accepted but no frame end yet.
  bool get framePending => _frame != null;

  /// Validates and applies an announced size (ACCEPT or CTRL `size`).
  void resize(Object? width, Object? height) {
    if (width is! int ||
        height is! int ||
        width < 1 ||
        height < 1 ||
        width > DesktopAttachCodec.maxDimension ||
        height > DesktopAttachCodec.maxDimension ||
        width * height > maxArea) {
      throw const DesktopCodecViolation('desktop size');
    }
    _width = width;
    _height = height;
  }

  /// Takes one DATA payload; returns the frame when it was a valid `frame
  /// end`.
  DesktopAssembledFrame? add(Uint8List data) {
    final record = decodeDesktopRecord(data);
    switch (record) {
      case final DesktopRectFragment fragment:
        _fragment(fragment);
        return null;
      case final DesktopFrameEnd end:
        return _end(end);
    }
  }

  void _checkFrame(int frame) {
    final pending = _frame;
    if (pending == null ? frame <= _lastFrame : frame != pending) {
      throw const DesktopCodecViolation('frame number');
    }
  }

  void _fragment(DesktopRectFragment f) {
    _checkFrame(f.frame);
    final current = _current;
    if (f.offset == 0) {
      if (current != null) {
        throw const DesktopCodecViolation('previous rect incomplete');
      }
      if (_rectIds.contains(f.rect)) {
        throw const DesktopCodecViolation('rect repeated');
      }
      final pixels = f.width * f.height * 4;
      if (f.width < 1 || f.height < 1 || pixels > maxRectBytes) {
        throw const DesktopCodecViolation('rect size');
      }
      if (f.encoding == DesktopAttachCodec.encodingRaw) {
        if (f.totalLength != pixels) {
          throw const DesktopCodecViolation('raw rect length');
        }
      } else if (!deflate ||
          f.totalLength < 1 ||
          f.totalLength >
              math.min(
                pixels + DesktopAttachCodec.deflateSlack,
                DesktopAttachCodec.maxRectBytes,
              )) {
        throw const DesktopCodecViolation('zlib rect length');
      }
      // Size-dependent checks last: a mismatch leaves no state behind.
      _checkInside(f.x, f.y, f.width, f.height);
      _checkSums(_totalLength + f.totalLength, _pixelBytes + pixels);
      if (f.bytes.length > f.totalLength) {
        throw const DesktopCodecViolation('fragment beyond the rect');
      }
      final rect = f.encoding == DesktopAttachCodec.encodingRaw
          ? _RectInProgress(f, buffer: Uint8List(pixels))
          : _RectInProgress(f, inflater: _inflater(pixels, f.totalLength));
      _frame = f.frame;
      _rectIds.add(f.rect);
      _totalLength += f.totalLength;
      _current = rect;
      _write(rect, f);
      return;
    }
    if (current == null || !current.header.sameRect(f)) {
      throw const DesktopCodecViolation('fragment without its rect');
    }
    if (f.offset != current.received) {
      throw const DesktopCodecViolation('fragment offset');
    }
    if (f.offset + f.bytes.length > f.totalLength) {
      throw const DesktopCodecViolation('fragment beyond the rect');
    }
    _write(current, f);
  }

  void _write(_RectInProgress rect, DesktopRectFragment f) {
    final buffer = rect.buffer;
    if (buffer != null) {
      buffer.setRange(f.offset, f.offset + f.bytes.length, f.bytes);
    } else {
      rect.inflater!.add(f.bytes);
    }
    rect.received += f.bytes.length;
    if (rect.received < f.totalLength) return;
    final header = rect.header;
    final pixels = buffer ?? rect.inflater!.finish();
    if (pixels.length != header.width * header.height * 4) {
      throw const DesktopCodecViolation('inflated size');
    }
    if (header.format == DesktopAttachCodec.formatRgba) {
      // DesktopDisplay.frame takes BGRA: swap R and B in place.
      for (var i = 0; i < pixels.length; i += 4) {
        final r = pixels[i];
        pixels[i] = pixels[i + 2];
        pixels[i + 2] = r;
      }
    }
    _pixelBytes += pixels.length;
    _rects.add(
      DesktopAssembledRect(
        header.x,
        header.y,
        header.width,
        header.height,
        pixels,
      ),
    );
    _current = null;
  }

  void _checkInside(int x, int y, int w, int h) {
    if (x + w > _width || y + h > _height) {
      throw const DesktopSizeMismatch('rect outside the frame');
    }
  }

  void _checkSums(int totalLength, int pixelBytes) {
    final frameBytes = _width * _height * 4;
    // Protocol §14.3 bounds the sum of `total_len`. Rects are kept until the
    // frame ends, so their inflated sizes are bounded the same way.
    if (totalLength > 2 * frameBytes || pixelBytes > 2 * frameBytes) {
      throw const DesktopSizeMismatch('frame larger than twice the desktop');
    }
  }

  DesktopAssembledFrame _end(DesktopFrameEnd end) {
    _checkFrame(end.frame);
    if (_current != null) {
      throw const DesktopCodecViolation('frame end with an incomplete rect');
    }
    if (end.width < 1 ||
        end.height < 1 ||
        end.width > DesktopAttachCodec.maxDimension ||
        end.height > DesktopAttachCodec.maxDimension) {
      throw const DesktopCodecViolation('frame end size');
    }
    if (end.width != _width || end.height != _height) {
      throw const DesktopSizeMismatch('frame end is not the desktop size');
    }
    for (final rect in _rects) {
      _checkInside(rect.x, rect.y, rect.width, rect.height);
    }
    _checkSums(_totalLength, _pixelBytes);
    final frame = DesktopAssembledFrame(
      end.frame,
      end.width,
      end.height,
      List.unmodifiable(_rects),
    );
    _lastFrame = end.frame;
    _reset();
    return frame;
  }

  void _reset() {
    _frame = null;
    _rects.clear();
    _rectIds.clear();
    _current?.inflater?.abort();
    _current = null;
    _totalLength = 0;
    _pixelBytes = 0;
  }

  /// Drops everything pending (the channel closed).
  void close() => _reset();
}
