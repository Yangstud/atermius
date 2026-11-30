import 'dart:async';

import 'package:flutter/foundation.dart';

import '../console/local_console_contract.dart';
import '../desktop/window/desktop_window.dart';
import 'live_terminal_window.dart';

/// The tab this window was started to show: it was dragged out of the tab
/// bar of another Atermius window (or sent with "Move to new window").
///
/// This window is an ordinary workspace window. The tab's session, Host and
/// credentials stay in the window it came from, which hides its own tab once
/// this one shows it and takes it back if this window is lost.
class MovedTab {
  MovedTab._({
    required this.workspace,
    Future<LiveTerminalWindowClient>? terminal,
    Future<MirroredDesktopSession>? desktop,
  }) : _terminal = terminal,
       _desktop = desktop {
    // Nobody may be listening yet when the tab cannot be reached.
    _terminal?.ignore();
    _desktop?.ignore();
  }

  /// Connects at once: that also moves this window to where the tab was
  /// dropped, before the workspace (and usually the first frame) is up.
  static MovedTab? start({
    LiveTerminalWindowLaunch? terminal,
    DesktopWindowLaunch? desktop,
  }) {
    if (terminal != null) {
      return MovedTab._(
        workspace: terminal.workspace,
        terminal: connectLiveTerminalWindow(terminal),
      );
    }
    if (desktop != null && desktop.tab) {
      return MovedTab._(
        workspace: desktop.workspace,
        desktop: connectDesktopWindow(desktop),
      );
    }
    return null;
  }

  @visibleForTesting
  MovedTab.forTesting({
    this.workspace,
    Future<LiveTerminalWindowClient>? terminal,
    Future<MirroredDesktopSession>? desktop,
  }) : _terminal = terminal,
       _desktop = desktop {
    _terminal?.ignore();
    _desktop?.ignore();
  }

  /// [movedTabLocalWorkspace] or [movedTabCloudWorkspace]: the workspace the
  /// tab came from, which this window opens too.
  final String? workspace;
  final Future<LiveTerminalWindowClient>? _terminal;
  final Future<MirroredDesktopSession>? _desktop;
  bool _taken = false;

  bool get isDesktop => _desktop != null;

  /// A workspace already shows the tab (or found it gone).
  bool get taken => _taken;

  /// This window is where the tab was dropped, or the tab cannot be reached.
  Future<void> get placed async {
    try {
      await (_terminal ?? _desktop);
    } on Object {
      // The workspace opens without the tab.
    }
  }

  /// One workspace shows the tab, once. Null when it can no longer be
  /// reached; the window it came from then keeps it.
  Future<LiveTerminalWindowClient?> takeTerminal() async {
    final pending = _terminal;
    if (pending == null || _taken) return null;
    _taken = true;
    try {
      final client = await pending;
      return client.connected ? client : null;
    } on Object {
      return null;
    }
  }

  /// As [takeTerminal], for a remote desktop tab.
  Future<MirroredDesktopSession?> takeDesktop() async {
    final pending = _desktop;
    if (pending == null || _taken) return null;
    _taken = true;
    try {
      final session = await pending;
      return session.state == 'disconnected' ? null : session;
    } on Object {
      return null;
    }
  }
}

/// A moved terminal tab as the transport of an ordinary terminal tab, in
/// the place a local shell or serial port takes for a Console tab: what is
/// typed goes to the session in the other window, and closing the tab ends
/// the session there.
///
/// The session's output does not come through [output]: the client writes
/// it into the tab's terminal itself ([LiveTerminalWindowClient.attach]), so
/// that the terminal's own answers to it are passed on only once this window
/// answers for the session.
class MovedTerminalConsole implements LocalConsole {
  MovedTerminalConsole(this.client);
  final LiveTerminalWindowClient client;

  // Never completes: when the mirror ends the tab is taken off the tab bar
  // instead of being left behind as an exited Console.
  final _exit = Completer<int>();

  @override
  Stream<String> get output => const Stream.empty();

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void input(String text) => client.input(text);

  @override
  void resize(int columns, int rows) => client.resize(columns, rows);

  @override
  Future<void> close() => client.requestUserClose();
}
