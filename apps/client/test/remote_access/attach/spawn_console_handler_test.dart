// spawn.console, list.serial_ports and session.end on the target (protocol
// §14.5–§14.7, design §7.7): strong tier only, exact serial port match,
// SERIAL_BUSY, at most 8 spawned sessions, the 30 min detached TTL, focus
// conversion, Remote Access off, and session.end for the spawner only.
import 'dart:async';

import 'package:aterm_client/remote_access/attach/serial_ports_handler.dart';
import 'package:aterm_client/remote_access/attach/session_end_handler.dart';
import 'package:aterm_client/remote_access/attach/spawn_console_handler.dart';
import 'package:aterm_client/remote_access/attach/terminal_attach_handler.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/attach_fakes.dart';

Matcher _code(String code) =>
    throwsA(isA<RemoteAccessException>().having((e) => e.code, 'code', code));

const _shell = {
  'kind': RemoteChannelKind.spawnConsole,
  'shell': true,
  'columns': 100,
  'rows': 30,
  'window': 262144,
};

Map<String, Object?> _serial(String port, {int baud = 115200}) => {
  'kind': RemoteChannelKind.spawnConsole,
  'serial': {'port': port, 'baud': baud},
  'columns': 100,
  'rows': 30,
  'window': 262144,
};

Map<String, Object?> _end(String session) => {
  'kind': RemoteChannelKind.sessionEnd,
  'session_id': session,
  'window': 4096,
};

void main() {
  late FakeAttachHost host;
  late RemoteTerminalAttachments attachments;
  late SpawnConsoleHandler spawn;
  late SessionEndHandler end;
  late SerialPortsHandler list;

  setUp(() {
    host = FakeAttachHost();
    attachments = RemoteTerminalAttachments(host: host);
    spawn = SpawnConsoleHandler(attachments);
    end = SessionEndHandler(attachments);
    list = SerialPortsHandler(attachments);
  });

  tearDown(() => attachments.dispose());

  group('spawn.console', () {
    test('a shell: new session, controller "you", spawned_by the '
        'requester', () async {
      final channel = await loopOpen(spawn, _shell);
      final id = channel.info['session_id']! as String;
      expect(channel.info['controller'], 'you');
      expect(channel.info['protocol'], 'console');
      expect(attachments.spawnedBy(id), 'dev-b');
      expect(host.spawnRequests.single.serialPort, isNull);
      // Spawned tabs are hidden on A: the requester's size applies.
      expect(host.sessions[id]!.resizes, [(100, 30)]);
    });

    test('refused for the limited tier and malformed requests', () async {
      await expectLater(
        spawn.accept(inboundOpen(_shell, tier: RemoteRequesterTier.limited)),
        _code(RemoteErrorCode.featureOff),
      );
      await expectLater(
        spawn.accept(
          inboundOpen(_serial('COM3'), tier: RemoteRequesterTier.limited),
        ),
        _code(RemoteErrorCode.featureOff),
      );
      for (final bad in <Map<String, Object?>>[
        {'kind': RemoteChannelKind.spawnConsole},
        {..._shell, 'serial': _serial('COM3')['serial']},
        {..._shell, 'shell': 'yes'},
        _serial('COM3', baud: 49),
        _serial('COM3', baud: 4000001),
        {..._serial('COM3'), 'serial': 'COM3'},
        {..._shell, 'columns': 0},
      ]) {
        await expectLater(
          spawn.accept(inboundOpen(bad)),
          _code(RemoteErrorCode.protocolError),
          reason: '$bad',
        );
      }
      expect(host.spawnRequests, isEmpty);
    });

    test('CONSOLE_UNSUPPORTED without a shell or serial here', () async {
      host.shellSupported = false;
      await expectLater(
        spawn.accept(inboundOpen(_shell)),
        _code(RemoteErrorCode.consoleUnsupported),
      );
      host.serialSupported = false;
      await expectLater(
        spawn.accept(inboundOpen(_serial('COM3'))),
        _code(RemoteErrorCode.consoleUnsupported),
      );
    });

    test('a serial port must exactly match an available, unopened, real '
        'serial device of the current list', () async {
      host.ports = [
        port('/dev/ttyUSB0'),
        port('/dev/ttyUSB1', busy: true),
        port('usb:0403:6001', available: false),
        port('/dev/ttyS4'),
      ];
      host.usablePorts = {'/dev/ttyUSB0', '/dev/ttyUSB1', 'usb:0403:6001'};
      for (final path in [
        '/dev/ttyUSB0/../sda',
        '/dev/ttyusb0',
        '/etc/passwd',
        '/dev/pts/3',
        '/tmp/regular-file',
        'COM3',
        // Listed but not a terminal device (a regular file, FIFO, …).
        '/dev/ttyS4',
        // An Android adapter without USB access: never prompted for.
        'usb:0403:6001',
      ]) {
        await expectLater(
          spawn.accept(inboundOpen(_serial(path))),
          _code(RemoteErrorCode.serialUnavailable),
          reason: path,
        );
      }
      await expectLater(
        spawn.accept(inboundOpen(_serial('/dev/ttyUSB1'))),
        _code(RemoteErrorCode.serialBusy),
      );
      expect(host.spawnRequests, isEmpty);
      final channel = await loopOpen(
        spawn,
        _serial('/dev/ttyUSB0', baud: 9600),
      );
      expect(channel.info['protocol'], 'serial');
      expect(host.spawnRequests.single.serialPort, '/dev/ttyUSB0');
      expect(host.spawnRequests.single.baudRate, 9600);
    });

    test(
      'two spawns racing for one port: the second gets SERIAL_BUSY',
      () async {
        host.ports = [port('COM3')];
        host.usablePorts = {'COM3'};
        final first = spawn.accept(inboundOpen(_serial('COM3')));
        final second = spawn.accept(
          inboundOpen(_serial('COM3'), requester: 'dev-c'),
        );
        await expectLater(second, _code(RemoteErrorCode.serialBusy));
        await first;
        expect(host.spawnRequests, hasLength(1));
      },
    );

    test('a console that cannot start leaves nothing registered', () async {
      host.spawnError = const RemoteAccessException(
        RemoteErrorCode.serialUnavailable,
      );
      host.ports = [port('COM3')];
      host.usablePorts = {'COM3'};
      await expectLater(
        spawn.accept(inboundOpen(_serial('COM3'))),
        _code(RemoteErrorCode.serialUnavailable),
      );
      expect(attachments.spawnedCount, 0);
    });

    test('at most 8 spawned sessions', () async {
      for (var i = 0; i < 8; i++) {
        await loopOpen(spawn, _shell, requester: 'dev-$i');
      }
      await expectLater(
        spawn.accept(inboundOpen(_shell, requester: 'dev-9')),
        _code(RemoteErrorCode.channelLimit),
      );
    });
  });

  group('spawned session lifetime', () {
    test('survives link loss, can be reattached, and ends 30 min after the '
        'last viewer left', () {
      fakeAsync((async) {
        late RemoteChannel channel;
        late TestChannel target;
        loopOpen(
          spawn,
          _shell,
          onTarget: (t) => target = t,
        ).then((c) => channel = c);
        async.flushMicrotasks();
        final id = channel.info['session_id']! as String;
        target.drop();
        async.flushMicrotasks();
        expect(attachments.spawnDetached(id), isTrue);
        async.elapse(const Duration(minutes: 29));
        expect(host.sessions, contains(id));
        // Reattach within the TTL: the clock stops.
        final attach = TerminalAttachHandler(attachments);
        late RemoteChannel again;
        loopOpen(attach, {
          'kind': RemoteChannelKind.attachTerminal,
          'session_id': id,
          'mode': 'control',
          'window': 262144,
        }).then((c) => again = c);
        async.flushMicrotasks();
        expect(attachments.spawnDetached(id), isFalse);
        async.elapse(const Duration(hours: 1));
        expect(host.sessions, contains(id));
        again.close(RemoteAttachCloseCode.detached);
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 29, seconds: 59));
        expect(host.sessions, contains(id));
        async.elapse(const Duration(seconds: 2));
        expect(host.closedSessions, [id]);
        expect(attachments.spawnedBy(id), isNull);
      });
    });

    test('focused by A\'s user it becomes an ordinary tab', () {
      fakeAsync((async) {
        late RemoteChannel channel;
        loopOpen(spawn, _shell).then((c) => channel = c);
        async.flushMicrotasks();
        final id = channel.info['session_id']! as String;
        channel.close(RemoteAttachCloseCode.detached);
        async.flushMicrotasks();
        host.focusedSessionId = id;
        host.changed();
        expect(attachments.spawnedBy(id), isNull);
        async.elapse(const Duration(hours: 2));
        expect(host.closedSessions, isEmpty);
        Object? error;
        end.accept(inboundOpen(_end(id))).catchError((Object e) {
          error = e;
          return Future<RemoteChannelAcceptance>.error(e);
        }).ignore();
        async.flushMicrotasks();
        expect(
          error,
          isA<RemoteAccessException>().having(
            (e) => e.code,
            'code',
            RemoteErrorCode.sessionNotFound,
          ),
        );
      });
    });

    test('Remote Access off keeps spawned sessions as ordinary tabs', () {
      fakeAsync((async) {
        late RemoteChannel channel;
        late TestChannel target;
        loopOpen(
          spawn,
          _shell,
          onTarget: (t) => target = t,
        ).then((c) => channel = c);
        async.flushMicrotasks();
        final id = channel.info['session_id']! as String;
        // The core closes the links; AppController converts the sessions.
        target.drop(RemoteErrorCode.remoteAccessOff);
        attachments.convertAllSpawned();
        async.elapse(const Duration(hours: 2));
        expect(host.sessions, contains(id));
        expect(host.closedSessions, isEmpty);
        expect(attachments.spawnedCount, 0);
      });
    });

    test('a spawned console that is closed on A is forgotten', () async {
      final channel = await loopOpen(spawn, _shell);
      final id = channel.info['session_id']! as String;
      await host.closeSession(id);
      expect(attachments.spawnedBy(id), isNull);
    });
  });

  group('session.end', () {
    test('only the spawner may end it; others get SESSION_NOT_FOUND', () async {
      final channel = await loopOpen(spawn, _shell, requester: 'dev-b');
      final id = channel.info['session_id']! as String;
      host.add(FakeSession('local-tab'));
      await expectLater(
        end.accept(inboundOpen(_end(id), requester: 'dev-c')),
        _code(RemoteErrorCode.sessionNotFound),
      );
      await expectLater(
        end.accept(inboundOpen(_end('local-tab'))),
        _code(RemoteErrorCode.sessionNotFound),
      );
      await expectLater(
        end.accept(inboundOpen(_end(id), tier: RemoteRequesterTier.limited)),
        _code(RemoteErrorCode.featureOff),
      );
      expect(host.closedSessions, isEmpty);
      final ending = await loopOpen(end, _end(id));
      expect(await ending.done, RemoteAttachCloseCode.closed);
      expect(host.closedSessions, [id]);
      expect(await channel.done, RemoteAttachCloseCode.ended);
    });
  });

  group('list.serial_ports', () {
    test('ports with available and busy, then CLOSE closed; allowed for '
        'the limited tier', () async {
      host.ports = [
        port('/dev/ttyUSB0', busy: true),
        port('usb:0403:6001', available: false),
      ];
      final channel = await loopOpen(list, const {
        'kind': RemoteChannelKind.listSerialPorts,
        'window': 65536,
      }, tier: RemoteRequesterTier.limited);
      expect(channel.info['ports'], [
        {
          'path': '/dev/ttyUSB0',
          'label': '/dev/ttyUSB0',
          'available': true,
          'busy': true,
        },
        {
          'path': 'usb:0403:6001',
          'label': 'usb:0403:6001',
          'available': false,
          'busy': false,
        },
      ]);
      expect(await channel.done, RemoteAttachCloseCode.closed);
    });

    test('at most 64 ports', () async {
      host.ports = [for (var i = 0; i < 100; i++) port('/dev/ttyUSB$i')];
      final channel = await loopOpen(list, const {
        'kind': RemoteChannelKind.listSerialPorts,
        'window': 65536,
      });
      expect(channel.info['ports'] as List, hasLength(64));
    });
  });
}
