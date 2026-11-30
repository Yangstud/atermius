import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../mcp/mcp_service.dart';
import 'application_windows.dart';
import 'resident_beacon.dart';
import 'window_chrome.dart';

/// Texts of the notification-area icon, resolved when the window hides.
class McpBackgroundTexts {
  const McpBackgroundTexts({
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

/// Keeps MCP running as a background service on Windows and Linux: resident
/// mode.
///
/// While MCP listens and resident mode is on ([McpService.resident]),
/// closing the main window (caption button, Alt+F4, the taskbar) hides it
/// instead of quitting: sessions, tabs and the listener stay as they are,
/// and an Atermius icon in the notification area opens the window again or
/// quits. The first time in a run a notification says so. With resident mode
/// off, closing quits as it does without MCP.
///
/// A start with the system ([startInBackground]) begins in that hidden
/// state.
///
/// The window is never hidden without a notification-area icon the runner
/// confirmed, so the process can always be reached, and no step waits for
/// the runner for ever ([replyLimit]). When MCP stops while the window is
/// hidden, or does not come up after a start in the background, there is
/// nothing to serve in the background and the window returns.
class McpBackgroundHost {
  McpBackgroundHost({
    required this.service,
    required this.chrome,
    required this.windows,
    required this.texts,
    this.startGrace = const Duration(seconds: 60),
    this.replyLimit = const Duration(seconds: 8),
    Future<void> Function()? forceShow,
    ResidentBeacon? beacon,
  }) : _forceShow = forceShow ?? _showThroughRunner,
       _beacon = beacon ?? createResidentBeacon() {
    windows.keepRunningOnClose = _keepRunning;
    _tray = chrome.trayEvents.listen(_onTray);
    service.addListener(_serviceChanged);
  }

  /// Installs the host for the main window where a notification-area icon
  /// can exist (Windows and Linux, with the runner's window bridge); null
  /// elsewhere. Tells [service] that resident mode works in this window.
  static McpBackgroundHost? install(
    McpService service, {
    required McpBackgroundTexts Function() texts,
    WindowChromeController? chrome,
    ApplicationWindows? windows,
  }) {
    final controller = chrome ?? WindowChromeController.instance;
    final trayPlatform =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    if (!trayPlatform || !controller.supported) return null;
    service.residentSupported = true;
    return McpBackgroundHost(
      service: service,
      chrome: controller,
      windows: windows ?? ApplicationWindows.instance,
      texts: texts,
    );
  }

  final McpService service;
  final WindowChromeController chrome;
  final ApplicationWindows windows;
  final McpBackgroundTexts Function() texts;

  /// After [startInBackground]: how long MCP may take to start by itself
  /// (the workspace has to unlock first) before the window is shown, so the
  /// user can unlock it or see what is wrong.
  final Duration startGrace;

  /// The longest the runner may take to answer one request. A Linux desktop
  /// without a notification area can need 5 s to say so; no answer within
  /// this time counts as "no icon", so that neither closing the window nor a
  /// start in the background can hang.
  final Duration replyLimit;

  /// The settings are a small local file; this only guards a stuck disk.
  static const _settingsLimit = Duration(seconds: 3);
  final Future<void> Function() _forceShow;
  late final StreamSubscription<WindowTrayEvent> _tray;
  /// While hidden, lets a second start of Atermius ask for this window
  /// instead of opening one next to an instance the user cannot see.
  final ResidentBeacon _beacon;
  bool _hidden = false;
  bool _noticeShown = false;
  bool _disposed = false;

  /// Hidden by [startInBackground] and MCP has not listened yet.
  bool _awaitingStart = false;
  Timer? _startTimer;

  /// The port the icon's tooltip names.
  int? _trayPort;

  /// Counts the requests for the icon, so that a late answer can tell
  /// whether it is still the last word.
  int _trayRequests = 0;

  /// The window is hidden and MCP runs in the background.
  bool get hidden => _hidden;

  /// Shows the main window of a start with the system when no host could be
  /// installed for it.
  static Future<void> showMainWindow() => _showThroughRunner();

  /// Asks the runner directly: the window controller sends nothing while the
  /// custom window frame could not be set up, and a window that the runner
  /// left hidden must still appear.
  static Future<void> _showThroughRunner() async {
    try {
      await const MethodChannel('atermius/window_chrome')
          .invokeMethod<void>('show');
    } on Object {
      // No runner bridge: the runner showed the window itself.
    }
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

  /// Shows the notification-area icon and, only once the runner confirmed
  /// it, hides the window.
  Future<bool> _hideToTray({required bool notice}) async {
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
    if (!shown || _disposed) return false;
    if (withNotice) _noticeShown = true;
    _hidden = true;
    _trayPort = service.endpoint?.port;
    unawaited(_beacon.raise(_open));
    await _bounded(chrome.hide());
    return true;
  }

  Future<bool> _keepRunning() async {
    if (_disposed) return false;
    try {
      await service.loadSettings().timeout(_settingsLimit);
    } on Object {
      // Decided on what is known.
    }
    if (_disposed ||
        !service.ownsLocalEndpoint ||
        !service.resident ||
        !(service.running || service.starting)) {
      return false;
    }
    return _hideToTray(notice: true);
  }

  /// For a start with the system (`--background`), where the runner has not
  /// shown the window and will not show it by itself: keeps it hidden behind
  /// the notification-area icon when MCP is enabled on this device with
  /// resident mode and the runner confirms the icon. In every other case
  /// the window is shown as on a normal start: MCP off, resident mode off,
  /// no icon, an error, or no answer in time (the request to show it goes
  /// out at most [replyLimit] plus a few seconds after this call). True
  /// when the window stays hidden.
  ///
  /// Nothing here draws or animates. The framework keeps producing frames
  /// for the hidden window, and has to: they are what takes the app from its
  /// start to the unlocked workspace MCP needs.
  Future<bool> startInBackground() async {
    var hidden = false;
    try {
      await service.loadSettings().timeout(_settingsLimit);
      if (!_disposed && service.enabled && service.resident) {
        hidden = await _hideToTray(notice: false);
      }
    } on Object {
      hidden = false;
    }
    if (hidden) {
      // MCP starts once the workspace is unlocked; see [_serviceChanged].
      _awaitingStart = !service.running;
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
    if (!_awaitingStart) return;
    _awaitingStart = false;
    _serviceChanged();
  }

  void _onTray(WindowTrayEvent event) {
    switch (event) {
      case WindowTrayEvent.open:
        unawaited(_open());
      case WindowTrayEvent.quit:
        unawaited(_quit());
    }
  }

  Future<void> _open() async {
    _hidden = false;
    unawaited(_beacon.lower());
    _awaitingStart = false;
    _startTimer?.cancel();
    _startTimer = null;
    // Both requests go out at once: showing never waits for the icon.
    final tray = chrome.hideTray();
    final shown = windows.showParent();
    await _bounded(Future.wait([tray, shown]));
  }

  Future<void> _quit() async {
    _awaitingStart = false;
    _startTimer?.cancel();
    _startTimer = null;
    unawaited(_beacon.lower());
    await _bounded(chrome.hideTray());
    if (_hidden) {
      // Sessions close as on any quit; keep the window out of sight.
      _hidden = false;
    }
    await windows.requestParentClose(quit: true);
  }

  void _serviceChanged() {
    // MCP also stops while the app quits (e.g. another window restarts into
    // a new version): the window stays out of sight then.
    if (_disposed || !_hidden || windows.quitting) return;
    if (service.running && !service.ownsLocalEndpoint) {
      unawaited(_open());
      return;
    }
    if (service.running || service.starting) {
      _awaitingStart = false;
      if (service.running) _refreshTooltip();
      return;
    }
    // After a start in the background MCP is still on its way, unless its
    // start already failed.
    if (_awaitingStart && !service.autoStartFailed) return;
    unawaited(_open());
  }

  /// The tooltip names the port; it may only be known, or change, after the
  /// window was hidden.
  void _refreshTooltip() {
    final port = service.endpoint?.port;
    if (port == null || port == _trayPort) return;
    _trayPort = port;
    final t = texts();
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
    _startTimer?.cancel();
    _startTimer = null;
    if (windows.keepRunningOnClose == _keepRunning) {
      windows.keepRunningOnClose = null;
    }
    unawaited(_beacon.lower());
    unawaited(_tray.cancel());
    service.removeListener(_serviceChanged);
  }
}
