import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:win32/win32.dart' as win;

import 'local_console_contract.dart';
import 'usb_serial_console.dart';
import '../l10n/l10n.dart';

final _macosSerialPattern = RegExp(r'^/dev/(?:cu|tty)\.[A-Za-z0-9._-]+$');

/// Test-only switch (slice T1 and the serial tests): lists `/dev/pts/*` as
/// serial ports on Linux and lets the serial Console open them, so a socat
/// pseudo-terminal pair can stand in for a cable. Production builds never set
/// it, so a requester can never make the target open a pseudo-terminal.
@visibleForTesting
bool serialPortsIncludePtyForTesting = false;

/// Whether [serialPortsIncludePtyForTesting] is set (read by the remote
/// spawn checks, which must agree with the list).
bool get serialPseudoTerminalsListed => serialPortsIncludePtyForTesting;

/// Linux serial device names (tty drivers that can be serial lines), plus
/// the stable `/dev/serial/by-id/*` links. Legacy `/dev/ttyS*` nodes without
/// a UART behind them (`/sys/class/tty/ttySn/type` is 0) are left out.
Future<List<String>> _linuxSerialPorts() async {
  final ports = <String>[];
  Future<void> scan(String directory) async {
    try {
      await for (final entry in Directory(directory).list(followLinks: false)) {
        final path = entry.path;
        if (!isLinuxSerialDevicePath(
          path,
          includePseudoTerminals: serialPortsIncludePtyForTesting,
        )) {
          continue;
        }
        if (path.startsWith('/dev/ttyS')) {
          try {
            final type = await File(
              '/sys/class/tty/${path.substring(5)}/type',
            ).readAsString();
            if (type.trim() == '0') continue;
          } catch (_) {
            // No sysfs entry: keep it.
          }
        }
        ports.add(path);
      }
    } on FileSystemException {
      // Absent directory (no by-id links, no pts).
    }
  }

  await scan('/dev');
  await scan('/dev/serial/by-id');
  if (serialPortsIncludePtyForTesting) await scan('/dev/pts');
  ports.sort();
  return ports;
}

Future<List<String>> availableDesktopSerialPorts() async {
  if (Platform.isWindows) return Isolate.run(_windowsSerialPorts);
  if (Platform.isLinux) return _linuxSerialPorts();
  if (!Platform.isMacOS) return const [];

  final ports = <String>{};
  await for (final entry in Directory('/dev').list(followLinks: false)) {
    if (_macosSerialPattern.hasMatch(entry.path) &&
        !entry.path.contains('..')) {
      ports.add(entry.path);
    }
  }
  // macOS normally exposes both a dial-in and a call-out node per port.
  return ports
      .where(
        (path) =>
            !path.startsWith('/dev/tty.') ||
            !ports.contains(path.replaceFirst('/dev/tty.', '/dev/cu.')),
      )
      .toList()
    ..sort();
}
List<String> _windowsSerialPorts() => using((arena) {
  final count = arena<Uint32>();
  var capacity = 16;
  while (true) {
    final numbers = arena<Uint32>(capacity);
    final status = win.GetCommPorts(numbers, capacity, count);
    if (status == win.ERROR_FILE_NOT_FOUND) return <String>[];
    if (status == win.ERROR_MORE_DATA && count.value > capacity) {
      capacity = count.value;
      continue;
    }
    if (status != win.ERROR_SUCCESS) throw OSError('GetCommPorts', status);
    final ports = numbers.asTypedList(count.value).toSet().toList()..sort();
    return [
      for (final number in ports)
        if (number >= 1 && number <= 9999) 'COM$number',
    ];
  }
});

/// Opens a serial Console at 8N1 without flow control: `COMn` or
/// `\\.\COMn` on Windows, `/dev/cu.*` on macOS, a Linux tty device
/// ([isLinuxSerialDevicePath]) and a `usb:` adapter id on Android. With
/// [allowPermissionPrompt] false (a remote spawn, design §7.7) an Android
/// adapter is opened only when USB access was already granted.
LocalConsole openSerialConsole(
  String port, {
  int baudRate = 115200,
  bool allowPermissionPrompt = true,
}) {
  // Android has no serial device nodes an app may open; USB-to-serial
  // adapters go through the USB host API (UsbSerialBridge.kt).
  if (Platform.isAndroid) {
    return openUsbSerialConsole(
      port,
      baudRate: baudRate,
      allowPermissionPrompt: allowPermissionPrompt,
    );
  }
  if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) {
    throw UnsupportedError(currentL10n.theComSerialConsoleRequiresThe);
  }
  if (baudRate < 50 || baudRate > 4000000) {
    throw FormatException(currentL10n.invalidSerialPortOrBaudRate);
  }
  if (Platform.isWindows) {
    final com = normalizeWindowsSerialPort(port);
    if (com == null) {
      throw FormatException(currentL10n.invalidSerialPortOrBaudRate);
    }
    return _SerialConsole(com, baudRate, _SerialBackend.windows);
  }
  if (Platform.isLinux) {
    if (!isLinuxSerialDevicePath(
          port,
          includePseudoTerminals: serialPortsIncludePtyForTesting,
        ) ||
        linuxSerialSpeed(baudRate) == null) {
      throw FormatException(currentL10n.invalidSerialPortOrBaudRate);
    }
    return _SerialConsole(port, baudRate, _SerialBackend.linux);
  }
  if (!_macosSerialPattern.hasMatch(port) || port.contains('..')) {
    throw FormatException(currentL10n.invalidSerialPortOrBaudRate);
  }
  return _SerialConsole(port, baudRate, _SerialBackend.macos);
}

/// Whether [path] opens as a terminal device: opened with
/// `O_RDWR | O_NOCTTY | O_NONBLOCK` (so it never becomes the controlling
/// terminal and never blocks on carrier) and `isatty` holds (protocol
/// §14.5). Regular files, directories, pipes and sockets fail. POSIX only;
/// false elsewhere.
bool probeSerialDevice(String path) {
  if (!Platform.isLinux && !Platform.isMacOS) return false;
  if (path.isEmpty || path.contains('\x00')) return false;
  try {
    final libc = DynamicLibrary.process();
    final posixOpen = libc.lookupFunction<_PosixOpenNative, _PosixOpen>(
      'open',
    );
    final posixClose = libc.lookupFunction<_PosixCloseNative, _PosixClose>(
      'close',
    );
    final isatty = libc.lookupFunction<_PosixIsattyNative, _PosixIsatty>(
      'isatty',
    );
    final flags = Platform.isMacOS
        ? _darwinORdwr | _darwinONoctty | _darwinONonblock
        : _linuxORdwr | _linuxONoctty | _linuxONonblock;
    final cPath = path.toNativeUtf8();
    final int fd;
    try {
      fd = posixOpen(cPath, flags);
    } finally {
      calloc.free(cPath);
    }
    if (fd < 0) return false;
    try {
      return isatty(fd) == 1;
    } finally {
      posixClose(fd);
    }
  } catch (_) {
    return false;
  }
}

enum _SerialBackend { windows, macos, linux }

class _SerialConsole implements LocalConsole, LocalConsoleRawBytes {
  _SerialConsole(String port, int baud, _SerialBackend backend) {
    _messages.listen((message) {
      if (message is SendPort) {
        _commands = message;
        if (_closed) {
          message.send(null);
        } else {
          for (final bytes in _pending) {
            message.send(bytes);
          }
        }
        _pending.clear();
      } else if (message is List &&
          message.length == 2 &&
          message[0] == 'ack') {
        _pendingBytes = (_pendingBytes - (message[1] as int)).clamp(0, 65536);
      } else if (message is List &&
          message.length == 2 &&
          message[0] == 'notice' &&
          message[1] is Uint8List) {
        // Text the console prints itself: shown, never part of the raw
        // bytes of the port.
        if (!_output.isClosed) _output.add(message[1] as Uint8List);
      } else if (message is Uint8List) {
        _raw.add(message);
        if (!_output.isClosed) _output.add(message);
      } else if (message is int) {
        if (!_exit.isCompleted) _exit.complete(message);
      } else if (message == null) {
        if (!_exit.isCompleted) _exit.complete(1);
        _messages.close();
        unawaited(_output.close());
        unawaited(_raw.close());
      }
    });
    unawaited(() async {
      try {
        await Isolate.spawn(
          switch (backend) {
            _SerialBackend.macos => _macosSerialWorker,
            _SerialBackend.windows => _windowsSerialWorker,
            _SerialBackend.linux => _linuxSerialWorker,
          },
          [_messages.sendPort, port, baud],
          onExit: _messages.sendPort,
        );
      } catch (_) {
        if (!_exit.isCompleted) _exit.complete(1);
        _messages.close();
        unawaited(_raw.close());
        if (!_output.isClosed) {
          _output.add(utf8.encode(currentL10n.couldntStartTheSerialConsole));
          unawaited(_output.close());
        }
      }
    }());
  }
  final _messages = ReceivePort();
  final _output = StreamController<List<int>>();
  final _raw = LocalConsoleRawRing();
  final _exit = Completer<int>();
  final _pending = <Uint8List>[];
  int _pendingBytes = 0;
  bool _closed = false;
  SendPort? _commands;
  @override
  Stream<String> get output =>
      _output.stream.transform(const Utf8Decoder(allowMalformed: true));
  @override
  Future<int> get exitCode => _exit.future;

  @override
  Stream<Uint8List> get rawOutput => _raw.stream;

  @override
  int get rawSequence => _raw.sequence;

  @override
  ({Uint8List bytes, int sequence}) rawHistory() => _raw.history();

  @override
  void input(String text) => inputBytes(Uint8List.fromList(utf8.encode(text)));

  @override
  void inputBytes(Uint8List bytes) {
    if (_closed || _exit.isCompleted || bytes.isEmpty) return;
    if (bytes.length > 65536 || _pendingBytes + bytes.length > 65536) {
      if (!_output.isClosed) {
        _output.add(utf8.encode(currentL10n.theSerialInputQueueIsFull));
      }
      return;
    }
    final copy = Uint8List.fromList(bytes);
    _pendingBytes += copy.length;
    if (_commands != null) {
      _commands!.send(copy);
      return;
    }
    _pending.add(copy);
  }

  @override
  void resize(int columns, int rows) {}
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _pending.clear();
    _pendingBytes = 0;
    _commands?.send(null);
    await _exit.future.timeout(const Duration(seconds: 2), onTimeout: () => -1);
  }
}

/// A line the console prints itself (banner, error), kept out of the raw
/// byte ring of the port.
List<Object> _notice(String text) => [
  'notice',
  Uint8List.fromList(utf8.encode(text)),
];

typedef _PosixOpenNative = Int32 Function(Pointer<Utf8>, Int32, VarArgs<()>);
typedef _PosixOpen = int Function(Pointer<Utf8>, int);
typedef _PosixCloseNative = Int32 Function(Int32);
typedef _PosixClose = int Function(int);
typedef _PosixIsattyNative = Int32 Function(Int32);
typedef _PosixIsatty = int Function(int);

// Darwin POSIX serial bindings (64-bit macOS arm64 / x86_64).
const _darwinORdwr = 0x0002;
const _darwinONonblock = 0x0004;
const _darwinONoctty = 0x20000;
const _darwinCsize = 0x00000300;
const _darwinCs8 = 0x00000300;
const _darwinCread = 0x00000800;
const _darwinParenb = 0x00001000;
const _darwinCstopb = 0x00000400;
const _darwinClocal = 0x00008000;
const _darwinCrtscts = 0x00030000;
const _darwinVmin = 16;
const _darwinVtime = 17;
const _darwinTcsanow = 0;
const _darwinEagain = 35;
const _darwinEintr = 4;
const _darwinTiocexcl = 0x2000740d;
const _darwinIossiospeed = 0x80085402;
const _darwinTermiosBytes = 72;

typedef _DarwinOpenNative = Int32 Function(Pointer<Utf8>, Int32, VarArgs<()>);
typedef _DarwinOpen = int Function(Pointer<Utf8>, int);
typedef _DarwinCloseNative = Int32 Function(Int32);
typedef _DarwinClose = int Function(int);
typedef _DarwinReadNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _DarwinRead = int Function(int, Pointer<Uint8>, int);
typedef _DarwinWriteNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _DarwinWrite = int Function(int, Pointer<Uint8>, int);
typedef _DarwinTcgetattrNative = Int32 Function(Int32, Pointer<Uint8>);
typedef _DarwinTcgetattr = int Function(int, Pointer<Uint8>);
typedef _DarwinTcsetattrNative = Int32 Function(Int32, Int32, Pointer<Uint8>);
typedef _DarwinTcsetattr = int Function(int, int, Pointer<Uint8>);
typedef _DarwinCfmakerawNative = Void Function(Pointer<Uint8>);
typedef _DarwinCfmakeraw = void Function(Pointer<Uint8>);
typedef _DarwinCfsetspeedNative = Int32 Function(Pointer<Uint8>, Uint64);
typedef _DarwinCfsetspeed = int Function(Pointer<Uint8>, int);
typedef _DarwinIoctlVoidNative = Int32 Function(Int32, Uint64, VarArgs<()>);
typedef _DarwinIoctlVoid = int Function(int, int);
typedef _DarwinIoctlPtrNative =
    Int32 Function(Int32, Uint64, VarArgs<(Pointer<Uint64>,)>);
typedef _DarwinIoctlPtr = int Function(int, int, Pointer<Uint64>);
typedef _DarwinErrorNative = Pointer<Int32> Function();
typedef _DarwinError = Pointer<Int32> Function();

const _standardBauds = <int>{
  50,
  75,
  110,
  134,
  150,
  200,
  300,
  600,
  1200,
  1800,
  2400,
  4800,
  9600,
  19200,
  38400,
  57600,
  115200,
  230400,
};

void _macosSerialWorker(List<dynamic> args) {
  final output = args[0] as SendPort, commands = ReceivePort();
  output.send(commands.sendPort);
  final libc = DynamicLibrary.process();
  final posixOpen = libc.lookupFunction<_DarwinOpenNative, _DarwinOpen>('open');
  final posixClose = libc.lookupFunction<_DarwinCloseNative, _DarwinClose>(
    'close',
  );
  final posixRead = libc.lookupFunction<_DarwinReadNative, _DarwinRead>('read');
  final posixWrite = libc.lookupFunction<_DarwinWriteNative, _DarwinWrite>(
    'write',
  );
  final tcgetattr = libc
      .lookupFunction<_DarwinTcgetattrNative, _DarwinTcgetattr>('tcgetattr');
  final tcsetattr = libc
      .lookupFunction<_DarwinTcsetattrNative, _DarwinTcsetattr>('tcsetattr');
  final cfmakeraw = libc
      .lookupFunction<_DarwinCfmakerawNative, _DarwinCfmakeraw>('cfmakeraw');
  final cfsetspeed = libc
      .lookupFunction<_DarwinCfsetspeedNative, _DarwinCfsetspeed>('cfsetspeed');
  final ioctlVoid = libc
      .lookupFunction<_DarwinIoctlVoidNative, _DarwinIoctlVoid>('ioctl');
  final ioctlPtr = libc.lookupFunction<_DarwinIoctlPtrNative, _DarwinIoctlPtr>(
    'ioctl',
  );
  final errnoPtr = libc.lookupFunction<_DarwinErrorNative, _DarwinError>(
    '__error',
  );

  var fd = -1;
  Timer? timer;
  var closed = false;
  final buffer = calloc<Uint8>(4096);

  void finish(int code, [String? message]) {
    if (closed) return;
    closed = true;
    timer?.cancel();
    commands.close();
    if (fd >= 0) posixClose(fd);
    calloc.free(buffer);
    if (message != null) {
      output.send(_notice('\r\n[$message]\r\n'));
    }
    output.send(code);
  }

  try {
    final portPath = args[1] as String;
    final baud = args[2] as int;
    final cPath = portPath.toNativeUtf8();
    try {
      fd = posixOpen(cPath, _darwinORdwr | _darwinONoctty | _darwinONonblock);
    } finally {
      calloc.free(cPath);
    }
    if (fd < 0) {
      final err = errnoPtr().value;
      throw StateError(
        currentL10n.couldntOpenItemWindowsGetlasterrorCheck(portPath, err),
      );
    }

    // Best-effort exclusive access so two terminal tabs do not interleave bytes.
    ioctlVoid(fd, _darwinTiocexcl);

    final termios = calloc<Uint8>(_darwinTermiosBytes);
    final speedPtr = calloc<Uint64>();
    try {
      if (tcgetattr(fd, termios) != 0) {
        throw StateError(currentL10n.couldntReadTheSerialPortConfiguration);
      }
      cfmakeraw(termios);
      final flags = termios.cast<Uint64>();
      // c_cflag is at byte offset 16 (index 2 of Uint64). Configure 8N1.
      var cflag = flags[2];
      cflag &= ~(_darwinCsize | _darwinParenb | _darwinCstopb | _darwinCrtscts);
      cflag |= _darwinCs8 | _darwinClocal | _darwinCread;
      flags[2] = cflag;
      // c_cc starts at byte offset 32; non-blocking poll reads immediately.
      termios[32 + _darwinVmin] = 0;
      termios[32 + _darwinVtime] = 0;

      final initialSpeed = _standardBauds.contains(baud) ? baud : 9600;
      cfsetspeed(termios, initialSpeed);
      if (tcsetattr(fd, _darwinTcsanow, termios) != 0) {
        throw StateError(currentL10n.theSerialPortDoesntSupportThis);
      }
      speedPtr.value = baud;
      if (ioctlPtr(fd, _darwinIossiospeed, speedPtr) != 0 &&
          !_standardBauds.contains(baud)) {
        throw StateError(currentL10n.theSerialPortDoesntSupportThis);
      }
    } finally {
      calloc.free(termios);
      calloc.free(speedPtr);
    }

    output.send(_notice('[$portPath · $baud baud · 8N1]\r\n'));

    commands.listen((message) {
      if (closed) return;
      if (message == null) {
        finish(0);
        return;
      }
      final data = message as Uint8List;
      if (data.length > 65536) {
        finish(1, currentL10n.serialInputExceedsTheLimit);
        return;
      }
      final bytes = calloc<Uint8>(data.length.clamp(1, 65536));
      try {
        bytes.asTypedList(data.length).setAll(0, data);
        var offset = 0;
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (offset < data.length) {
          if (DateTime.now().isAfter(deadline)) {
            finish(1, currentL10n.serialWriteTimedOut);
            return;
          }
          final written = posixWrite(fd, bytes + offset, data.length - offset);
          if (written > 0) {
            offset += written;
            continue;
          }
          final err = errnoPtr().value;
          if (written < 0 && (err == _darwinEagain || err == _darwinEintr)) {
            sleep(const Duration(milliseconds: 2));
            continue;
          }
          finish(1, currentL10n.serialWriteFailedOrTheDevice);
          return;
        }
        output.send(['ack', data.length]);
      } finally {
        calloc.free(bytes);
      }
    });

    timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (closed) return;
      for (var i = 0; i < 8; i++) {
        final count = posixRead(fd, buffer, 4096);
        if (count > 0) {
          output.send(Uint8List.fromList(buffer.asTypedList(count)));
          if (count < 4096) break;
          continue;
        }
        if (count == 0) {
          finish(1, currentL10n.serialReadFailedOrTheDevice);
          return;
        }
        final err = errnoPtr().value;
        if (err == _darwinEagain || err == _darwinEintr) break;
        finish(1, currentL10n.serialReadFailedOrTheDevice);
        return;
      }
    });
  } catch (e) {
    finish(
      1,
      e is StateError
          ? e.message.toString()
          : currentL10n.theSerialConsoleFailedToStart,
    );
  }
}

void _windowsSerialWorker(List<dynamic> args) {
  final output = args[0] as SendPort, commands = ReceivePort();
  output.send(commands.sendPort);
  var handle = win.INVALID_HANDLE_VALUE;
  Timer? timer;
  var closed = false;
  final buffer = calloc<Uint8>(4096), count = calloc<Uint32>();
  void finish(int code, [String? message]) {
    if (closed) return;
    closed = true;
    timer?.cancel();
    commands.close();
    if (handle != win.INVALID_HANDLE_VALUE) win.CloseHandle(handle);
    calloc.free(buffer);
    calloc.free(count);
    if (message != null) output.send(_notice('\r\n[$message]\r\n'));
    output.send(code);
  }

  try {
    final name = ('\\\\.\\${args[1]}').toNativeUtf16();
    try {
      handle = win.CreateFile(
        name,
        win.GENERIC_READ | win.GENERIC_WRITE,
        0,
        nullptr,
        win.OPEN_EXISTING,
        0,
        0,
      );
    } finally {
      calloc.free(name);
    }
    if (handle == win.INVALID_HANDLE_VALUE) {
      throw StateError(
        currentL10n.couldntOpenItemWindowsGetlasterrorCheck(
          '${args[1]}',
          win.GetLastError(),
        ),
      );
    }
    final dcb = calloc<win.DCB>(), timeout = calloc<win.COMMTIMEOUTS>();
    try {
      dcb.ref.DCBlength = sizeOf<win.DCB>();
      if (win.GetCommState(handle, dcb) == 0) {
        throw StateError(currentL10n.couldntReadTheSerialPortConfiguration);
      }
      dcb.ref
        ..BaudRate = args[2] as int
        ..bitfield = 1
        ..ByteSize = 8
        ..Parity = 0
        ..StopBits = 0;
      timeout.ref
        ..ReadIntervalTimeout = 0xffffffff
        ..ReadTotalTimeoutMultiplier = 0
        ..ReadTotalTimeoutConstant = 0
        ..WriteTotalTimeoutMultiplier = 0
        ..WriteTotalTimeoutConstant = 1000;
      if (win.SetCommState(handle, dcb) == 0 ||
          win.SetCommTimeouts(handle, timeout) == 0) {
        throw StateError(currentL10n.theSerialPortDoesntSupportThis);
      }
    } finally {
      calloc.free(dcb);
      calloc.free(timeout);
    }
    output.send(_notice('[${args[1]} · ${args[2]} baud · 8N1]\r\n'));
    commands.listen((message) {
      if (closed) return;
      if (message == null) {
        finish(0);
        return;
      }
      final data = message as Uint8List;
      if (data.length > 65536) {
        finish(1, currentL10n.serialInputExceedsTheLimit);
        return;
      }
      final bytes = calloc<Uint8>(data.length);
      try {
        bytes.asTypedList(data.length).setAll(0, data);
        var offset = 0;
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (offset < data.length) {
          if (DateTime.now().isAfter(deadline)) {
            finish(1, currentL10n.serialWriteTimedOut);
            return;
          }
          if (win.WriteFile(
                    handle,
                    bytes + offset,
                    data.length - offset,
                    count,
                    nullptr,
                  ) ==
                  0 ||
              count.value == 0) {
            finish(1, currentL10n.serialWriteFailedOrTheDevice);
            return;
          }
          offset += count.value;
        }
        output.send(['ack', data.length]);
      } finally {
        calloc.free(bytes);
      }
    });
    timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (closed) return;
      if (win.ReadFile(handle, buffer, 4096, count, nullptr) == 0) {
        finish(1, currentL10n.serialReadFailedOrTheDevice);
        return;
      }
      if (count.value > 0)
        output.send(Uint8List.fromList(buffer.asTypedList(count.value)));
    });
  } catch (e) {
    finish(
      1,
      e is StateError
          ? e.message.toString()
          : currentL10n.theSerialConsoleFailedToStart,
    );
  }
}

// Linux serial through glibc termios (x86_64 and aarch64 share the generic
// layout: four 32-bit flag words, c_line at 16, c_cc[32] at 17, c_ispeed at
// 52, c_ospeed at 56; 60 bytes). The constants are the asm-generic values
// used by both architectures.
const _linuxORdwr = 0x0002;
const _linuxONoctty = 0x0100;
const _linuxONonblock = 0x0800;
const _linuxCsize = 0x0030;
const _linuxCs8 = 0x0030;
const _linuxCstopb = 0x0040;
const _linuxCread = 0x0080;
const _linuxParenb = 0x0100;
const _linuxClocal = 0x0800;
const _linuxCrtscts = 0x80000000;
const _linuxIxany = 0x0800;
const _linuxIxoff = 0x1000;
const _linuxIxon = 0x0400;
const _linuxCcOffset = 17;
const _linuxVtime = 5;
const _linuxVmin = 6;
const _linuxTcsanow = 0;
const _linuxTiocexcl = 0x540C;
const _linuxEagain = 11;
const _linuxEintr = 4;
const _linuxTermiosBytes = 64;

/// `Bnnn` speed constants of Linux (asm-generic termbits) for the standard
/// rates; null for a rate the classic termios interface cannot set.
@visibleForTesting
int? linuxSerialSpeed(int baud) => const {
  50: 0x01,
  75: 0x02,
  110: 0x03,
  134: 0x04,
  150: 0x05,
  200: 0x06,
  300: 0x07,
  600: 0x08,
  1200: 0x09,
  1800: 0x0a,
  2400: 0x0b,
  4800: 0x0c,
  9600: 0x0d,
  19200: 0x0e,
  38400: 0x0f,
  57600: 0x1001,
  115200: 0x1002,
  230400: 0x1003,
  460800: 0x1004,
  500000: 0x1005,
  576000: 0x1006,
  921600: 0x1007,
  1000000: 0x1008,
  1152000: 0x1009,
  1500000: 0x100a,
  2000000: 0x100b,
  2500000: 0x100c,
  3000000: 0x100d,
  3500000: 0x100e,
  4000000: 0x100f,
}[baud];

typedef _LinuxReadNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _LinuxRead = int Function(int, Pointer<Uint8>, int);
typedef _LinuxWriteNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _LinuxWrite = int Function(int, Pointer<Uint8>, int);
typedef _LinuxTcgetattrNative = Int32 Function(Int32, Pointer<Uint8>);
typedef _LinuxTcgetattr = int Function(int, Pointer<Uint8>);
typedef _LinuxTcsetattrNative = Int32 Function(Int32, Int32, Pointer<Uint8>);
typedef _LinuxTcsetattr = int Function(int, int, Pointer<Uint8>);
typedef _LinuxCfmakerawNative = Void Function(Pointer<Uint8>);
typedef _LinuxCfmakeraw = void Function(Pointer<Uint8>);
typedef _LinuxCfsetspeedNative = Int32 Function(Pointer<Uint8>, Uint32);
typedef _LinuxCfsetspeed = int Function(Pointer<Uint8>, int);
typedef _LinuxIoctlNative = Int32 Function(Int32, UnsignedLong, VarArgs<()>);
typedef _LinuxIoctl = int Function(int, int);
typedef _LinuxErrnoNative = Pointer<Int32> Function();
typedef _LinuxErrno = Pointer<Int32> Function();

void _linuxSerialWorker(List<dynamic> args) {
  final output = args[0] as SendPort, commands = ReceivePort();
  output.send(commands.sendPort);
  var fd = -1;
  Timer? timer;
  var closed = false;
  final buffer = calloc<Uint8>(4096);
  late final _PosixClose posixClose;

  void finish(int code, [String? message]) {
    if (closed) return;
    closed = true;
    timer?.cancel();
    commands.close();
    if (fd >= 0) posixClose(fd);
    calloc.free(buffer);
    if (message != null) output.send(_notice('\r\n[$message]\r\n'));
    output.send(code);
  }

  try {
    if (Abi.current() != Abi.linuxX64 && Abi.current() != Abi.linuxArm64) {
      throw StateError(currentL10n.theComSerialConsoleRequiresThe);
    }
    final libc = DynamicLibrary.process();
    final posixOpen = libc.lookupFunction<_PosixOpenNative, _PosixOpen>(
      'open',
    );
    posixClose = libc.lookupFunction<_PosixCloseNative, _PosixClose>('close');
    final isatty = libc.lookupFunction<_PosixIsattyNative, _PosixIsatty>(
      'isatty',
    );
    final posixRead = libc.lookupFunction<_LinuxReadNative, _LinuxRead>(
      'read',
    );
    final posixWrite = libc.lookupFunction<_LinuxWriteNative, _LinuxWrite>(
      'write',
    );
    final tcgetattr = libc
        .lookupFunction<_LinuxTcgetattrNative, _LinuxTcgetattr>('tcgetattr');
    final tcsetattr = libc
        .lookupFunction<_LinuxTcsetattrNative, _LinuxTcsetattr>('tcsetattr');
    final cfmakeraw = libc
        .lookupFunction<_LinuxCfmakerawNative, _LinuxCfmakeraw>('cfmakeraw');
    final cfsetispeed = libc
        .lookupFunction<_LinuxCfsetspeedNative, _LinuxCfsetspeed>(
          'cfsetispeed',
        );
    final cfsetospeed = libc
        .lookupFunction<_LinuxCfsetspeedNative, _LinuxCfsetspeed>(
          'cfsetospeed',
        );
    final ioctl = libc.lookupFunction<_LinuxIoctlNative, _LinuxIoctl>('ioctl');
    final errno = libc.lookupFunction<_LinuxErrnoNative, _LinuxErrno>(
      '__errno_location',
    );

    final portPath = args[1] as String;
    final baud = args[2] as int;
    final speed = linuxSerialSpeed(baud);
    if (speed == null) {
      throw StateError(currentL10n.theSerialPortDoesntSupportThis);
    }
    final cPath = portPath.toNativeUtf8();
    try {
      // O_NOCTTY: never become the controlling terminal; O_NONBLOCK: do not
      // wait for carrier, and reads below never block the isolate.
      fd = posixOpen(cPath, _linuxORdwr | _linuxONoctty | _linuxONonblock);
    } finally {
      calloc.free(cPath);
    }
    if (fd < 0) {
      final err = errno().value;
      throw StateError(
        currentL10n.couldntOpenItemWindowsGetlasterrorCheck(portPath, err),
      );
    }
    // Only terminal devices: a regular file, pipe or socket stops here.
    if (isatty(fd) != 1) {
      throw StateError(currentL10n.couldntReadTheSerialPortConfiguration);
    }
    // Best-effort exclusive access so two tabs never interleave bytes.
    ioctl(fd, _linuxTiocexcl);

    final termios = calloc<Uint8>(_linuxTermiosBytes);
    try {
      if (tcgetattr(fd, termios) != 0) {
        throw StateError(currentL10n.couldntReadTheSerialPortConfiguration);
      }
      cfmakeraw(termios);
      final words = termios.cast<Uint32>();
      // c_iflag: no software flow control.
      words[0] = words[0] & ~(_linuxIxon | _linuxIxoff | _linuxIxany);
      // c_cflag: 8N1, receiver on, modem control lines ignored, no RTS/CTS.
      var cflag = words[2];
      cflag &= ~(_linuxCsize | _linuxParenb | _linuxCstopb | _linuxCrtscts);
      cflag |= _linuxCs8 | _linuxClocal | _linuxCread;
      words[2] = cflag;
      // VMIN 1 / VTIME 0 with O_NONBLOCK: an empty read is EAGAIN, and a
      // read of 0 bytes means the line hung up.
      termios[_linuxCcOffset + _linuxVmin] = 1;
      termios[_linuxCcOffset + _linuxVtime] = 0;
      if (cfsetispeed(termios, speed) != 0 ||
          cfsetospeed(termios, speed) != 0 ||
          tcsetattr(fd, _linuxTcsanow, termios) != 0) {
        throw StateError(currentL10n.theSerialPortDoesntSupportThis);
      }
    } finally {
      calloc.free(termios);
    }

    output.send(_notice('[$portPath · $baud baud · 8N1]\r\n'));

    commands.listen((message) {
      if (closed) return;
      if (message == null) {
        finish(0);
        return;
      }
      final data = message as Uint8List;
      if (data.length > 65536) {
        finish(1, currentL10n.serialInputExceedsTheLimit);
        return;
      }
      final bytes = calloc<Uint8>(data.length.clamp(1, 65536));
      try {
        bytes.asTypedList(data.length).setAll(0, data);
        var offset = 0;
        final deadline = DateTime.now().add(const Duration(seconds: 2));
        while (offset < data.length) {
          if (DateTime.now().isAfter(deadline)) {
            finish(1, currentL10n.serialWriteTimedOut);
            return;
          }
          final written = posixWrite(fd, bytes + offset, data.length - offset);
          if (written > 0) {
            offset += written;
            continue;
          }
          final err = errno().value;
          if (written < 0 && (err == _linuxEagain || err == _linuxEintr)) {
            sleep(const Duration(milliseconds: 2));
            continue;
          }
          finish(1, currentL10n.serialWriteFailedOrTheDevice);
          return;
        }
        output.send(['ack', data.length]);
      } finally {
        calloc.free(bytes);
      }
    });

    timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (closed) return;
      for (var i = 0; i < 8; i++) {
        final count = posixRead(fd, buffer, 4096);
        if (count > 0) {
          output.send(Uint8List.fromList(buffer.asTypedList(count)));
          if (count < 4096) break;
          continue;
        }
        if (count == 0) {
          finish(1, currentL10n.serialReadFailedOrTheDevice);
          return;
        }
        final err = errno().value;
        if (err == _linuxEagain || err == _linuxEintr) break;
        finish(1, currentL10n.serialReadFailedOrTheDevice);
        return;
      }
    });
  } catch (e) {
    finish(
      1,
      e is StateError
          ? e.message.toString()
          : currentL10n.theSerialConsoleFailedToStart,
    );
  }
}
