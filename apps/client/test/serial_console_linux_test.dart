// Linux serial Console (design §9, §11, §23, review #34/#35): device path
// rules, termios open on a socat pty pair, byte-exact raw bytes, and the
// local console picker on Linux.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/console/local_console.dart';
import 'package:aterm_client/console/serial_console_io.dart' as serial;
import 'package:aterm_client/domain/quick_connect.dart';
import 'package:flutter_test/flutter_test.dart';

import 'remote_access/attach/support/socat_pair.dart';
import 'support/l10n_fixture.dart';

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<List<int>> _collect(
  Stream<Uint8List> stream,
  int count, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final out = <int>[];
  final done = Completer<void>();
  final subscription = stream.listen((chunk) {
    out.addAll(chunk);
    if (out.length >= count && !done.isCompleted) done.complete();
  });
  try {
    await done.future.timeout(timeout);
  } finally {
    await subscription.cancel();
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppLocaleFixture('en');

  tearDown(() => serial.serialPortsIncludePtyForTesting = false);

  group('device path rules', () {
    test('Linux serial paths: tty drivers and by-id only', () {
      for (final path in [
        '/dev/ttyS0',
        '/dev/ttyUSB0',
        '/dev/ttyACM12',
        '/dev/ttyAMA0',
        '/dev/serial/by-id/usb-FTDI_FT232R_USB_UART_A50285BI-if00-port0',
      ]) {
        expect(isLinuxSerialDevicePath(path), isTrue, reason: path);
      }
      for (final path in [
        '/dev/pts/3',
        '/dev/tty',
        '/dev/tty0',
        '/dev/sda',
        '/dev/null',
        '/etc/passwd',
        '/dev/ttyUSB0/../sda',
        '/dev/serial/by-id/../../sda',
        '/dev/ttyUSB',
        'ttyUSB0',
      ]) {
        expect(isLinuxSerialDevicePath(path), isFalse, reason: path);
      }
      expect(
        isLinuxSerialDevicePath('/dev/pts/3', includePseudoTerminals: true),
        isTrue,
      );
    });

    test('Windows: only COMn or \\\\.\\COMn', () {
      expect(normalizeWindowsSerialPort('COM3'), 'COM3');
      expect(normalizeWindowsSerialPort('com12'), 'COM12');
      expect(normalizeWindowsSerialPort(r'\\.\COM7'), 'COM7');
      for (final port in [
        'COM0',
        'COM',
        r'\\.\PhysicalDrive0',
        r'\\.\pipe\x',
        r'\\?\COM3',
        r'C:\COM3',
        'COM3 ',
        'NUL',
        'LPT1',
        r'\\.\COM3\x',
        'COM12345',
      ]) {
        expect(normalizeWindowsSerialPort(port), isNull, reason: port);
      }
    });

    test('Linux speeds map to Bnnn constants; odd rates are refused', () {
      expect(serial.linuxSerialSpeed(9600), 0x0d);
      expect(serial.linuxSerialSpeed(115200), 0x1002);
      expect(serial.linuxSerialSpeed(4000000), 0x100f);
      expect(serial.linuxSerialSpeed(12345), isNull);
    });

    test('quick connect accepts Linux serial ports but never a pty', () {
      final request = QuickConnectRequest.parse(
        'console /dev/ttyUSB0 -b 9600',
      )!;
      expect(request.kind, QuickConnectKind.serial);
      expect(request.address, '/dev/ttyUSB0');
      expect(request.baudRate, 9600);
      expect(
        QuickConnectRequest.parse(
          'console /dev/serial/by-id/usb-1a86_USB2.0-Ser_-if00-port0',
        )!.address,
        '/dev/serial/by-id/usb-1a86_USB2.0-Ser_-if00-port0',
      );
      expect(
        () => QuickConnectRequest.parse('console /dev/pts/3'),
        throwsFormatException,
      );
      expect(
        () => QuickConnectRequest.parse('console /dev/sda'),
        throwsFormatException,
      );
    });

    test('openSerialConsole refuses a pty without the test switch, a '
        'regular file and an odd speed', () async {
      final file = File(
        '${(await Directory.systemTemp.createTemp('ra-serial-')).path}/x',
      )..writeAsStringSync('not a tty');
      expect(
        () => serial.openSerialConsole('/dev/pts/0'),
        throwsFormatException,
      );
      expect(() => serial.openSerialConsole(file.path), throwsFormatException);
      expect(
        () => serial.openSerialConsole('/dev/ttyUSB0', baudRate: 12345),
        throwsFormatException,
      );
      file.parent.deleteSync(recursive: true);
    });

    test(
      'probe: regular files, /dev/null and FIFOs are not terminals',
      () async {
        final directory = await Directory.systemTemp.createTemp('ra-probe-');
        final file = File('${directory.path}/file')..writeAsStringSync('x');
        final fifo = '${directory.path}/fifo';
        Process.runSync('mkfifo', [fifo]);
        expect(serial.probeSerialDevice(file.path), isFalse);
        expect(serial.probeSerialDevice('/dev/null'), isFalse);
        expect(serial.probeSerialDevice(fifo), isFalse);
        expect(serial.probeSerialDevice(directory.path), isFalse);
        expect(serial.probeSerialDevice('${directory.path}/missing'), isFalse);
        directory.deleteSync(recursive: true);
      },
    );
  });

  test('Linux has the serial Console', () {
    expect(serialConsoleSupported, isTrue);
  });

  group('socat pty pair', () {
    late SocatPtyPair pair;

    setUp(() async {
      pair = await SocatPtyPair.start();
    });

    tearDown(() async {
      await pair.close();
    });

    test('the local console picker lists Linux ports (pts only with the '
        'test switch)', () async {
      final without = await availableDesktopSerialPorts();
      expect(without, isNot(contains(pair.first)));
      expect(without.every((port) => isLinuxSerialDevicePath(port)), isTrue);
      serial.serialPortsIncludePtyForTesting = true;
      final ports = await availableDesktopSerialPorts();
      expect(ports, containsAll([pair.first, pair.second]));
      expect(serial.probeSerialDevice(pair.first), isTrue);
    }, skip: SocatPtyPair.available ? false : 'socat is not installed');

    test('round-trips all 256 byte values byte-exact both ways', () async {
      serial.serialPortsIncludePtyForTesting = true;
      final a = serial.openSerialConsole(pair.first, baudRate: 115200);
      final b = serial.openSerialConsole(pair.second, baudRate: 115200);
      final text = StringBuffer(), textB = StringBuffer();
      final textSubscription = a.output.listen(text.write);
      final rawA = a as LocalConsoleRawBytes;
      final rawB = b as LocalConsoleRawBytes;
      unawaited(b.output.forEach(textB.write));
      // Both workers print their banner once the port is open and raw.
      await _until(() => '$text$textB'.split('8N1').length == 3);
      final bytes = Uint8List.fromList(allByteValues());

      final toA = _collect(rawA.rawOutput, 256);
      rawB.inputBytes(bytes);
      expect(await toA, bytes);

      final toB = _collect(rawB.rawOutput, 256);
      rawA.inputBytes(bytes);
      expect(await toB, bytes);

      // The banner is shown but never part of the raw bytes.
      expect(text.toString(), contains('${pair.first} · 115200 baud · 8N1'));
      final history = rawA.rawHistory();
      expect(history.bytes, bytes);
      expect(history.sequence, rawA.rawSequence);
      await textSubscription.cancel();
      await a.close();
      await b.close();
    }, skip: SocatPtyPair.available ? false : 'socat is not installed');
  });
}
