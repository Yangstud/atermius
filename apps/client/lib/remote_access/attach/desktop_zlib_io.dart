// Native zlib for desktop attach (design §9): ZLibCodec level 1 on the
// target, and a bounded chunked ZLibDecoder on the requester.
import 'dart:convert' show ByteConversionSink;
import 'dart:io' show ZLibDecoder, ZLibEncoder;
import 'dart:isolate';
import 'dart:typed_data';

import 'desktop_frame_codec.dart';

/// Regions at least this large are compressed on another isolate, so a
/// full snapshot never stalls the UI of the target.
const _isolateThreshold = 1024 * 1024;

Uint8List deflateDesktopPixelsSync(Uint8List pixels) {
  final out = ZLibEncoder(level: 1).convert(pixels);
  return out is Uint8List ? out : Uint8List.fromList(out);
}

Future<Uint8List> deflateDesktopPixels(Uint8List pixels) async {
  if (pixels.length < _isolateThreshold)
    return deflateDesktopPixelsSync(pixels);
  return Isolate.run(() => deflateDesktopPixelsSync(pixels));
}

DesktopBoundedInflater newDesktopInflater(int limit, int maxInput) =>
    _IoInflater(limit);

class _IoInflater implements DesktopBoundedInflater {
  _IoInflater(this.limit) : _out = Uint8List(limit) {
    _input = ZLibDecoder().startChunkedConversion(_Output(this));
  }

  @override
  final int limit;
  final Uint8List _out;
  late final ByteConversionSink _input;
  int _written = 0;

  /// No more add or finish.
  bool _dead = false;

  /// Output is refused from now on (overflow, bad data, abort): the decoder
  /// stops at its next chunk instead of inflating the rest.
  bool _refuse = false;

  @override
  int produced = 0;

  void _write(List<int> chunk) {
    if (_refuse) throw const DesktopCodecViolation('inflater closed');
    produced += chunk.length;
    if (_written + chunk.length > limit) {
      _refuse = true;
      throw const DesktopCodecViolation('inflated rect larger than w*h*4');
    }
    _out.setRange(_written, _written + chunk.length, chunk);
    _written += chunk.length;
  }

  @override
  void add(Uint8List compressed) {
    if (_dead) throw const DesktopCodecViolation('inflater closed');
    try {
      _input.add(compressed);
    } on DesktopCodecViolation {
      _fail();
      rethrow;
    } catch (_) {
      _fail();
      throw const DesktopCodecViolation('invalid zlib data');
    }
  }

  @override
  Uint8List finish() {
    if (_dead) throw const DesktopCodecViolation('inflater closed');
    _dead = true;
    try {
      _input.close();
    } on DesktopCodecViolation {
      _refuse = true;
      rethrow;
    } catch (_) {
      _refuse = true;
      throw const DesktopCodecViolation('invalid zlib data');
    }
    if (_written != limit) {
      throw const DesktopCodecViolation('inflated rect is not w*h*4');
    }
    return _out;
  }

  @override
  void abort() {
    if (_dead) return;
    _fail();
  }

  /// Releases the native decoder; any output it still makes is refused.
  void _fail() {
    _dead = true;
    _refuse = true;
    try {
      _input.close();
    } catch (_) {
      // Dropped anyway.
    }
  }
}

class _Output implements Sink<List<int>> {
  _Output(this._owner);
  final _IoInflater _owner;

  @override
  void add(List<int> data) => _owner._write(data);

  @override
  void close() {}
}
