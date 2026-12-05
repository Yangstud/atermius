// Browser zlib for desktop attach (design §9). The browser is never a target,
// but the encoder works there too. The decoder is bounded: compressed input
// is kept up to the rect's `total_len`, and package:archive inflates it into
// an output that refuses to grow beyond `w * h * 4`. It uses no browser API,
// so tests run it on the VM as well.
import 'dart:typed_data';

import 'package:archive/archive.dart'
    show
        ByteOrder,
        Inflate,
        InputMemoryStream,
        InputStream,
        OutputStream,
        ZLibEncoder,
        getAdler32;

import 'desktop_frame_codec.dart';

Uint8List deflateDesktopPixelsSync(Uint8List pixels) =>
    const ZLibEncoder().encodeBytes(pixels, level: 1);

Future<Uint8List> deflateDesktopPixels(Uint8List pixels) async =>
    deflateDesktopPixelsSync(pixels);

DesktopBoundedInflater newDesktopInflater(int limit, int maxInput) =>
    BoundedArchiveInflater(limit, maxInput);

/// The browser's bounded inflater (public for tests).
class BoundedArchiveInflater implements DesktopBoundedInflater {
  BoundedArchiveInflater(this.limit, this.maxInput)
    : _input = Uint8List(maxInput);

  @override
  final int limit;
  final int maxInput;
  final Uint8List _input;
  int _received = 0;
  bool _dead = false;
  _BoundedOutput? _output;

  @override
  int get produced => _output?.produced ?? 0;

  @override
  void add(Uint8List compressed) {
    if (_dead) throw const DesktopCodecViolation('inflater closed');
    if (_received + compressed.length > maxInput) {
      _dead = true;
      throw const DesktopCodecViolation('zlib rect longer than total_len');
    }
    _input.setRange(_received, _received + compressed.length, compressed);
    _received += compressed.length;
  }

  @override
  Uint8List finish() {
    if (_dead) throw const DesktopCodecViolation('inflater closed');
    _dead = true;
    final data = Uint8List.sublistView(_input, 0, _received);
    // zlib (RFC 1950): CMF, FLG, deflate data, Adler-32 (big-endian).
    if (data.length < 6) throw const DesktopCodecViolation('zlib too short');
    final cmf = data[0], flg = data[1];
    if ((cmf & 0x0f) != 8 ||
        (cmf >> 4) > 7 ||
        (cmf * 256 + flg) % 31 != 0 ||
        (flg & 0x20) != 0) {
      throw const DesktopCodecViolation('zlib header');
    }
    final output = _output = _BoundedOutput(limit);
    try {
      Inflate.stream(
        InputMemoryStream(Uint8List.sublistView(data, 2, data.length - 4)),
        output: output,
      );
    } on DesktopCodecViolation {
      rethrow;
    } catch (_) {
      throw const DesktopCodecViolation('invalid zlib data');
    }
    if (output.length != limit) {
      throw const DesktopCodecViolation('inflated rect is not w*h*4');
    }
    final trailer = ByteData.sublistView(data, data.length - 4).getUint32(0);
    if (getAdler32(output.bytes) != trailer) {
      throw const DesktopCodecViolation('zlib checksum');
    }
    return output.bytes;
  }

  @override
  void abort() => _dead = true;
}

/// An [OutputStream] over a fixed buffer of [limit] bytes that throws
/// instead of growing.
class _BoundedOutput extends OutputStream {
  _BoundedOutput(this.limit)
    : bytes = Uint8List(limit),
      super(byteOrder: ByteOrder.littleEndian);

  final int limit;
  final Uint8List bytes;
  int _length = 0;
  int produced = 0;

  @override
  int get length => _length;

  void _reserve(int count) {
    produced += count;
    if (_length + count > limit) {
      throw const DesktopCodecViolation('inflated rect larger than w*h*4');
    }
  }

  @override
  void clear() => _length = 0;

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _reserve(1);
    bytes[_length++] = value & 0xff;
  }

  @override
  void writeBytes(List<int> data, {int? length}) {
    final count = length ?? data.length;
    _reserve(count);
    bytes.setRange(_length, _length + count, data);
    _length += count;
  }

  @override
  void writeStream(InputStream stream) => writeBytes(stream.toUint8List());

  @override
  void writeBackReference(int distance, int count) {
    if (distance < 1 || distance > _length) {
      throw const DesktopCodecViolation('zlib distance');
    }
    _reserve(count);
    var source = _length - distance;
    final end = _length + count;
    while (_length < end) {
      bytes[_length++] = bytes[source++];
    }
  }

  @override
  Uint8List subset(int start, [int? end]) {
    if (start < 0) start = _length + start;
    end = end == null ? _length : (end < 0 ? _length + end : end);
    return Uint8List.sublistView(bytes, start, end);
  }
}
