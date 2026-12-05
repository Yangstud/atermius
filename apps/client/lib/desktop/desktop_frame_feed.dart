// What every mirror of a DesktopSession needs from the session, shared by the
// desktop-window broker (a detached window on this device) and remote desktop
// attach (another device, design §9 "Desktop attach codec"):
//
// - the full snapshot: `display.layer(0).snapshot()`, cloned (the layer
//   disposes its image on the next update), read back as raw RGBA;
// - frame-ack accounting: sequence numbers, outstanding frames and bytes;
// - input validation and relay: key, mouse, wheel and paste limits, the keys
//   and buttons the mirror holds (released on every teardown), a message
//   rate limit, and clipboard changes to pass on.
//
// It never owns, reconnects or closes the session.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';

import 'desktop_clipboard_sync.dart' show desktopClipboardMaxBytes;
import 'desktop_session.dart';
import 'desktop_wheel.dart';

/// A full copy of a desktop, as raw RGBA (`width * height * 4` bytes).
class DesktopFrameSnapshot {
  const DesktopFrameSnapshot(this.width, this.height, this.rgba);
  final int width;
  final int height;
  final Uint8List rgba;
}

/// Takes a [DesktopFrameSnapshot] of a session.
typedef DesktopSnapshotter = Future<DesktopFrameSnapshot?> Function(
  DesktopSession session,
);

/// The desktop as layer 0 shows it now, or null while it has no image (or
/// one smaller than 2 x 2). The image is cloned synchronously: updates
/// painted after this call are not in it and follow it in `frameUpdates`.
Future<DesktopFrameSnapshot?> takeDesktopSnapshot(
  DesktopSession session,
) async {
  final current = session.display.layer(0).snapshot();
  if (current == null || current.width < 2 || current.height < 2) return null;
  // The layer replaces (and disposes) its image on the next update.
  final image = current.clone();
  try {
    final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (bytes == null) return null;
    return DesktopFrameSnapshot(
      image.width,
      image.height,
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
  } finally {
    image.dispose();
  }
}

/// Snapshot, ack accounting and input validation of one mirror of
/// [session]. Validation failures throw [FormatException]: the caller treats
/// them as a protocol violation of its peer.
class DesktopFrameFeed {
  DesktopFrameFeed(
    this.session, {
    this.maxOutstandingFrames = 6,
    this.maxOutstandingBytes = 96 * 1024 * 1024,
    this.maxMessagesPerSecond = 4000,
    this.maxKeysDown = 64,
    DesktopSnapshotter? snapshotter,
  }) : _snapshotter = snapshotter ?? takeDesktopSnapshot,
       _lastClipboard = '';

  final DesktopSession session;
  final int maxOutstandingFrames;
  final int maxOutstandingBytes;
  final int maxMessagesPerSecond;

  /// No real keyboard holds more keys at once.
  final int maxKeysDown;
  final DesktopSnapshotter _snapshotter;

  // ---------------------------------------------------------------- snapshot

  /// See [takeDesktopSnapshot].
  Future<DesktopFrameSnapshot?> snapshot() => _snapshotter(session);

  // ------------------------------------------------------- ack accounting

  int _sequence = 0, _acknowledged = 0, _outstandingBytes = 0;
  final Map<int, int> _sizes = {};

  /// The sequence number [record] gives the next frame.
  int get nextSequence => _sequence + 1;
  int get sequence => _sequence;
  int get acknowledged => _acknowledged;
  int get outstandingFrames => _sizes.length;
  int get outstandingBytes => _outstandingBytes;

  /// Whether a frame of [bytes] may be sent now without exceeding the
  /// outstanding frame and byte limits.
  bool hasRoomFor(int bytes) =>
      _outstandingBytes + bytes <= maxOutstandingBytes &&
      _sizes.length < maxOutstandingFrames;

  /// Records a sent frame of [bytes]; returns its sequence number.
  int record(int bytes) {
    final sequence = ++_sequence;
    _sizes[sequence] = bytes;
    _outstandingBytes += bytes;
    return sequence;
  }

  /// The peer acknowledged every frame up to [sequence]. Throws
  /// [FormatException] unless it is a sent, not yet acknowledged frame.
  void acknowledge(Object? sequence) {
    if (sequence is! int || sequence <= _acknowledged || sequence > _sequence) {
      throw const FormatException('Invalid frame acknowledgement');
    }
    for (var s = _acknowledged + 1; s <= sequence; s++) {
      _outstandingBytes -= _sizes.remove(s) ?? 0;
    }
    _acknowledged = sequence;
  }

  /// Forgets every outstanding frame (the mirror went away).
  void clearOutstanding() {
    _sizes.clear();
    _outstandingBytes = 0;
  }

  // ------------------------------------------------------------ input rate

  int _messages = 0;
  DateTime _window = clock.now();

  /// Counts one input message; false once the peer sent more than
  /// [maxMessagesPerSecond] in the current second.
  bool admitMessage() {
    final now = clock.now();
    if (now.difference(_window) >= const Duration(seconds: 1)) {
      _window = now;
      _messages = 0;
    }
    return ++_messages <= maxMessagesPerSecond;
  }

  // ------------------------------------------------------------------ input

  // Input this mirror has pressed on the shared session. Released on every
  // teardown (user close, crash, transport loss, revocation, a lost lease)
  // so a mirror that goes away can never leave Ctrl or a mouse button held
  // for the other views.
  final Set<int> _keysDown = {};
  int _buttons = 0, _pointerX = 0, _pointerY = 0;

  /// Keys this mirror holds down.
  Set<int> get keysDown => Set.unmodifiable(_keysDown);

  /// Mouse buttons this mirror holds down.
  int get buttons => _buttons;

  /// `['key', sym, down]` with an X11 keysym (29 bits; XF86 media keys are
  /// 0x1008ffxx) and down 0 or 1.
  void key(Object? sym, Object? down) {
    if (sym is! int ||
        sym < 0 ||
        sym > 0x1fffffff ||
        (down != 0 && down != 1)) {
      throw const FormatException('Invalid key');
    }
    if (down == 1) {
      if (_keysDown.length >= maxKeysDown && !_keysDown.contains(sym)) {
        throw const FormatException('Too many keys held');
      }
      _keysDown.add(sym);
    } else {
      _keysDown.remove(sym);
    }
    session.send(['key', sym, down as int]);
  }

  /// `['mouse', x, y, buttons]` inside the desktop; buttons 1/2/4 plus the
  /// momentary wheel bits.
  void mouse(Object? x, Object? y, Object? buttons) {
    final size = session.display.size;
    if (x is! int ||
        y is! int ||
        buttons is! int ||
        x < 0 ||
        y < 0 ||
        x > size.width ||
        y > size.height ||
        buttons < 0 ||
        buttons > (7 | DesktopWheelUnits.notchMask)) {
      throw const FormatException('Invalid pointer');
    }
    _pointerX = x;
    _pointerY = y;
    _buttons = buttons & 7; // wheel bits are momentary
    session.send(['mouse', x, y, buttons]);
  }

  /// High-resolution wheel (DesktopWheelUnits): 120 units per notch, both
  /// deltas 0 ends the gesture. Nothing stays held.
  void wheel(Object? x, Object? y, Object? dx, Object? dy) {
    final size = session.display.size;
    if (x is! int ||
        y is! int ||
        x < 0 ||
        y < 0 ||
        x > size.width ||
        y > size.height ||
        !DesktopWheelUnits.valid(dx, dy)) {
      throw const FormatException('Invalid wheel');
    }
    session.send(['wheel', x, y, dx as int, dy as int]);
  }

  /// Offers [text] on the remote clipboard. Throws [FormatException] when it
  /// is not text; returns the session's message for the user when the
  /// session refused it (too large, clipboard text off), otherwise null.
  String? paste(Object? text) {
    if (text is! String) throw const FormatException('Invalid paste');
    try {
      session.paste(text);
      return null;
    } on FormatException catch (e) {
      return e.message;
    }
  }

  /// Releases every key and button this mirror holds.
  void releaseInput() {
    for (final sym in _keysDown) {
      session.send(['key', sym, 0]);
    }
    _keysDown.clear();
    if (_buttons != 0) {
      session.send(['mouse', _pointerX, _pointerY, 0]);
      _buttons = 0;
    }
  }

  // -------------------------------------------------------------- clipboard

  String _lastClipboard;

  /// The session's remote clipboard text when it changed since the last
  /// call and fits the 64 KiB clipboard limit, otherwise null.
  String? clipboardChange() {
    final clipboard = session.display.clipboard;
    if (clipboard == _lastClipboard ||
        clipboard.length > desktopClipboardMaxBytes) {
      return null;
    }
    _lastClipboard = clipboard;
    return clipboard;
  }
}
