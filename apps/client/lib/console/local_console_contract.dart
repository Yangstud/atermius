import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

abstract interface class LocalConsole {
  Stream<String> get output;
  Future<int> get exitCode;
  void input(String text);
  void resize(int columns, int rows);
  Future<void> close();
}

/// Optional capability of a PTY-backed local shell: the shell process's
/// current working directory, used when duplicating/splitting a shell. Returns
/// null when the platform cannot report it (callers fall back to the launch
/// directory).
abstract interface class LocalConsoleWorkingDirectory {
  Future<String?> currentWorkingDirectory();
}

/// Optional capability of a console whose device opens asynchronously: an
/// Android USB serial adapter first waits for Android's USB access prompt.
/// [ready] completes once the port is open, or fails with a
/// [LocalConsoleStartException]. Callers attach the console to a tab only
/// after it completed; consoles without this capability are usable as soon
/// as they are returned.
abstract interface class LocalConsoleStartup {
  Future<void> get ready;
}

/// Why a [LocalConsoleStartup] console could not start. [message] is
/// localized and contains nothing secret, so it can be shown as is.
class LocalConsoleStartException implements Exception {
  const LocalConsoleStartException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Raw byte access to a serial console (design §21.4), implemented by every
/// serial backend: desktop COM, /dev/cu.*, Linux tty devices and Android USB
/// adapters. Remote attach to a serial session uses it so the bytes reach
/// the viewer exactly as the port produced them.
abstract interface class LocalConsoleRawBytes {
  /// Raw bytes as read from the port, before any decoding.
  Stream<Uint8List> get rawOutput;

  /// Writes raw bytes to the port.
  void inputBytes(Uint8List bytes);

  /// Number of raw chunks emitted so far.
  int get rawSequence;

  /// The most recent raw output (a ring of at most 512 KiB) and the
  /// sequence number of its last chunk. Attach subscribes to [rawOutput]
  /// first, then takes this snapshot, so there is no gap.
  ({Uint8List bytes, int sequence}) rawHistory();
}

/// The ring and live stream behind [LocalConsoleRawBytes]. Only bytes read
/// from the port go in; notices the console prints itself (the "port · baud"
/// banner, error lines) never do.
class LocalConsoleRawRing {
  LocalConsoleRawRing({this.maxBytes = 512 * 1024}) : assert(maxBytes > 0);

  final int maxBytes;
  final Queue<Uint8List> _chunks = Queue();
  int _bytes = 0;
  int _sequence = 0;

  // Synchronous: a chunk reaches every current listener in the same turn
  // it is added, so subscribing and then snapshotting cannot miss one.
  final _live = StreamController<Uint8List>.broadcast(sync: true);

  Stream<Uint8List> get stream => _live.stream;
  int get sequence => _sequence;
  int get retainedBytes => _bytes;
  bool get isClosed => _live.isClosed;

  void add(List<int> bytes) {
    if (bytes.isEmpty || _live.isClosed) return;
    final copy = Uint8List.fromList(bytes);
    _chunks.addLast(copy);
    _bytes += copy.length;
    while (_bytes > maxBytes && _chunks.isNotEmpty) {
      final first = _chunks.first;
      final excess = _bytes - maxBytes;
      if (first.length <= excess) {
        _chunks.removeFirst();
        _bytes -= first.length;
      } else {
        // Keep the newest bytes of an oversized chunk.
        _chunks.removeFirst();
        _chunks.addFirst(Uint8List.sublistView(first, excess));
        _bytes -= excess;
      }
    }
    _sequence++;
    _live.add(copy);
  }

  ({Uint8List bytes, int sequence}) history() {
    final out = Uint8List(_bytes);
    var offset = 0;
    for (final chunk in _chunks) {
      out.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
    return (bytes: out, sequence: _sequence);
  }

  Future<void> close() async {
    if (!_live.isClosed) await _live.close();
  }
}

final _linuxSerialDevice = RegExp(
  r'^/dev/(?:tty(?:S|USB|ACM|AMA)[0-9]{1,4}|serial/by-id/[A-Za-z0-9._:+,@=-]{1,200})$',
);
final _linuxPseudoTerminal = RegExp(r'^/dev/pts/[0-9]{1,6}$');
final _windowsSerialPort = RegExp(
  r'^(?:\\\\\.\\)?(COM[1-9][0-9]{0,3})$',
  caseSensitive: false,
);

/// Linux serial device paths the serial Console opens: `/dev/ttyS*`,
/// `/dev/ttyUSB*`, `/dev/ttyACM*`, `/dev/ttyAMA*` and `/dev/serial/by-id/*`.
/// `/dev/pts/N` only with [includePseudoTerminals], which only tests set
/// (`serialPortsIncludePtyForTesting`); production never opens one.
bool isLinuxSerialDevicePath(
  String path, {
  bool includePseudoTerminals = false,
}) =>
    !path.contains('..') &&
    (_linuxSerialDevice.hasMatch(path) ||
        (includePseudoTerminals && _linuxPseudoTerminal.hasMatch(path)));

/// The canonical `COMn` for a Windows serial port given as `COMn` or
/// `\\.\COMn` (any case); null for anything else, so no other device
/// namespace path, file or pipe name can be opened as a serial port.
String? normalizeWindowsSerialPort(String port) {
  final match = _windowsSerialPort.firstMatch(port);
  return match?.group(1)!.toUpperCase();
}
