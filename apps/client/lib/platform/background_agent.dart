import 'dart:async';

import 'package:flutter/services.dart';

import 'background_agent_platform_stub.dart'
    if (dart.library.io) 'background_agent_platform_io.dart'
    as platform;

/// Reasons the Android background agent keeps the process running for.
/// `mcp` is held through the MCP lease (`atermius/mcp_foreground`), `boot`
/// only by the native boot receiver; Dart acquires the others here.
abstract final class BackgroundAgentReason {
  static const mcp = 'mcp';
  static const remoteAccess = 'remote_access';
  static const boot = 'boot';

  static final pattern = RegExp(r'^[a-z][a-z_]{0,31}$');
}

/// Localized texts of the agent's notification. Lines name each active
/// reason; the notification lists them.
class BackgroundAgentTexts {
  const BackgroundAgentTexts({
    this.channelName = 'Background service',
    this.title = 'Atermius is running in the background',
    this.stop = 'Stop',
    this.labels = const {
      BackgroundAgentReason.remoteAccess: 'Remote access',
      BackgroundAgentReason.boot: 'Starting',
    },
  });

  final String channelName;
  final String title;
  final String stop;

  /// Reason → its line in the notification.
  final Map<String, String> labels;

  static const maxLength = 160;

  static String _clip(String value) {
    final single = value.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();
    return single.length <= maxLength ? single : single.substring(0, maxLength);
  }

  Map<String, Object> toArguments() => {
    'channelName': _clip(channelName),
    'title': _clip(title),
    'stopLabel': _clip(stop),
    'labels': {
      for (final MapEntry(:key, :value) in labels.entries)
        if (BackgroundAgentReason.pattern.hasMatch(key)) key: _clip(value),
    },
  };
}

/// What the native side answered for a reason.
class BackgroundAgentGrant {
  const BackgroundAgentGrant({
    required this.active,
    required this.notifications,
  });

  static const unavailable = BackgroundAgentGrant(
    active: false,
    notifications: false,
  );

  /// The foreground service runs and holds the reason.
  final bool active;

  /// Its notification (with the Stop action) can be shown.
  final bool notifications;
}

/// The agent as the native side sees it.
class BackgroundAgentState {
  const BackgroundAgentState({
    this.active = false,
    this.reasons = const [],
    this.notifications = false,
  });

  final bool active;
  final List<String> reasons;

  /// Notifications could be shown now (permission, app and channel).
  final bool notifications;
}

sealed class BackgroundAgentEvent {
  const BackgroundAgentEvent();
}

/// The native side ended [reasons]: `run_stopped` (the notification's Stop:
/// for this run only, settings untouched), `replaced` (a newer engine took
/// the reason), `task_removed`, `timeout` or `service_destroyed`.
final class BackgroundAgentStopped extends BackgroundAgentEvent {
  const BackgroundAgentStopped(this.reasons, this.cause);
  final List<String> reasons;
  final String cause;
}

/// Whether the notification can be shown changed.
final class BackgroundAgentNotifications extends BackgroundAgentEvent {
  const BackgroundAgentNotifications(this.visible);
  final bool visible;
}

/// Thin, validated wrapper for `atermius/background_agent` (Android).
///
/// Only reason names, display strings and two booleans cross the channel;
/// no token, host, session or account data ever does. Elsewhere every call
/// answers as if nothing were running.
class BackgroundAgent {
  BackgroundAgent({
    this.channel = const MethodChannel('atermius/background_agent'),
    bool? supported,
    this.requestTimeout = const Duration(seconds: 12),
  }) : supported = supported ?? platform.backgroundAgentSupported;

  static final instance = BackgroundAgent();

  static const causes = {
    'run_stopped',
    'replaced',
    'task_removed',
    'timeout',
    'service_destroyed',
  };

  final MethodChannel channel;
  final bool supported;
  final Duration requestTimeout;
  final _events = StreamController<BackgroundAgentEvent>.broadcast(sync: true);
  bool _listening = false;

  Stream<BackgroundAgentEvent> get events {
    _listen();
    return _events.stream;
  }

  void _listen() {
    if (_listening || !supported) return;
    _listening = true;
    channel.setMethodCallHandler(_onNativeCall);
  }

  Future<Object?> _onNativeCall(MethodCall call) async {
    final arguments = call.arguments;
    if (arguments is! Map) return null;
    switch (call.method) {
      case 'stopped':
        final cause = arguments['cause'];
        final reasons = arguments['reasons'];
        _events.add(
          BackgroundAgentStopped([
            if (reasons is List)
              for (final reason in reasons)
                if (reason is String &&
                    BackgroundAgentReason.pattern.hasMatch(reason))
                  reason,
          ], cause is String && causes.contains(cause) ? cause : 'unknown'),
        );
      case 'notifications':
        _events.add(BackgroundAgentNotifications(arguments['visible'] == true));
    }
    return null;
  }

  static void _checkReason(String reason) {
    if (!BackgroundAgentReason.pattern.hasMatch(reason) ||
        reason == BackgroundAgentReason.mcp ||
        reason == BackgroundAgentReason.boot) {
      throw ArgumentError.value(reason, 'reason');
    }
  }

  /// Keeps the process running for [reason]. Android only starts the
  /// service while the app is visible or the service already runs.
  Future<BackgroundAgentGrant> acquire(
    String reason, {
    BackgroundAgentTexts texts = const BackgroundAgentTexts(),
  }) async {
    if (!supported) return BackgroundAgentGrant.unavailable;
    _checkReason(reason);
    _listen();
    final reply = await channel
        .invokeMapMethod<String, Object?>('acquire', {
          'reason': reason,
          ...texts.toArguments(),
        })
        .timeout(requestTimeout);
    return BackgroundAgentGrant(
      active: reply?['active'] == true,
      notifications: reply?['notifications'] == true,
    );
  }

  Future<void> release(String reason) async {
    if (!supported) return;
    _checkReason(reason);
    await channel
        .invokeMethod<void>('release', {'reason': reason})
        .timeout(requestTimeout);
  }

  /// Renews the notification's texts (for example after a language change).
  Future<void> setTexts(BackgroundAgentTexts texts) async {
    if (!supported) return;
    await channel
        .invokeMethod<void>('texts', texts.toArguments())
        .timeout(requestTimeout);
  }

  /// Copies the two settings where the boot receiver can read them before
  /// any Dart runs (`SharedPreferences("atermius_background")`, excluded
  /// from backups).
  Future<void> mirror({
    required bool background,
    required bool autoStart,
  }) async {
    if (!supported) return;
    await channel
        .invokeMethod<void>('mirror', {
          'background': background,
          'autoStart': background && autoStart,
        })
        .timeout(requestTimeout);
  }

  /// This device's id for the settings file, hashed natively from
  /// `ANDROID_ID`. Null when unavailable.
  Future<String?> deviceId() async {
    if (!supported) return null;
    final id = await channel
        .invokeMethod<String>('deviceId')
        .timeout(requestTimeout);
    return id != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(id) ? id : null;
  }

  Future<BackgroundAgentState> state() async {
    if (!supported) return const BackgroundAgentState();
    final reply = await channel
        .invokeMapMethod<String, Object?>('state')
        .timeout(requestTimeout);
    final reasons = reply?['reasons'];
    return BackgroundAgentState(
      active: reply?['active'] == true,
      reasons: [
        if (reasons is List)
          for (final reason in reasons)
            if (reason is String &&
                BackgroundAgentReason.pattern.hasMatch(reason))
              reason,
      ],
      notifications: reply?['notifications'] == true,
    );
  }

  /// Asks for the notification permission (Android 13 and later) when the
  /// app is visible; Android itself stops asking after a refusal.
  Future<void> requestNotifications() async {
    if (!supported) return;
    await channel
        .invokeMethod<void>('requestNotifications')
        .timeout(requestTimeout);
  }

  void dispose() {
    if (_listening) channel.setMethodCallHandler(null);
    _listening = false;
    unawaited(_events.close());
  }
}
