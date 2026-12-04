import 'dart:async';

import 'package:flutter/services.dart';

import 'app_background.dart';
import 'app_background_store.dart';
import 'application_windows.dart';
import 'resident_beacon.dart';
import 'window_chrome.dart';

/// Texts of the tray icon (Windows, Linux) or status item (macOS), resolved
/// whenever it is shown or renewed.
class AppBackgroundTexts {
  const AppBackgroundTexts({
    required this.tooltip,
    required this.open,
    required this.quit,
    required this.noticeTitle,
    required this.notice,
  });

  final String tooltip;
  final String open;
  final String quit;
  final String noticeTitle;
  final String notice;
}

/// Keeps the main window's process running with no window: Background
/// Service on Windows, Linux and macOS (design §11).
///
/// While Background is on ([AppBackgroundController.background]), closing
/// the main window (caption button, Alt+F4, the taskbar, the red button)
/// hides it instead of quitting: sessions, tabs, MCP and Remote Access stay
/// as they are, and an Atermius icon in the notification area (or the menu
/// bar on macOS) opens the window again or quits. The first time in a run a
/// notification says so. With Background off, closing quits.
///
/// A start with the system ([startInBackground]) begins in that hidden
/// state, but only with Background on and a confirmed icon; otherwise the
/// window shows.
///
/// The window is never hidden without an icon the runner confirmed, so the
/// process can always be reached, and no step waits for the runner for ever
/// ([replyLimit]). Only one process of this OS user sits hidden at a time
/// (the resident slot). When Background is turned off while the window is
/// hidden, or nothing needs the background after a start in the background
/// ([startGrace]), the window returns.
class AppBackgroundHost {
  AppBackgroundHost({
    required this.controller,
    required this.chrome,
    required this.windows,
    required this.texts,
    this.startGrace = const Duration(seconds: 60),
    this.replyLimit = const Duration(seconds: 8),
    this.hiddenPoll = const Duration(seconds: 5),
    Future<void> Function()? forceShow,
    ResidentBeacon? beacon,
    AppBackgroundResidentSlot? slot,
    bool? macos,
  }) : _forceShow = forceShow ?? showMainWindow,
       _beacon = beacon ?? createResidentBeacon(),
       _slot = slot ?? createAppBackgroundResidentSlot(),
       _macos = macos ?? controller.platform == AppBackgroundPlatform.macos {
    windows.keepRunningOnClose = _keepRunning;
    _tray = chrome.trayEvents.listen(_onTray);
    controller.addListener(_changed);
    _tellRunner();
  }

  /// Installs the host for the main window where a tray icon or status item
  /// can exist (Windows, Linux and macOS, with the runner's window bridge);
  /// null elsewhere. Tells [controller] that Background works in this
  /// window.
  static AppBackgroundHost? install(
    AppBackgroundController controller, {
    required AppBackgroundTexts Function() texts,
    WindowChromeController? chrome,
    ApplicationWindows? windows,
  }) {
    final window = chrome ?? WindowChromeController.instance;
    final desktop = switch (controller.platform) {
      AppBackgroundPlatform.windows ||
      AppBackgroundPlatform.linux ||
      AppBackgroundPlatform.macos => true,
      _ => false,
    };
    if (!desktop || !window.supported) return null;
    controller.markHostInstalled();
    return AppBackgroundHost(
      controller: controller,
      chrome: window,
      windows: windows ?? ApplicationWindows.instance,
      texts: texts,
    );
  }

  final AppBackgroundController controller;
  final WindowChromeController chrome;
  final ApplicationWindows windows;
  final AppBackgroundTexts Function() texts;

  /// After [startInBackground]: how long the app may take to have something
  /// to run in the background (MCP listening, Remote Access online; both
  /// need the workspace unlocked) before the window is shown, so the user
  /// can unlock it or see what is wrong.
  final Duration startGrace;

  /// The longest the runner may take to answer one request. A Linux desktop
  /// without a notification area can need 5 s to say so; no answer within
  /// this time counts as "no icon", so that neither closing the window nor a
  /// start in the background can hang.
  final Duration replyLimit;

  /// While hidden, how often the settings are read again: another window
  /// may turn Background off, and then this one must come back.
  final Duration hiddenPoll;

  /// The settings are a small local file; this only guards a stuck disk.
  static const _settingsLimit = Duration(seconds: 3);
  static const _chromeChannel = MethodChannel('atermius/window_chrome');
  final Future<void> Function() _forceShow;
  late final StreamSubscription<WindowTrayEvent> _tray;

  /// While hidden, lets a second start of Atermius ask for this window
  /// instead of opening one next to an instance the user cannot see.
  final ResidentBeacon _beacon;
  final AppBackgroundResidentSlot _slot;
  final bool _macos;
  bool _hidden = false;
  bool _noticeShown = false;
  bool _disposed = false;
  bool? _runnerBackground;
  Timer? _poll;

  /// Hidden by [startInBackground] and nothing has asked to run in the
  /// background yet.
  bool _awaitingReason = false;
  Timer? _startTimer;

  /// The tooltip the icon shows.
  String? _trayTooltip;

  /// Counts the requests for the icon, so that a late answer can tell
  /// whether it is still the last word.
  int _trayRequests = 0;

  /// The window is hidden and the app runs in the background.
  bool get hidden => _hidden;

  /// Shows the main window of a start with the system when no host could be
  /// installed for it. Asks the runner directly: the window controller sends
  /// nothing while the custom window frame could not be set up, and a
  /// window that the runner left hidden must still appear.
  static Future<void> showMainWindow() async {
    try {
      await _chromeChannel.invokeMethod<void>('show');
    } on Object {
      // No runner bridge: the runner showed the window itself.
    }
  }

  /// macOS: the runner decides on Quit (menu, Dock, logout) with this. With
  /// Background on, a quit request ends the app for real instead of being
  /// taken for a closed window.
  void _tellRunner() {
    if (!_macos || _disposed) return;
    final enabled = controller.background;
    if (_runnerBackground == enabled) return;
    _runnerBackground = enabled;
    unawaited(
      _chromeChannel
          .invokeMethod<void>('setBackgroundMode', {'enabled': enabled})
          .timeout(replyLimit)
          .catchError((Object _) {}),
    );
  }

  /// Waits for the runner to carry out a request, but not for ever: the
  /// request is on its way either way.
  Future<void> _bounded(Future<void> request) async {
    try {
      await request.timeout(replyLimit);
    } on TimeoutException {
      // Not answered; nothing more can be done about it here.
    }
  }

  Future<void> _reload() async {
    try {
      await controller.reload().timeout(_settingsLimit);
    } on Object {
      // Decided on what is known.
    }
  }

  /// Shows the icon and, only once the runner confirmed it, hides the
  /// window.
  Future<bool> _hideToTray({required bool notice}) async {
    if (!await _slot.claim()) return false;
    final request = ++_trayRequests;
    final t = texts();
    final withNotice = notice && !_noticeShown;
    final answer = chrome.showTray(
      tooltip: t.tooltip,
      open: t.open,
      quit: t.quit,
      noticeTitle: withNotice ? t.noticeTitle : '',
      notice: withNotice ? t.notice : '',
    );
    final shown = await answer.timeout(
      replyLimit,
      onTimeout: () {
        // Counted as "no icon". Should one appear after all, no window was
        // hidden for it: take it away, unless a later request owns it.
        unawaited(
          answer.then<void>((late) async {
            if (late && !_hidden && !_disposed && request == _trayRequests) {
              await chrome.hideTray();
            }
          }, onError: (Object _) {}),
        );
        return false;
      },
    );
    if (!shown || _disposed) {
      if (!_hidden) await _slot.release();
      return false;
    }
    if (withNotice) _noticeShown = true;
    _hidden = true;
    _trayTooltip = t.tooltip;
    unawaited(_beacon.raise(_open));
    _poll?.cancel();
    _poll = Timer.periodic(hiddenPoll, (_) => unawaited(_reload()));
    await _bounded(chrome.hide());
    return true;
  }

  Future<bool> _keepRunning() async {
    if (_disposed) return false;
    await _reload();
    if (_disposed || !controller.background) return false;
    return _hideToTray(notice: true);
  }

  /// For a start with the system (`--background`), where the runner has not
  /// shown the window and will not show it by itself: keeps it hidden behind
  /// the icon when Background is on and the runner confirms the icon. In
  /// every other case the window is shown as on a normal start: Background
  /// off, no icon, another hidden Atermius, an error, or no answer in time
  /// (the request to show it goes out at most [replyLimit] plus a few
  /// seconds after this call). True when the window stays hidden.
  ///
  /// Nothing here draws or animates. The framework keeps producing frames
  /// for the hidden window, and has to: they are what takes the app from its
  /// start to the unlocked workspace that MCP and Remote Access need.
  Future<bool> startInBackground() async {
    var hidden = false;
    try {
      await controller.load().timeout(_settingsLimit);
      if (!_disposed && controller.background) {
        hidden = await _hideToTray(notice: false);
      }
    } on Object {
      hidden = false;
    }
    if (hidden) {
      // MCP and Remote Access start once the workspace is unlocked; see
      // [_changed].
      _awaitingReason = !controller.hasReasons;
      _startTimer?.cancel();
      _startTimer = Timer(startGrace, _startGraceOver);
      return true;
    }
    _hidden = false;
    unawaited(_beacon.lower());
    try {
      // Both requests go out at once; the answers are not waited for long.
      final tray = chrome.hideTray();
      final shown = windows.showParent();
      await _bounded(Future.wait([tray, shown]));
    } on Object {
      // Shown below.
    }
    if (!chrome.state.enabled) await _bounded(_forceShow());
    return false;
  }

  void _startGraceOver() {
    _startTimer = null;
    if (!_awaitingReason) return;
    _awaitingReason = false;
    if (_hidden && !_disposed && !windows.quitting) unawaited(_open());
  }

  void _onTray(WindowTrayEvent event) {
    switch (event) {
      case WindowTrayEvent.open:
        unawaited(_open());
      case WindowTrayEvent.quit:
        unawaited(_quit());
    }
  }

  void _stopHiddenWork() {
    _awaitingReason = false;
    _startTimer?.cancel();
    _startTimer = null;
    _poll?.cancel();
    _poll = null;
  }

  Future<void> _open() async {
    _hidden = false;
    _stopHiddenWork();
    unawaited(_beacon.lower());
    unawaited(_slot.release());
    // Both requests go out at once: showing never waits for the icon.
    final tray = chrome.hideTray();
    final shown = windows.showParent();
    await _bounded(Future.wait([tray, shown]));
  }

  Future<void> _quit() async {
    _stopHiddenWork();
    unawaited(_beacon.lower());
    await _bounded(chrome.hideTray());
    if (_hidden) {
      // Sessions close as on any quit; keep the window out of sight.
      _hidden = false;
    }
    await windows.requestParentClose(quit: true);
    await _slot.release();
  }

  void _changed() {
    if (_disposed) return;
    _tellRunner();
    // The app also quits while hidden (e.g. another window restarts into a
    // new version): the window stays out of sight then.
    if (!_hidden || windows.quitting) return;
    if (!controller.background) {
      // Turned off (here or in another window): nothing may keep the window
      // out of sight any more.
      unawaited(_open());
      return;
    }
    if (controller.hasReasons) _awaitingReason = false;
    _refreshTooltip();
  }

  /// The tooltip may name what runs (MCP and its port); renew it when that
  /// changes after the window was hidden.
  void _refreshTooltip() {
    final t = texts();
    if (t.tooltip == _trayTooltip) return;
    _trayTooltip = t.tooltip;
    unawaited(
      chrome.showTray(tooltip: t.tooltip, open: t.open, quit: t.quit).then((
        shown,
      ) {
        // The icon is gone: a hidden window must not stay without one.
        if (!shown && _hidden && !_disposed) return _open();
      }),
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stopHiddenWork();
    if (windows.keepRunningOnClose == _keepRunning) {
      windows.keepRunningOnClose = null;
    }
    unawaited(_beacon.lower());
    unawaited(_slot.release());
    unawaited(_tray.cancel());
    controller.removeListener(_changed);
  }
}
