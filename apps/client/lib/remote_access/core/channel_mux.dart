// Channel multiplexer of one link (protocol §9.3, §13; design §8.1, §8.3):
// odd requester-allocated ids, at most 16 open or pending channels, a
// per-channel and per-direction credit window, WINDOW frames once data was
// consumed, the half-close state machine and channel-scoped CTRL routing.
import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import '../contracts.dart';
import 'link_frames.dart';

/// Thrown by a target-side open handler when the OPEN breaks a link-wide
/// rule (the server-terminated invariant, protocol §10.6): the channel gets
/// REJECT [rejectCode] and the link closes with LINK_CLOSE [linkCode].
class RemoteLinkViolation implements Exception {
  const RemoteLinkViolation({
    this.rejectCode = RemoteErrorCode.unsupportedKind,
    this.linkCode = RemoteErrorCode.protocolError,
  });

  final String rejectCode;
  final String linkCode;

  @override
  String toString() => 'RemoteLinkViolation($rejectCode, $linkCode)';
}

/// The receive window a requester announces for each kind (design §8.3).
int defaultRemoteWindow(String kind) => switch (kind) {
  RemoteChannelKind.egressTcp => 1024 * 1024,
  RemoteChannelKind.attachTerminal => 256 * 1024,
  RemoteChannelKind.spawnConsole => 256 * 1024,
  RemoteChannelKind.attachDesktop => 4 * 1024 * 1024,
  RemoteChannelKind.listSerialPorts => 65536,
  RemoteChannelKind.sessionEnd => 4096,
  _ => 65536,
};

bool _validWindow(Object? value) =>
    value is int &&
    value >= LinkLimits.minWindow &&
    value <= LinkLimits.maxWindow;

typedef MuxFrameSender = void Function(int type, int channel, Uint8List body);
typedef MuxOpenHandler = Future<RemoteChannelAcceptance> Function(
  int channelId,
  Map<String, Object?> payload,
);

class ChannelMux {
  ChannelMux({
    required this.isRequester,
    required MuxFrameSender send,
    required void Function(String code) failLink,
  }) : _send = send,
       _failLink = failLink;

  final bool isRequester;
  final MuxFrameSender _send;
  final void Function(String code) _failLink;

  /// Target side: decides an inbound OPEN. Throws [RemoteAccessException]
  /// (REJECT with its code) or [RemoteLinkViolation].
  MuxOpenHandler? onOpen;

  /// Target side: called after ACCEPT was sent.
  void Function(MuxChannel channel, RemoteChannelAcceptance acceptance)?
  onAccepted;

  /// Inspects channel-scoped CTRL before delivery. Returning false drops the
  /// message (the dispatcher may answer it itself).
  bool Function(MuxChannel channel, Map<String, Object?> message)? ctrlFilter;

  /// Called whenever the number of open or pending channels changes.
  void Function(int count)? onCountChanged;

  final Map<int, MuxChannel> _channels = {};
  final Set<int> _usedIds = {};

  /// Target side: channels we rejected. One requester CLOSE that crossed
  /// the REJECT is still valid for each (protocol §9.3 rule 5).
  final Set<int> _rejectedIds = {};
  int _nextId = 1;
  bool _closed = false;
  String _closeCode = RemoteErrorCode.linkClosed;

  int get activeCount =>
      _channels.values.where((channel) => !channel._fullyClosed).length;

  Iterable<MuxChannel> get channels => _channels.values;

  /// Requester side: OPEN and wait for ACCEPT or REJECT.
  Future<RemoteChannel> open(
    Map<String, Object?> payload, {
    Future<void>? cancel,
  }) async {
    if (!isRequester) throw StateError('Only the requester opens channels.');
    if (_closed) throw RemoteAccessException(_closeCode);
    final kind = payload['kind'];
    if (kind is! String || kind.isEmpty || kind.length > 64) {
      throw ArgumentError.value(payload, 'payload', 'kind');
    }
    final window = payload['window'] ?? defaultRemoteWindow(kind);
    if (!_validWindow(window)) {
      throw ArgumentError.value(window, 'window');
    }
    if (activeCount >= LinkLimits.maxChannels) {
      throw const RemoteAccessException(RemoteErrorCode.channelLimit);
    }
    final id = _nextId;
    if (id > LinkLimits.maxChannelId) {
      throw const RemoteAccessException(RemoteErrorCode.channelLimit);
    }
    _nextId += 2;
    _usedIds.add(id);
    final channel = MuxChannel._(
      this,
      id,
      kind,
      receiveWindow: window as int,
      state: _ChannelState.pending,
    );
    _channels[id] = channel;
    _countChanged();
    _send(
      LinkFrameType.open,
      id,
      encodeJsonBody({...payload, 'window': window}),
    );
    cancel?.then((_) {
      if (channel._state == _ChannelState.pending) {
        unawaited(channel.close());
      }
    }, onError: (Object _) {});
    return channel._accepted.future;
  }

  /// Handles one decrypted non-link frame.
  void handle(int type, int channelId, Uint8List body) {
    if (_closed) return;
    if (channelId == 0) {
      _failLink(RemoteErrorCode.protocolError);
      return;
    }
    switch (type) {
      case LinkFrameType.open:
        _handleOpen(channelId, body);
      case LinkFrameType.accept:
      case LinkFrameType.reject:
        _handleAnswer(type, channelId, body);
      case LinkFrameType.data:
        _channelFor(channelId)?._onData(body);
      case LinkFrameType.window:
        _channelFor(channelId)?._onWindow(body);
      case LinkFrameType.close:
        if (!isRequester &&
            !_channels.containsKey(channelId) &&
            _rejectedIds.remove(channelId)) {
          return;
        }
        _channelFor(channelId, allowPending: true)?._onClose(body);
      case LinkFrameType.ctrl:
        _channelFor(channelId)?._onCtrl(body);
      default:
        _failLink(RemoteErrorCode.protocolError);
    }
  }

  MuxChannel? _channelFor(int id, {bool allowPending = false}) {
    final channel = _channels[id];
    if (channel == null ||
        channel._fullyClosed ||
        channel._remoteClosed ||
        (!allowPending && channel._state == _ChannelState.pending)) {
      _failLink(RemoteErrorCode.protocolError);
      return null;
    }
    return channel;
  }

  void _handleOpen(int id, Uint8List body) {
    if (isRequester ||
        id.isEven ||
        _usedIds.contains(id) ||
        activeCount >= LinkLimits.maxChannels) {
      _failLink(RemoteErrorCode.protocolError);
      return;
    }
    _usedIds.add(id);
    Map<String, Object?> payload;
    try {
      payload = decodeJsonBody(body);
    } on FormatException {
      _send(
        LinkFrameType.reject,
        id,
        encodeJsonBody({'code': RemoteErrorCode.protocolError}),
      );
      return;
    }
    final kind = payload['kind'];
    final window = payload['window'];
    final channel = MuxChannel._(
      this,
      id,
      kind is String && kind.length <= 64 ? kind : '',
      receiveWindow: LinkLimits.minWindow,
      state: _ChannelState.pending,
      info: payload,
    );
    _channels[id] = channel;
    _countChanged();
    if (channel.kind.isEmpty || !_validWindow(window)) {
      channel._reject(RemoteErrorCode.protocolError);
      return;
    }
    channel._sendCredit = window as int;
    final handler = onOpen;
    if (handler == null) {
      channel._reject(RemoteErrorCode.unsupportedKind);
      return;
    }
    unawaited(_decide(channel, handler, payload));
  }

  Future<void> _decide(
    MuxChannel channel,
    MuxOpenHandler handler,
    Map<String, Object?> payload,
  ) async {
    RemoteChannelAcceptance acceptance;
    try {
      acceptance = await handler(channel.id, payload);
    } on RemoteLinkViolation catch (violation) {
      if (!_closed) channel._reject(violation.rejectCode);
      _failLink(violation.linkCode);
      return;
    } on RemoteAccessException catch (error) {
      channel._reject(error.code);
      return;
    } on Object {
      channel._reject(RemoteErrorCode.internal);
      return;
    }
    if (_closed || channel._fullyClosed) {
      unawaited(acceptance.run(channel).catchError((Object _) {}));
      return;
    }
    if (!_validWindow(acceptance.window)) {
      channel._reject(RemoteErrorCode.internal);
      return;
    }
    channel._receiveWindow = acceptance.window;
    channel._receiveAllowance = acceptance.window;
    channel._state = _ChannelState.open;
    _send(
      LinkFrameType.accept,
      channel.id,
      encodeJsonBody({...acceptance.info, 'window': acceptance.window}),
    );
    if (channel._remoteClosed) {
      // The requester closed while the handler decided: finish the close.
      channel._finishRemoteClose();
    }
    onAccepted?.call(channel, acceptance);
  }

  void _handleAnswer(int type, int id, Uint8List body) {
    final channel = _channels[id];
    if (!isRequester ||
        channel == null ||
        channel._state != _ChannelState.pending ||
        channel._fullyClosed) {
      _failLink(RemoteErrorCode.protocolError);
      return;
    }
    Map<String, Object?> payload;
    try {
      payload = decodeJsonBody(body);
    } on FormatException {
      _failLink(RemoteErrorCode.protocolError);
      return;
    }
    if (type == LinkFrameType.reject) {
      final code = payload['code'];
      channel._rejected(code is String ? code : RemoteErrorCode.internal);
      return;
    }
    final window = payload['window'];
    if (!_validWindow(window)) {
      _failLink(RemoteErrorCode.protocolError);
      return;
    }
    channel._sendCredit = window as int;
    channel._info = payload;
    channel._state = _ChannelState.open;
    if (channel._localClosed) {
      // Cancelled while pending; our CLOSE is on its way.
      channel._acceptedLate();
      return;
    }
    channel._accepted.complete(channel);
  }

  void _countChanged() => onCountChanged?.call(activeCount);

  void _forget(MuxChannel channel) {
    // Ids stay in [_usedIds]; the entry itself can go.
    if (identical(_channels[channel.id], channel)) _channels.remove(channel.id);
    _countChanged();
  }

  /// The link is gone: every channel ends with [code], no frames are sent.
  void closeAll(String code) {
    if (_closed) return;
    _closed = true;
    _closeCode = code;
    for (final channel in _channels.values.toList()) {
      channel._terminate(code);
    }
    _channels.clear();
    _countChanged();
  }
}

enum _ChannelState { pending, open }

class MuxChannel implements RemoteChannel {
  MuxChannel._(
    this._mux,
    this.id,
    this.kind, {
    required int receiveWindow,
    required _ChannelState state,
    Map<String, Object?>? info,
  }) : _receiveWindow = receiveWindow,
       _receiveAllowance = receiveWindow,
       _state = state,
       _info = info ?? const {} {
    _accepted.future.ignore();
    _data = StreamController<Uint8List>(
      sync: true,
      onListen: _drain,
      onResume: _drain,
      onCancel: () {
        _discard = true;
        _inbox.clear();
      },
    );
  }

  final ChannelMux _mux;
  @override
  final int id;
  @override
  final String kind;

  Map<String, Object?> _info;
  _ChannelState _state;
  int _receiveWindow;
  int _receiveAllowance;
  int _sendCredit = 0;
  int _consumed = 0;
  bool _localClosed = false;
  bool _remoteClosed = false;
  bool _fullyClosed = false;
  bool _discard = false;
  bool _draining = false;
  String? _closeCode;
  final Queue<Uint8List> _inbox = Queue();
  late final StreamController<Uint8List> _data;
  final _control = StreamController<Map<String, Object?>>();
  int _pendingControl = 0;
  final _done = Completer<String>();
  final _accepted = Completer<RemoteChannel>();
  Completer<void>? _creditWaiter;
  Future<void> _sendChain = Future.value();

  static const _maxPendingControl = 256;

  @override
  Map<String, Object?> get info => _info;

  @override
  Stream<Uint8List> get data => _data.stream;

  @override
  Stream<Map<String, Object?>> get control => _control.stream;

  @override
  Future<String> get done => _done.future;

  @override
  bool get isClosed => _localClosed || _remoteClosed || _fullyClosed;

  /// Send credit currently granted by the peer (tests and adapters).
  int get sendCredit => _sendCredit;

  /// Bytes received but not yet delivered to the data listener.
  int get bufferedBytes =>
      _inbox.fold<int>(0, (total, chunk) => total + chunk.length);

  @override
  Future<void> send(Uint8List bytes) {
    if (isClosed) {
      return Future.error(
        RemoteAccessException(_closeCode ?? RemoteErrorCode.linkClosed),
      );
    }
    if (bytes.isEmpty) return Future.value();
    final next = _sendChain.then((_) => _sendNow(bytes));
    _sendChain = next.catchError((Object _) {});
    return next;
  }

  Future<void> _sendNow(Uint8List bytes) async {
    var offset = 0;
    while (offset < bytes.length) {
      if (isClosed) {
        throw RemoteAccessException(_closeCode ?? RemoteErrorCode.linkClosed);
      }
      if (_sendCredit <= 0) {
        final waiter = _creditWaiter ??= Completer<void>();
        await waiter.future;
        continue;
      }
      final count = min(
        min(bytes.length - offset, LinkLimits.maxPayload),
        _sendCredit,
      );
      _sendCredit -= count;
      _mux._send(
        LinkFrameType.data,
        id,
        Uint8List.sublistView(bytes, offset, offset + count),
      );
      offset += count;
    }
  }

  void _wakeSenders() {
    final waiter = _creditWaiter;
    _creditWaiter = null;
    waiter?.complete();
  }

  @override
  Future<void> sendControl(Map<String, Object?> message) async {
    if (isClosed) {
      throw RemoteAccessException(_closeCode ?? RemoteErrorCode.linkClosed);
    }
    final body = encodeJsonBody(message);
    if (body.length > LinkLimits.maxPayload || message['t'] is! String) {
      throw ArgumentError.value(message, 'message');
    }
    _mux._send(LinkFrameType.ctrl, id, body);
  }

  @override
  Future<void> close([String reason = 'closed']) async {
    if (_fullyClosed || _localClosed) return;
    _localClosed = true;
    _closeCode ??= reason;
    _mux._send(LinkFrameType.close, id, encodeJsonBody({'code': reason}));
    _inbox.clear();
    _closeStreams();
    _wakeSenders();
    if (_state == _ChannelState.pending && !_accepted.isCompleted) {
      _accepted.completeError(RemoteAccessException(reason));
    }
    if (_remoteClosed) _finish(_closeCode!);
  }

  void _onData(Uint8List body) {
    if (body.isEmpty || body.length > LinkLimits.maxPayload) {
      _reset(RemoteErrorCode.protocolError);
      return;
    }
    if (body.length > _receiveAllowance) {
      // The peer exceeded the credit it was given.
      _reset(RemoteErrorCode.protocolError);
      return;
    }
    _receiveAllowance -= body.length;
    if (_localClosed) return;
    if (_discard) {
      _consumed += body.length;
      _returnCredit();
      return;
    }
    _inbox.add(Uint8List.fromList(body));
    _drain();
  }

  void _drain() {
    if (_draining) return;
    _draining = true;
    try {
      while (_inbox.isNotEmpty &&
          _data.hasListener &&
          !_data.isPaused &&
          !_data.isClosed) {
        final chunk = _inbox.removeFirst();
        _data.add(chunk);
        _consumed += chunk.length;
      }
      _returnCredit();
      if (_inbox.isEmpty && _remoteClosed && !_data.isClosed) {
        unawaited(_data.close());
      }
    } finally {
      _draining = false;
    }
  }

  void _returnCredit() {
    if (_consumed == 0 || isClosed) return;
    // Batch WINDOW frames per quarter window. A sender that used its whole
    // credit waits on exactly that much consumed data, which is always at
    // least a quarter window, so batching cannot deadlock.
    if (_consumed < max(1, _receiveWindow ~/ 4)) return;
    final increment = _consumed;
    _consumed = 0;
    _receiveAllowance += increment;
    final body = ByteData(4)..setUint32(0, increment);
    _mux._send(LinkFrameType.window, id, body.buffer.asUint8List());
  }

  void _onWindow(Uint8List body) {
    if (body.length != 4) {
      _reset(RemoteErrorCode.protocolError);
      return;
    }
    final increment = ByteData.sublistView(body).getUint32(0);
    if (increment < 1 ||
        increment > 0x7fffffff ||
        _sendCredit + increment > 0xffffffff) {
      _reset(RemoteErrorCode.protocolError);
      return;
    }
    _sendCredit += increment;
    _wakeSenders();
  }

  void _onCtrl(Uint8List body) {
    Map<String, Object?> message;
    try {
      message = decodeJsonBody(body);
    } on FormatException {
      _reset(RemoteErrorCode.protocolError);
      return;
    }
    if (message['t'] is! String) {
      _reset(RemoteErrorCode.protocolError);
      return;
    }
    if (_localClosed) return;
    final filter = _mux.ctrlFilter;
    if (filter != null && !filter(this, message)) return;
    if (_control.isClosed) return;
    if (!_control.hasListener && ++_pendingControl > _maxPendingControl) {
      _reset(RemoteErrorCode.protocolError);
      return;
    }
    _control.add(message);
  }

  void _onClose(Uint8List body) {
    String code = 'closed';
    try {
      final payload = decodeJsonBody(body);
      if (payload['code'] is String) code = payload['code'] as String;
    } on FormatException {
      // A malformed CLOSE still closes the channel.
    }
    _remoteClosed = true;
    _closeCode ??= code;
    if (_state == _ChannelState.pending && _mux.isRequester) {
      // Only a CLOSE ack of our own cancellation can arrive while pending.
      _finish(_closeCode!);
      return;
    }
    if (_state == _ChannelState.pending) {
      // Target side: the decision is still running; it finishes the close.
      return;
    }
    _finishRemoteClose();
  }

  void _finishRemoteClose() {
    _wakeSenders();
    if (!_localClosed) {
      _localClosed = true;
      _mux._send(
        LinkFrameType.close,
        id,
        encodeJsonBody({'code': _closeCode ?? 'closed'}),
      );
    }
    // Data already received stays readable; the stream ends after it.
    if (_inbox.isEmpty && !_data.isClosed) unawaited(_data.close());
    if (!_control.isClosed) unawaited(_control.close());
    _finish(_closeCode ?? 'closed');
  }

  /// Target side: REJECT closes the channel.
  void _reject(String code) {
    if (!_remoteClosed) _mux._rejectedIds.add(id);
    _closeCode ??= code;
    _localClosed = true;
    _remoteClosed = true;
    _mux._send(LinkFrameType.reject, id, encodeJsonBody({'code': code}));
    _closeStreams();
    _finish(code);
  }

  /// Requester side: the target refused the OPEN.
  void _rejected(String code) {
    _closeCode ??= code;
    _remoteClosed = true;
    _localClosed = true;
    _closeStreams();
    if (!_accepted.isCompleted) {
      _accepted.completeError(RemoteAccessException(code));
    }
    _finish(code);
  }

  /// Requester side: ACCEPT arrived after we had already sent CLOSE.
  void _acceptedLate() {
    if (_remoteClosed) _finish(_closeCode ?? 'closed');
  }

  /// Resets this channel only (credit or framing violation by the peer).
  void _reset(String code) {
    if (_fullyClosed) return;
    _closeCode = code;
    if (!_localClosed) {
      _localClosed = true;
      _mux._send(LinkFrameType.close, id, encodeJsonBody({'code': code}));
    }
    _inbox.clear();
    _closeStreams();
    _wakeSenders();
    if (_remoteClosed) _finish(code);
  }

  void _closeStreams() {
    if (!_data.isClosed) unawaited(_data.close());
    if (!_control.isClosed) unawaited(_control.close());
  }

  void _finish(String code) {
    if (_fullyClosed) return;
    _fullyClosed = true;
    _wakeSenders();
    if (!_done.isCompleted) _done.complete(code);
    if (!_accepted.isCompleted) {
      _accepted.completeError(RemoteAccessException(code));
    }
    _mux._forget(this);
  }

  /// Link-level end: no frames.
  void _terminate(String code) {
    _closeCode ??= code;
    _localClosed = true;
    _remoteClosed = true;
    _inbox.clear();
    _closeStreams();
    _wakeSenders();
    if (!_accepted.isCompleted) {
      _accepted.completeError(RemoteAccessException(code));
    }
    _fullyClosed = true;
    if (!_done.isCompleted) _done.complete(code);
  }
}
