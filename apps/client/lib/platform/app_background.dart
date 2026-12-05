import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../mcp/mcp_bind.dart' show McpListenSettings;
import '../remote_access/contracts.dart';
import 'app_background_store.dart';
import 'background_agent.dart';
import 'login_item.dart';

/// Where the app runs, as far as Background Service and Auto Start care.
enum AppBackgroundPlatform { windows, linux, macos, android, ios, web, other }

AppBackgroundPlatform currentAppBackgroundPlatform() {
  if (kIsWeb) return AppBackgroundPlatform.web;
  return switch (defaultTargetPlatform) {
    TargetPlatform.windows => AppBackgroundPlatform.windows,
    TargetPlatform.linux => AppBackgroundPlatform.linux,
    TargetPlatform.macOS => AppBackgroundPlatform.macos,
    TargetPlatform.android => AppBackgroundPlatform.android,
    TargetPlatform.iOS => AppBackgroundPlatform.ios,
    _ => AppBackgroundPlatform.other,
  };
}

/// The two device-level startup choices, as saved in
/// `app-background-v1.json`:
/// `{"v":1,"device_id":…,"background":…,"auto_start":…}`.
///
/// Auto Start launches the app hidden, so it never holds without
/// Background. Neither one ever changes Remote Access.
@immutable
class AppBackgroundSettings {
  const AppBackgroundSettings({this.background = false, bool autoStart = false})
    : autoStart = background && autoStart;

  /// Background Service: the app keeps running with no window (tray or
  /// status item on desktops, the background agent on Android).
  final bool background;

  /// Auto Start: the app starts, hidden, when the user signs in (desktops)
  /// or the device boots (Android).
  final bool autoStart;

  /// The settings of a device that has never saved any. Every switch is off
  /// on a fresh install.
  static const off = AppBackgroundSettings();

  /// Written instead of a device id when the platform has none to offer.
  /// Only a file this device wrote that way is accepted then, so a copy
  /// from a device that has one is still ignored.
  static const unknownDevice = 'unknown';

  AppBackgroundSettings copyWith({bool? background, bool? autoStart}) =>
      AppBackgroundSettings(
        background: background ?? this.background,
        autoStart: autoStart ?? this.autoStart,
      );

  /// The settings an earlier version kept with MCP: MCP users that kept the
  /// tray (resident mode) keep it, and start at login carries over.
  static AppBackgroundSettings migrate(McpListenSettings mcp) {
    final background = mcp.enabled && mcp.resident;
    return AppBackgroundSettings(
      background: background,
      autoStart: background && mcp.startAtLogin,
    );
  }

  /// Strict parse. Null for anything malformed and for a file that names
  /// another device than [deviceId] (a copy restored from another device):
  /// the caller treats both as "everything off", never as "absent", so a
  /// restore cannot switch anything on, not even through the migration.
  static AppBackgroundSettings? parse(String? raw, {required String deviceId}) {
    if (raw == null || raw.length > appBackgroundMaxFileLength) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map || decoded['v'] != 1) return null;
    if (decoded['device_id'] != deviceId) return null;
    final background = decoded['background'];
    final autoStart = decoded['auto_start'];
    if (background is! bool || autoStart is! bool) return null;
    return AppBackgroundSettings(background: background, autoStart: autoStart);
  }

  String encode(String deviceId) => jsonEncode({
    'v': 1,
    'device_id': deviceId,
    'background': background,
    'auto_start': autoStart,
  });

  @override
  bool operator ==(Object other) =>
      other is AppBackgroundSettings &&
      other.background == background &&
      other.autoStart == autoStart;

  @override
  int get hashCode => Object.hash(background, autoStart);

  @override
  String toString() =>
      'AppBackgroundSettings(background: $background, autoStart: $autoStart)';
}

/// Owns Background Service and Auto Start on this device (design §11, I7,
/// I21–I23), decoupled from MCP and from Remote Access.
///
/// * Settings: `app-background-v1.json`, device-local, never synced, scoped
///   by device id and migrated once from the MCP device settings.
/// * Keep-alive reasons ([acquire]/[release]): MCP and Remote Access say why
///   the process should stay. On Android `remote_access` is passed to the
///   background agent (a foreground service) while Background is on; MCP
///   holds its own lease of the same service. Desktops keep running behind
///   the tray or status item (`AppBackgroundHost`) whenever Background is on.
/// * Auto Start: the platform [LoginItem] on desktops, the boot receiver on
///   Android (fed through [BackgroundAgent.mirror]).
///
/// Turning either switch on or off never touches Remote Access; the rules
/// are enforced here, not only in the UI, so MCP and scripts cannot bypass
/// them.
class AppBackgroundController extends ChangeNotifier
    with WidgetsBindingObserver
    implements AppBackgroundSettingsApi, BackgroundKeepAlive {
  AppBackgroundController({
    AppBackgroundStore? store,
    LoginItem? loginItem,
    BackgroundAgent? agent,
    AppBackgroundPlatform? platform,
  }) : _store = store ?? createAppBackgroundStore(),
       _loginItem = loginItem ?? createLoginItem(),
       _agent = agent ?? BackgroundAgent.instance,
       platform = platform ?? currentAppBackgroundPlatform();

  static final instance = AppBackgroundController();

  final AppBackgroundStore _store;
  final LoginItem _loginItem;
  final BackgroundAgent _agent;
  final AppBackgroundPlatform platform;

  /// The notification texts of the Android agent, localized by the caller.
  BackgroundAgentTexts Function()? agentTexts;

  AppBackgroundSettings _settings = AppBackgroundSettings.off;
  bool _loaded = false;
  Future<void>? _loading;
  Future<void> _chain = Future.value();
  Future<String>? _deviceId;
  bool _hostInstalled = false;
  bool _staleLoginItem = false;
  bool _disposed = false;

  final _reasons = <String>{};
  final _nativeHeld = <String>{};
  Future<void> _agentChain = Future.value();
  bool _syncQueued = false;
  bool _stoppedThisRun = false;
  bool _notificationsVisible = true;
  bool _androidInstalled = false;
  StreamSubscription<BackgroundAgentEvent>? _agentEvents;
  AppLifecycleState? _lifecycle;
  VoidCallback? _onEngineReattached;

  bool get _desktop => switch (platform) {
    AppBackgroundPlatform.windows ||
    AppBackgroundPlatform.linux ||
    AppBackgroundPlatform.macos => true,
    _ => false,
  };

  bool get _android =>
      platform == AppBackgroundPlatform.android && _agent.supported;

  /// Whether this platform has the settings at all (desktops, Android).
  bool get _settingsPlatform => _desktop || _android;

  // ---------------------------------------------------------------------
  // AppBackgroundSettingsApi

  /// Background Service can be changed and does something in this process:
  /// Android, or a desktop main window with its tray or status item
  /// ([markHostInstalled]).
  @override
  bool get backgroundSupported => _android || (_desktop && _hostInstalled);

  @override
  bool get autoStartSupported =>
      _android || (_desktop && _hostInstalled && _loginItem.supported);

  @override
  bool get background {
    _ensureLoading();
    return _settingsPlatform && _settings.background;
  }

  @override
  bool get autoStart {
    _ensureLoading();
    return _settingsPlatform && _settings.autoStart;
  }

  @override
  String? get platformNote => switch (platform) {
    AppBackgroundPlatform.ios => 'ios_foreground_only',
    AppBackgroundPlatform.web => 'web_unsupported',
    AppBackgroundPlatform.android
        when _settings.background && !_notificationsVisible =>
      'android_notification_required',
    _ => null,
  };

  /// False until the saved settings were read once.
  bool get loaded {
    _ensureLoading();
    return _loaded;
  }

  /// The settings as last read or saved.
  AppBackgroundSettings get settings => _settings;

  /// The notification's Stop ended every reason for this run (Android):
  /// nothing starts again by itself until the next launch. The stored
  /// settings are untouched. Remote Access goes offline through
  /// [runStopped] (design §11).
  @override
  bool get stoppedThisRun => _stoppedThisRun;

  /// Notifies with every change of this controller, [stoppedThisRun]
  /// included.
  @override
  Listenable get runStopped => this;

  /// Why the process is asked to stay, e.g. `mcp`, `remote_access`.
  Set<String> get reasons => Set.unmodifiable(_reasons);
  bool get hasReasons => _reasons.isNotEmpty;

  /// A tray or status item can keep this window's process running: set by
  /// `AppBackgroundHost.install` for desktop main windows.
  void markHostInstalled() {
    if (_hostInstalled) return;
    _hostInstalled = true;
    if (!_disposed) notifyListeners();
  }

  void _ensureLoading() {
    if (_loading == null && !_disposed) unawaited(load());
  }

  /// Reads the saved settings once (migrating them the first time). Never
  /// throws; later calls return the same future.
  Future<void> load() => _loading ??= reload();

  /// Reads the settings again (another window may have changed them). Never
  /// throws: unreadable settings leave what this run already has.
  Future<void> reload() => _task(_read);

  /// Settings reads and writes take turns, so a read never undoes a change
  /// that is still being saved.
  Future<T> _task<T>(Future<T> Function() task) {
    final next = _chain.then((_) => task());
    _chain = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<String> _device() => _deviceId ??= () async {
    try {
      final id = await _store.deviceId();
      if (id != null && id.isNotEmpty) return id;
    } on Object {
      // Below.
    }
    return AppBackgroundSettings.unknownDevice;
  }();

  Future<void> _read() async {
    if (!_settingsPlatform) {
      _apply(_settings);
      return;
    }
    final id = await _device();
    String? raw;
    try {
      raw = await _store.read().timeout(const Duration(seconds: 3));
    } on Object {
      _apply(_settings);
      return;
    }
    if (raw != null) {
      _apply(
        AppBackgroundSettings.parse(raw, deviceId: id) ??
            AppBackgroundSettings.off,
      );
      return;
    }
    _apply(await _migrate(id));
  }

  /// First read without a file: take over what MCP kept, and save it so the
  /// migration happens once. Unreadable MCP settings leave everything off
  /// for this run without saving, so the next start tries again.
  Future<AppBackgroundSettings> _migrate(String id) async {
    McpListenSettings legacy;
    try {
      legacy = McpListenSettings.parse(
        await _store.readLegacyMcp().timeout(const Duration(seconds: 3)),
      );
    } on Object {
      return AppBackgroundSettings.off;
    }
    final migrated = AppBackgroundSettings.migrate(legacy);
    // Registered to start at login while MCP was off: nothing would keep
    // the window hidden any more, so the registration goes.
    _staleLoginItem = legacy.startAtLogin && !migrated.autoStart;
    try {
      final written = await _store.update(
        (current) => current ?? migrated.encode(id),
      );
      // Another process may have migrated first: its file counts.
      return AppBackgroundSettings.parse(written, deviceId: id) ?? migrated;
    } on Object {
      return migrated;
    }
  }

  void _apply(AppBackgroundSettings next) {
    final changed = next != _settings || !_loaded;
    _settings = next;
    _loaded = true;
    if (_disposed) return;
    if (changed) {
      notifyListeners();
      _mirror();
    }
    _syncAgent();
  }

  /// Saves [change] applied to the settings on disk. A failed save is not
  /// reported: the choice still applies to this run.
  Future<void> _save(
    AppBackgroundSettings Function(AppBackgroundSettings current) change,
  ) async {
    final id = await _device();
    var next = change(_settings);
    try {
      final written = await _store.update((raw) {
        final current =
            AppBackgroundSettings.parse(raw, deviceId: id) ??
            (raw == null ? _settings : AppBackgroundSettings.off);
        next = change(current);
        return next.encode(id);
      });
      next = AppBackgroundSettings.parse(written, deviceId: id) ?? next;
    } on Object {
      // Applies to this run.
    }
    _apply(next);
  }

  /// Turns Background Service on or off. Off also turns Auto Start off
  /// (and removes the registration with the system); false, with nothing
  /// changed, when that removal was refused. Never touches Remote Access.
  @override
  Future<bool> setBackground(bool enabled) async {
    if (_disposed || !backgroundSupported) return false;
    await load();
    final done = await _task(() async {
      await _read();
      if (!enabled && _settings.autoStart && _desktop) {
        if (!await _registerLogin(false)) return false;
      }
      await _save(
        (saved) => enabled
            ? saved.copyWith(background: true)
            : AppBackgroundSettings.off,
      );
      return true;
    });
    if (done && enabled && _android) {
      // Its notification carries Stop; ask while the user is here.
      unawaited(_agent.requestNotifications().catchError((Object _) {}));
    }
    return done;
  }

  /// Turns Auto Start on or off. Refused (false) while Background is off,
  /// where it is not supported, or when the system refused the
  /// registration; the setting is then unchanged.
  @override
  Future<bool> setAutoStart(bool enabled) async {
    if (_disposed || !autoStartSupported) return false;
    await load();
    return _task(() async {
      await _read();
      if (enabled && !_settings.background) return false;
      if (_desktop && !await _registerLogin(enabled)) return false;
      await _save((saved) => saved.copyWith(autoStart: enabled));
      return _settings.autoStart == enabled;
    });
  }

  Future<bool> _registerLogin(bool enabled) async {
    try {
      return enabled ? await _loginItem.enable() : await _loginItem.disable();
    } on Object {
      return false;
    }
  }

  /// For the main window at each start: registers this executable again
  /// while Auto Start is on (a new release is installed at a new path), and
  /// removes a registration the migration left without a purpose.
  Future<void> refreshLoginItem() async {
    if (!_desktop || !_hostInstalled || !_loginItem.supported) return;
    await load();
    if (_disposed) return;
    if (_settings.autoStart) {
      await _registerLogin(true);
    } else if (_staleLoginItem) {
      _staleLoginItem = false;
      await _registerLogin(false);
    }
  }

  // ---------------------------------------------------------------------
  // BackgroundKeepAlive

  @override
  void acquire(String reason) {
    if (_disposed || !BackgroundAgentReason.pattern.hasMatch(reason)) return;
    if (!_reasons.add(reason)) return;
    notifyListeners();
    _syncAgent();
  }

  @override
  void release(String reason) {
    if (_disposed || !_reasons.remove(reason)) return;
    notifyListeners();
    _syncAgent();
  }

  // ---------------------------------------------------------------------
  // Android background agent

  /// Reasons this controller passes to the agent itself (MCP holds its own
  /// lease, `boot` belongs to the native receiver).
  static const _agentReasons = {BackgroundAgentReason.remoteAccess};

  /// Listens to the agent and the app lifecycle (Android main engine).
  /// [onEngineReattached] runs when a window attaches again to an engine
  /// that kept running in the background.
  void installAndroid({VoidCallback? onEngineReattached}) {
    if (!_android || _androidInstalled || _disposed) return;
    _androidInstalled = true;
    _onEngineReattached = onEngineReattached;
    _agentEvents = _agent.events.listen(_onAgentEvent);
    WidgetsBinding.instance.addObserver(this);
    _lifecycle = WidgetsBinding.instance.lifecycleState;
    unawaited(load());
    unawaited(_refreshAgentState());
    if (agentTexts case final texts?) {
      unawaited(_agent.setTexts(texts()).catchError((Object _) {}));
    }
  }

  Future<void> _refreshAgentState() async {
    try {
      final state = await _agent.state();
      if (_disposed) return;
      if (state.notifications != _notificationsVisible) {
        _notificationsVisible = state.notifications;
        notifyListeners();
      }
    } on Object {
      // Kept as it was.
    }
  }

  void _onAgentEvent(BackgroundAgentEvent event) {
    if (_disposed) return;
    switch (event) {
      case BackgroundAgentStopped(:final reasons, :final cause):
        _nativeHeld.removeAll(reasons);
        if (cause == 'run_stopped') _stoppedThisRun = true;
        notifyListeners();
      case BackgroundAgentNotifications(:final visible):
        if (visible == _notificationsVisible) return;
        _notificationsVisible = visible;
        notifyListeners();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final previous = _lifecycle;
    _lifecycle = state;
    if (state != AppLifecycleState.resumed || _disposed) return;
    // Android starts the service only while the app is visible: a reason
    // that could not be passed on gets another chance now.
    _syncAgent();
    unawaited(_refreshAgentState());
    if (previous == AppLifecycleState.detached) _onEngineReattached?.call();
  }

  void _syncAgent() {
    // One pass is enough for any number of changes before it runs: it
    // compares what is wanted then with what the agent holds.
    if (!_android || _disposed || _syncQueued) return;
    _syncQueued = true;
    _agentChain = _agentChain
        .then((_) {
          _syncQueued = false;
          return _syncAgentNow();
        })
        .catchError((Object _) {});
  }

  Future<void> _syncAgentNow() async {
    if (_disposed) return;
    final want = <String>{
      if (_settings.background && !_stoppedThisRun)
        for (final reason in _reasons)
          if (_agentReasons.contains(reason)) reason,
    };
    for (final reason in want.difference(_nativeHeld)) {
      try {
        final grant = await _agent.acquire(
          reason,
          texts: agentTexts?.call() ?? const BackgroundAgentTexts(),
        );
        if (_disposed) return;
        if (grant.active) {
          _nativeHeld.add(reason);
          if (grant.notifications != _notificationsVisible) {
            _notificationsVisible = grant.notifications;
            notifyListeners();
          }
        }
      } on Object {
        // Tried again when the app is shown.
      }
    }
    for (final reason in _nativeHeld.difference(want)) {
      _nativeHeld.remove(reason);
      try {
        await _agent.release(reason);
      } on Object {
        // The engine's end releases it at the latest.
      }
    }
  }

  void _mirror() {
    if (!_android) return;
    unawaited(
      _agent
          .mirror(
            background: _settings.background,
            autoStart: _settings.autoStart,
          )
          .catchError((Object _) {}),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_agentEvents?.cancel());
    if (_androidInstalled) WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
