import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'dart:async';

import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/terminal/live_terminal_window_contract.dart';
import 'package:aterm_client/terminal/moved_tab.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:xterm/xterm.dart';

import 'support/fake_local_console.dart';
import 'support/l10n_fixture.dart';

/// The window's end of a moved tab, without a socket: records what the
/// workspace does with it. Like the real client, ending it from here
/// ([requestUserClose], [close]) also ends the mirror ([done]).
class _FakeMovedClient extends LiveTerminalWindowClient {
  _FakeMovedClient({this.title = 'web-01', this.hostId, this.replay = ''});

  @override
  final String title;
  @override
  final String? hostId;

  /// What the session printed before the tab was moved.
  final String replay;
  @override
  bool connected = true;
  @override
  bool historyTruncated = false;
  @override
  bool canOpenFiles = false;

  final _done = Completer<void>();
  final attached = <Terminal>[];
  final inputs = <String>[];
  final resizes = <(int, int)>[];
  int confirmReadyCalls = 0, closeCalls = 0, userCloseCalls = 0;

  /// The window the tab came from ended the mirror.
  void endMirror() {
    connected = false;
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;
  @override
  void attach(Terminal terminal) {
    attached.add(terminal);
    if (replay.isNotEmpty) terminal.write(replay);
  }

  @override
  void input(String text) => inputs.add(text);
  @override
  void resize(
    int columns,
    int rows, [
    int pixelWidth = 0,
    int pixelHeight = 0,
  ]) => resizes.add((columns, rows));
  @override
  void confirmReady() => confirmReadyCalls++;
  @override
  void openFiles([SshTransferProtocol protocol = SshTransferProtocol.sftp]) {}
  @override
  Future<void> close() async {
    closeCalls++;
    endMirror();
  }

  @override
  Future<void> requestUserClose() async {
    userCloseCalls++;
    endMirror();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppLocaleFixture('en');
  late ClientDatabase database;
  late AppController app;
  late FakeConsoleFactory consoles;

  // The workspace of local_shell_controller_test: unlocked, able to add
  // device tabs, with Console tabs opened through the test seam.
  setUp(() async {
    database = ClientDatabase.forTesting(NativeDatabase.memory());
    consoles = FakeConsoleFactory();
    app = AppController(
      sodium: await SodiumSumoInit.init(),
      database: database,
      secureStore: ClientSecureStore(),
    )..stage = ClientStage.workspace;
    app.localConsoleOpenerForTesting = consoles.call;
  });

  tearDown(() async {
    await app.disconnectAllTerminalTabs();
    app.dispose();
    await database.close();
  });

  test('a moved terminal tab is a connected tab bound to the client', () async {
    final client = _FakeMovedClient(
      title: 'web-01',
      replay: 'user@web-01:~\$ ',
    );
    var notified = 0;
    app.addListener(() => notified++);
    final id = app.showMovedTerminalTab(client);
    final tab = app.terminalTabFor(id)!;

    expect(app.terminalTabs, [same(tab)]);
    expect(app.visibleTerminalTabs, [same(tab)]);
    expect(app.activeTerminalTabId, id);
    expect(app.page, WorkspacePage.terminal);
    expect(notified, greaterThan(0));
    expect(tab.state, 'connected');
    expect(tab.isMoved, isTrue);
    expect(tab.moved, same(client));
    expect(tab.detached, isFalse);
    expect(tab.host?.name, 'web-01');
    expect(
      tab.console,
      isA<MovedTerminalConsole>().having(
        (c) => c.client,
        'client',
        same(client),
      ),
    );
    // The session is another window's: nothing here may reconnect it.
    expect(tab.recovery, isNull);
    // The tab's own terminal is handed to the client, which replays into it.
    expect(client.attached, [same(tab.terminal)]);
    expect(
      tab.terminal.buffer.lines[0].toString(),
      contains('user@web-01:~\$'),
    );
    // The replay is not typed back, and showing the tab on screen (which is
    // what confirms it) is the caller's job.
    expect(client.inputs, isEmpty);
    expect(client.confirmReadyCalls, 0);
    expect(client.userCloseCalls, 0);
  });

  test(
    'typing and resizing the tab reach the session through the client',
    () async {
      final client = _FakeMovedClient();
      final id = app.showMovedTerminalTab(client);
      final tab = app.terminalTabFor(id)!;

      tab.terminal.textInput('ls\n');
      app.sendTerminalInputFor(id, 'pwd\r');
      expect(client.inputs, ['ls\n', 'pwd\r']);

      tab.terminal.resize(100, 30);
      expect(client.resizes, [(100, 30)]);
      app.resizeTerminalFor(id, 132, 43);
      expect(client.resizes.last, (132, 43));
      // Nothing of it goes anywhere else.
      expect(consoles.opened, isEmpty);
    },
  );

  test(
    'closing the tab asks the other window to end the session, once',
    () async {
      final client = _FakeMovedClient();
      final id = app.showMovedTerminalTab(client);
      final tab = app.terminalTabFor(id)!;

      await app.closeTerminalTab(id);
      // The mirror ended with it: the watcher of `done` finds the tab gone.
      await pumpEventQueue();

      expect(client.userCloseCalls, 1);
      expect(client.closeCalls, 0);
      expect(app.terminalTabFor(id), isNull);
      expect(app.terminalTabs, isEmpty);
      expect(app.activeTerminalTabId, isNull);
      expect(tab.closed, isTrue);
      expect(tab.console, isNull);
      // A closed tab passes nothing on.
      app.sendTerminalInputFor(id, 'late');
      expect(client.inputs, isEmpty);
    },
  );

  test(
    'the tab leaves the tab bar when the other window ends the mirror',
    () async {
      final shellId = (await app.openLocalShellTab())!;
      final client = _FakeMovedClient();
      final id = app.showMovedTerminalTab(client);
      final tab = app.terminalTabFor(id)!;
      expect(app.terminalTabs, hasLength(2));
      expect(app.activeTerminalTabId, id);

      client.endMirror();
      await pumpEventQueue();

      expect(app.terminalTabFor(id), isNull);
      expect(app.terminalTabs.map((tab) => tab.id), [shellId]);
      expect(tab.closed, isTrue);
      // The window's own tabs go on, and one of them is in front again.
      expect(app.activeTerminalTabId, shellId);
      expect(app.terminalTabFor(shellId)!.state, 'connected');
      expect(consoles.opened.single.closed, isFalse);
    },
  );

  test('a moved tab cannot be duplicated', () async {
    final client = _FakeMovedClient();
    final id = app.showMovedTerminalTab(client);

    expect(await app.duplicateConsoleTab(id), isNull);
    expect(await app.duplicateConsoleTab(id, activate: false), isNull);

    expect(consoles.opened, isEmpty);
    expect(app.terminalTabs.map((tab) => tab.id), [id]);
    expect(app.activeTerminalTabId, id);
    expect(client.attached, hasLength(1));
  });

  test(
    'movedTabHost is the saved Host of the session, when this Vault has it',
    () {
      const saved = HostRecord(
        id: 'host-alpha',
        name: 'Alpha',
        address: 'alpha.example.test',
      );
      app.hosts.add(saved);

      final known = app.terminalTabFor(
        app.showMovedTerminalTab(_FakeMovedClient(hostId: 'host-alpha')),
      )!;
      final unknown = app.terminalTabFor(
        app.showMovedTerminalTab(_FakeMovedClient(hostId: 'host-elsewhere')),
      )!;
      final unsaved = app.terminalTabFor(
        app.showMovedTerminalTab(_FakeMovedClient()),
      )!;

      expect(known.movedHostId, 'host-alpha');
      expect(app.movedTabHost(known), same(saved));
      // The tab itself stays the session's stand-in, not a tab of that Host.
      expect(known.host?.id, isNot('host-alpha'));
      expect(unknown.movedHostId, 'host-elsewhere');
      expect(app.movedTabHost(unknown), isNull);
      expect(unsaved.movedHostId, isNull);
      expect(app.movedTabHost(unsaved), isNull);
    },
  );
}
