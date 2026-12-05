// Control WebSocket client (protocol §6, design §4.2, §7.1): ticket, hello,
// welcome, request/ack with ids, jittered backoff, close-code handling and
// immediate reconnect on connectivity change. It never sends application
// frames on its own: an idle socket carries only WebSocket Ping/Pong.
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:uuid/uuid.dart';

import '../contracts.dart';
import 'control_socket.dart';
import 'remote_access_api.dart';

/// An `error` answer to a control request (protocol §6.2).
class RemoteControlError implements Exception {
  const RemoteControlError(this.code, {this.retryAfter, this.currentSeq});

  final String code;
  final Duration? retryAfter;

  /// Present on STALE_ADVERT (protocol §6.3).
  final int? currentSeq;

  @override
  String toString() => 'RemoteControlError($code)';
}

enum RemoteControlPhase { idle, connecting, online, waiting, stopped }

/// What one control connection announces in `hello`.
class RemoteControlConfig {
  const RemoteControlConfig({required this.primary, required this.roles});

  final bool primary;

  /// Non-empty subset of `target` and `requester`.
  final Set<String> roles;

  @override
  bool operator ==(Object other) =>
      other is RemoteControlConfig &&
      other.primary == primary &&
      other.roles.length == roles.length &&
      other.roles.containsAll(roles);

  @override
  int get hashCode => Object.hash(primary, Object.hashAllUnordered(roles));
}

class RemoteControlClient {
  RemoteControlClient({
    required this.api,
    required this.connector,
    required this.instanceId,
    required this.clientInfo,
    required this.deviceName,
    required this.refreshSession,
    this.onWelcome,
    this.onFrame,
    this.onPhase,
    this.onStopped,
    Random? random,
    this.welcomeTimeout = const Duration(seconds: 10),
    this.requestTimeout = const Duration(seconds: 15),
  }) : _random = random ?? Random.secure();

  final RemoteAccessApi api;
  final RemoteSocketConnector connector;
  final String instanceId;

  /// `client` object of `hello`: `{platform, version}`.
  final Map<String, Object?> Function() clientInfo;
  final String? Function() deviceName;
  final Future<void> Function() refreshSession;

  /// Called after `welcome`, before any queued request. The callee may send
  /// requests (advertise, snapshot, subscribe).
  final void Function(Map<String, Object?> welcome)? onWelcome;
  final void Function(Map<String, Object?> frame)? onFrame;
  final void Function(RemoteControlPhase phase)? onPhase;

  /// The server ended the session for good (4403 or 4409).
  final void Function(int code)? onStopped;
  final Duration welcomeTimeout;
  final Duration requestTimeout;
  final Random _random;

  static const _uuid = Uuid();
  static const maxMessageBytes = 65536;

  RemoteControlConfig? _config;
  RemoteSocket? _socket;
  bool _wanted = false;
  bool _authenticated = false;
  int _failures = 0;
  int _generation = 0;
  Completer<void>? _wake;
  RemoteControlPhase _phase = RemoteControlPhase.idle;
  final Map<String, Completer<void>> _pending = {};
  Duration? _minimumDelay;

  bool get authenticated => _authenticated;
  RemoteControlPhase get phase => _phase;
  RemoteControlConfig? get config => _config;
  int get failures => _failures;

  /// Starts (or reconfigures) the connection. A change of the primary flag
  /// or of the target role on an open socket reconnects at once: `hello` is
  /// the only place where they are announced. The requester role alone
  /// never reconnects; it only decides whether the socket subscribes to
  /// `device.changed`, which the caller does with `subscribe`/`unsubscribe`
  /// frames on the open socket (design I24, protocol §6).
  void configure(RemoteControlConfig config) {
    if (config.roles.isEmpty) throw ArgumentError.value(config, 'config');
    final previous = _config;
    _config = config;
    if (!_wanted) {
      _wanted = true;
      _failures = 0;
      unawaited(_run(++_generation));
      return;
    }
    if (_socket != null && helloDiffers(previous, config)) {
      unawaited(_socket?.close(1000, 'reconfigure'));
    }
  }

  /// Whether a socket opened with [announced] must reconnect to announce
  /// [current]: the primary flag or the target role changed.
  static bool helloDiffers(
    RemoteControlConfig? announced,
    RemoteControlConfig current,
  ) =>
      announced == null ||
      announced.primary != current.primary ||
      announced.roles.contains('target') != current.roles.contains('target');

  /// Closes the socket and stops reconnecting.
  Future<void> stop() async {
    _wanted = false;
    _generation++;
    _authenticated = false;
    _failPending(RemoteErrorCode.linkClosed);
    final socket = _socket;
    _socket = null;
    _wakeUp();
    _setPhase(RemoteControlPhase.idle);
    if (socket != null) await socket.close(1000);
  }

  /// Connectivity came back: skip the remaining backoff.
  void reconnectNow() {
    if (!_wanted) return;
    _failures = 0;
    _wakeUp();
  }

  /// Sends a request and waits for its ack. Throws [RemoteControlError] or
  /// [RemoteAccessException] (LINK_CLOSED when the socket goes away).
  Future<void> request(Map<String, Object?> frame, {Duration? timeout}) {
    final socket = _socket;
    if (socket == null || !_authenticated) {
      return Future.error(
        const RemoteAccessException(RemoteErrorCode.linkClosed),
      );
    }
    final id = _uuid.v4();
    final text = jsonEncode({...frame, 'id': id});
    if (utf8.encode(text).length > maxMessageBytes) {
      return Future.error(ArgumentError.value(frame['type'], 'frame'));
    }
    final completer = Completer<void>();
    _pending[id] = completer;
    socket.sendText(text);
    return completer.future
        .timeout(
          timeout ?? requestTimeout,
          onTimeout: () =>
              throw const RemoteAccessException(RemoteErrorCode.targetTimeout),
        )
        .whenComplete(() => _pending.remove(id));
  }

  /// Fire-and-forget variant of [request]: errors are swallowed.
  void send(Map<String, Object?> frame) {
    unawaited(request(frame).catchError((Object _) {}));
  }

  void _setPhase(RemoteControlPhase phase) {
    if (_phase == phase) return;
    _phase = phase;
    onPhase?.call(phase);
  }

  void _wakeUp() {
    final wake = _wake;
    _wake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  void _failPending(String code) {
    final pending = _pending.values.toList();
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(RemoteAccessException(code));
      }
    }
  }

  /// Backoff `1 + rand(min(60, 2^n))` seconds with full jitter (design §7.1).
  Duration backoffDelay(int failures) {
    final ceiling = min(60, 1 << min(failures, 6));
    final millis = 1000 + (_random.nextDouble() * ceiling * 1000).round();
    return Duration(milliseconds: millis);
  }

  Future<void> _sleep(Duration delay) async {
    final wake = _wake = Completer<void>();
    final timer = Timer(delay, () {
      if (!wake.isCompleted) wake.complete();
    });
    await wake.future;
    timer.cancel();
  }

  Future<void> _run(int generation) async {
    while (_wanted && generation == _generation) {
      final outcome = await _connectOnce(generation);
      if (!_wanted || generation != _generation) return;
      switch (outcome) {
        case _Outcome.stop:
          _wanted = false;
          _setPhase(RemoteControlPhase.stopped);
          return;
        case _Outcome.reconnect:
          continue;
        case _Outcome.backoff:
          var delay = backoffDelay(_failures);
          final minimum = _minimumDelay;
          _minimumDelay = null;
          if (minimum != null && delay < minimum) delay = minimum;
          _failures++;
          _setPhase(RemoteControlPhase.waiting);
          await _sleep(delay);
      }
    }
  }

  Future<_Outcome> _connectOnce(int generation) async {
    _setPhase(RemoteControlPhase.connecting);
    RemoteControlTicket ticket;
    try {
      ticket = await api.createControlTicket(instanceId);
    } on RemoteAccessException catch (error) {
      if (error.code == RemoteErrorCode.rateLimited ||
          error.code == RemoteErrorCode.busy) {
        final retry = error.retryAfter ?? const Duration(seconds: 30);
        _minimumDelay = retry;
      }
      return _Outcome.backoff;
    } on Object {
      return _Outcome.backoff;
    }
    if (generation != _generation) return _Outcome.backoff;
    RemoteSocket socket;
    try {
      socket = await connector(
        api.webSocketUri(RemoteAccessProtocol.controlPath),
        insecure: api.insecure,
      );
      await socket.ready.timeout(welcomeTimeout);
    } on Object {
      return _Outcome.backoff;
    }
    if (generation != _generation || !_wanted) {
      unawaited(socket.close(1000));
      return _Outcome.backoff;
    }
    _socket = socket;
    final welcome = Completer<Map<String, Object?>>();
    final closed = Completer<void>();
    final subscription = socket.stream.listen(
      (message) {
        if (message is! String) return;
        Map<String, Object?> frame;
        try {
          final decoded = jsonDecode(message);
          if (decoded is! Map<String, Object?>) return;
          frame = decoded;
        } on FormatException {
          return;
        }
        if (!welcome.isCompleted) {
          if (frame['type'] == 'welcome' && frame['v'] == 1) {
            welcome.complete(frame);
          }
          return;
        }
        _onFrame(frame);
      },
      onError: (Object _) {
        if (!closed.isCompleted) closed.complete();
      },
      onDone: () {
        if (!closed.isCompleted) closed.complete();
      },
      cancelOnError: true,
    );
    final name = deviceName();
    // The latest configuration: configure() may have changed it while the
    // ticket was fetched, when there was no socket to close yet.
    final config = _config!;
    socket.sendText(
      jsonEncode({
        'type': 'hello',
        'v': 1,
        'ticket': ticket.ticket,
        'instance_id': instanceId,
        'primary': config.primary,
        'roles': (config.roles.toList()..sort()),
        'client': clientInfo(),
        if (name != null && name.isNotEmpty) 'device_name': name,
      }),
    );
    try {
      final hello = await Future.any([
        welcome.future,
        closed.future.then<Map<String, Object?>>(
          (_) => throw const RemoteAccessException(RemoteErrorCode.linkClosed),
        ),
      ]).timeout(welcomeTimeout);
      if (generation != _generation) {
        unawaited(subscription.cancel());
        unawaited(socket.close(1000));
        return _Outcome.backoff;
      }
      _authenticated = true;
      _failures = 0;
      if (helloDiffers(config, _config!)) {
        // Reconfigured after hello was sent (for example the election won
        // meanwhile): `hello` is the only place where the target role and
        // the primary flag are announced, so reconnect with the current
        // ones.
        unawaited(socket.close(1000, 'reconfigure'));
      } else {
        _setPhase(RemoteControlPhase.online);
        onWelcome?.call(hello);
      }
    } on Object {
      // No welcome: fall through to the close handling below.
      unawaited(socket.close(1000));
    }
    await closed.future;
    // Not awaited: the stream is done, and a finished subscription's cancel
    // future belongs to the root zone (it would stall fake-clock tests).
    unawaited(subscription.cancel());
    if (identical(_socket, socket)) _socket = null;
    final wasAuthenticated = _authenticated;
    _authenticated = false;
    _failPending(RemoteErrorCode.linkClosed);
    if (generation != _generation || !_wanted) return _Outcome.backoff;
    final code = socket.closeCode;
    if (wasAuthenticated &&
        code == 1000 &&
        socket.closeReason == 'reconfigure') {
      return _Outcome.reconnect;
    }
    switch (code) {
      case 4401:
        try {
          await refreshSession();
        } on Object {
          return _Outcome.backoff;
        }
        // A failing refresh loop still backs off.
        return _failures++ == 0 ? _Outcome.reconnect : _Outcome.backoff;
      case 4403:
      case 4409:
        onStopped?.call(code!);
        return _Outcome.stop;
      case 4429:
        _minimumDelay = const Duration(seconds: 30);
        return _Outcome.backoff;
      default:
        return _Outcome.backoff;
    }
  }

  void _onFrame(Map<String, Object?> frame) {
    final type = frame['type'];
    if (type == 'ack' || type == 'error') {
      final id = frame['id'];
      final completer = id is String ? _pending.remove(id) : null;
      if (completer == null || completer.isCompleted) return;
      if (type == 'ack') {
        completer.complete();
      } else {
        final code = frame['code'];
        final retry = frame['retry_after'];
        final seq = frame['current_seq'];
        completer.completeError(
          RemoteControlError(
            code is String ? code : RemoteErrorCode.internal,
            retryAfter: retry is int ? Duration(seconds: retry) : null,
            currentSeq: seq is int ? seq : null,
          ),
        );
      }
      return;
    }
    onFrame?.call(frame);
  }
}

enum _Outcome { reconnect, backoff, stop }
