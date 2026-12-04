// Serial over remote attach, byte-exact (design §9, §23): a socat pty pair
// stands in for a cable. A opens one end with the real Linux serial Console
// (spawned for C, and as A's own tab that C attaches to); the test drives
// the other end. All 256 byte values must arrive unchanged both ways.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/console/local_console.dart';
import 'package:aterm_client/console/serial_console_io.dart' as serial;
import 'package:aterm_client/remote_access/attach/remote_pane_state.dart';
import 'package:aterm_client/remote_access/attach/serial_ports_handler.dart';
import 'package:aterm_client/remote_access/attach/session_end_handler.dart';
import 'package:aterm_client/remote_access/attach/spawn_console_handler.dart';
import 'package:aterm_client/remote_access/attach/terminal_attach_client.dart';
import 'package:aterm_client/remote_access/attach/terminal_attach_handler.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import '../../support/l10n_fixture.dart';
import 'support/attach_fakes.dart';
import 'support/socat_pair.dart';

Future<List<int>> _collect(Stream<Uint8List> stream, int count) async {
  final out = <int>[];
  final done = Completer<void>();
  final subscription = stream.listen((chunk) {
    out.addAll(chunk);
    if (out.length >= count && !done.isCompleted) done.complete();
  });
  try {
    await done.future.timeout(const Duration(seconds: 10));
  } finally {
    await subscription.cancel();
  }
  return out;
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<AppController> _app(List<ClientDatabase> databases) async {
  final database = ClientDatabase.forTesting(NativeDatabase.memory());
  databases.add(database);
  return AppController(
    sodium: await SodiumSumoInit.init(),
    database: database,
    secureStore: ClientSecureStore(),
  )..stage = ClientStage.workspace;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppLocaleFixture('en');
  final skip = SocatPtyPair.available ? false : 'socat is not installed';
  late SocatPtyPair pair;
  late AppController a, c;
  late LocalConsole cable;
  late StringBuffer cableText;
  final databases = <ClientDatabase>[];

  setUp(() async {
    if (!SocatPtyPair.available) return;
    RemoteTerminalPanes.instance.reset();
    pair = await SocatPtyPair.start();
    a = await _app(databases);
    c = await _app(databases);
    final attachments = a.remoteTerminalAttachments;
    final handlers = <String, RemoteChannelHandler>{
      for (final handler in <RemoteChannelHandler>[
        TerminalAttachHandler(attachments),
        SpawnConsoleHandler(attachments),
        SerialPortsHandler(attachments),
        SessionEndHandler(attachments),
      ])
        handler.kind: handler,
    };
    c.remoteOpenChannelForTesting = (target, open, {pinPrompt, cancel}) =>
        loopOpen(handlers[open['kind']]!, open, requester: 'dev-c');
    serial.serialPortsIncludePtyForTesting = true;
    // The test's end of the cable.
    cable = serial.openSerialConsole(pair.second, baudRate: 115200);
    cableText = StringBuffer();
    unawaited(cable.output.forEach(cableText.write));
  });

  tearDown(() async {
    if (!SocatPtyPair.available) return;
    serial.serialPortsIncludePtyForTesting = false;
    for (final app in [a, c]) {
      await app.disconnectAllTerminalTabs();
      app.dispose();
    }
    for (final database in databases) {
      await database.close();
    }
    databases.clear();
    await cable.close();
    await pair.close();
    RemoteTerminalPanes.instance.reset();
  });

  Future<void> roundTrip(RemoteAttachedConsole remote) async {
    final cableRaw = cable as LocalConsoleRawBytes;
    final all = Uint8List.fromList(List<int>.generate(256, (i) => i));
    // Both serial workers print their banner once the port is open and raw.
    final local = a.terminalTabs.single;
    String screen() => [
      for (var i = 0; i < local.terminal.buffer.lines.length; i++)
        local.terminal.buffer.lines[i].toString(),
    ].join();
    await _until(
      () => cableText.toString().contains('8N1') && screen().contains('8N1'),
    );
    final toRemote = _collect(remote.rawOutput, 256);
    cableRaw.inputBytes(all);
    expect(await toRemote, all);
    final toCable = _collect(cableRaw.rawOutput, 256);
    remote.inputBytes(all);
    expect(await toCable, all);
  }

  test('spawned on A for C', () async {
    final ports = await c.listRemoteSerialPorts('dev-a');
    expect(ports.map((p) => p.path), contains(pair.first));
    final tabId = (await c.openRemoteConsole(
      'dev-a',
      serialPort: pair.first,
      baudRate: 115200,
    ))!;
    final remote = c.terminalTabFor(tabId)!.console! as RemoteAttachedConsole;
    expect(remote.raw, isTrue);
    expect(remote.protocol, RemoteSessionProtocol.serial);
    final spawned = a.terminalTabFor(
      c.terminalTabFor(tabId)!.remote!.sessionId,
    )!;
    expect(spawned.consoleSerialPort, pair.first);
    expect(spawned.state, 'connected');
    await roundTrip(remote);
  }, skip: skip);

  test('A\'s own serial tab, attached by C', () async {
    await a.openConsoleTab(serialPort: pair.first, baudRate: 115200);
    final local = a.terminalTabs.single;
    expect(local.state, 'connected');
    final tabId = (await c.openRemoteSession(
      const RemoteTargetRef('dev-a'),
      RemoteSessionInfo(
        sessionId: local.id,
        protocol: RemoteSessionProtocol.serial,
        kind: RemoteSessionKind.console,
        state: RemoteSessionState.connected,
        attachable: true,
        via: RemoteSessionVia.local,
        startedAt: DateTime.utc(2026, 12, 4),
      ),
      control: true,
    ))!;
    final remote = c.terminalTabFor(tabId)!.console! as RemoteAttachedConsole;
    expect(remote.control.value.holding, isTrue);
    await roundTrip(remote);
    // Busy while A's tab has it open.
    await expectLater(
      c.openRemoteConsole('dev-a', serialPort: pair.first),
      throwsA(
        isA<RemoteAccessException>().having(
          (e) => e.code,
          'code',
          RemoteErrorCode.serialBusy,
        ),
      ),
    );
  }, skip: skip);

  test('/dev/pts without the test switch, and a regular file, are '
      'SERIAL_UNAVAILABLE', () async {
    serial.serialPortsIncludePtyForTesting = false;
    final file = File(
      '${(await Directory.systemTemp.createTemp('ra-serial-')).path}/ttyUSB0',
    )..writeAsStringSync('not a tty');
    for (final path in [pair.first, file.path, '/dev/null']) {
      await expectLater(
        c.openRemoteConsole('dev-a', serialPort: path),
        throwsA(
          isA<RemoteAccessException>().having(
            (e) => e.code,
            'code',
            RemoteErrorCode.serialUnavailable,
          ),
        ),
        reason: path,
      );
    }
    expect(a.terminalTabs, isEmpty);
    file.parent.deleteSync(recursive: true);
  }, skip: skip);
}
