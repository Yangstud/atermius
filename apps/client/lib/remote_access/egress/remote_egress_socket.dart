// Requester side of `egress.tcp` (design §7.6, protocol §14.1): one channel
// to a target client that dials TCP for us, exposed as a dartssh2
// [SSHSocket] so SSH (and Telnet through RelayTelnetChannel) run over it
// unchanged, end to end with the destination. Pure Dart: also used by Web.
import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart' show SSHSocket;

import '../contracts.dart';
import '../core/channel_mux.dart' show MuxChannel;

/// Receive window announced in the egress OPEN (design §8.3).
const remoteEgressWindow = 1024 * 1024;

/// How long [RemoteEgressSocket.close] waits for the target's half of the
/// EOF exchange before it closes the channel anyway.
const remoteEgressCloseGrace = Duration(seconds: 3);

/// The `egress.tcp` OPEN payload. [protocol] is one of ssh, telnet, vnc,
/// rdp or tcp and is used for display on the target only.
Map<String, Object?> remoteEgressOpen({
  required String host,
  required int port,
  required String protocol,
  int window = remoteEgressWindow,
}) => {
  'kind': RemoteChannelKind.egressTcp,
  'host': host,
  'port': port,
  'protocol': protocol,
  'window': window,
};

/// Opens an `egress.tcp` channel to [host]:[port] through [deviceId].
/// Throws [RemoteAccessException] (availability, PIN, REJECT codes).
Future<RemoteChannel> openRemoteEgressChannel({
  required RemoteAccessRequester requester,
  required String deviceId,
  required String host,
  required int port,
  required String protocol,
  RemotePinPrompt? pinPrompt,
  Future<void>? cancel,
}) async {
  final channel = await requester.openChannel(
    RemoteTargetRef(deviceId),
    remoteEgressOpen(host: host, port: port, protocol: protocol),
    pinPrompt: pinPrompt,
    cancel: cancel,
  );
  if (channel.kind != RemoteChannelKind.egressTcp) {
    await channel.close(RemoteErrorCode.protocolError);
    throw const RemoteAccessException(RemoteErrorCode.protocolError);
  }
  return channel;
}

/// [openRemoteEgressChannel] wrapped as an [SSHSocket].
Future<RemoteEgressSocket> connectRemoteEgress({
  required RemoteAccessRequester requester,
  required String deviceId,
  required String host,
  required int port,
  required String protocol,
  RemotePinPrompt? pinPrompt,
  Future<void>? cancel,
}) async => RemoteEgressSocket(
  await openRemoteEgressChannel(
    requester: requester,
    deviceId: deviceId,
    host: host,
    port: port,
    protocol: protocol,
    pinPrompt: pinPrompt,
    cancel: cancel,
  ),
);

/// Byte pipe over one [RemoteChannel].
///
/// * Incoming DATA is passed on as it is read; pausing [stream] pauses the
///   channel, so no credit is returned and the target pauses its TCP read.
/// * Writes are sent in order, one at a time; each waits for credit, so the
///   socket never has more in flight than the target granted. [flush]
///   completes once everything written so far was handed to the link.
/// * The target's CTRL `eof` ends [stream] after the data before it.
///   [close] sends our `eof` after pending writes and closes the channel
///   with `eof` once both directions ended (or after a short grace).
class RemoteEgressSocket implements SSHSocket {
  RemoteEgressSocket(this.channel) {
    _incoming = StreamController<Uint8List>(
      onListen: _listen,
      onPause: () => _dataSubscription?.pause(),
      onResume: () {
        _dataSubscription?.resume();
        _maybeFinishIncoming();
      },
      onCancel: () async {
        final subscription = _dataSubscription;
        _dataSubscription = null;
        await subscription?.cancel();
      },
    );
    _sink = _EgressSink(this);
    _controlSubscription = channel.control.listen(
      _onControl,
      onError: (Object _) {},
    );
    unawaited(channel.done.then(_onChannelDone));
  }

  final RemoteChannel channel;
  late final StreamController<Uint8List> _incoming;
  late final _EgressSink _sink;
  StreamSubscription<Uint8List>? _dataSubscription;
  late final StreamSubscription<Map<String, Object?>> _controlSubscription;
  final _done = Completer<void>();
  final _peerEof = Completer<void>();
  Future<void> _sendTail = Future.value();
  Object? _sendError;
  bool _remoteEof = false;
  bool _localEof = false;
  bool _finishScheduled = false;
  bool _destroyed = false;
  Future<void>? _closing;

  /// The ACCEPT payload: `address` and `family` the target connected to.
  Map<String, Object?> get info => channel.info;

  @override
  Stream<Uint8List> get stream => _incoming.stream;

  @override
  StreamSink<List<int>> get sink => _sink;

  @override
  Future<void> get done => _done.future;

  /// Whether the target closed its sending direction.
  bool get remoteEof => _remoteEof;

  /// The code the channel ended with: `eof` or `closed` for an ordinary
  /// end, the LINK_CLOSE or REJECT code when the target refused it further
  /// (REMOTE_ACCESS_OFF, PEER_DENIED …). Null while the channel is open.
  /// Set before [stream] ends, so whoever sees the end can read it.
  String? get closeCode => _closeCode;
  String? _closeCode;

  void _listen() {
    _dataSubscription = channel.data.listen(
      (chunk) {
        if (!_incoming.isClosed) _incoming.add(chunk);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_incoming.isClosed) _incoming.addError(error, stackTrace);
      },
      onDone: _closeIncoming,
    );
    _maybeFinishIncoming();
  }

  void _onControl(Map<String, Object?> message) {
    if (message['t'] != 'eof' || _remoteEof) return;
    _remoteEof = true;
    if (!_peerEof.isCompleted) _peerEof.complete();
    _maybeFinishIncoming();
    if (_localEof) unawaited(channel.close('eof'));
  }

  /// Ends [stream] once every DATA chunk received before the target's `eof`
  /// was handed on. DATA is delivered synchronously by the channel unless
  /// its subscription is paused; CTRL arrives a microtask later. A timer
  /// therefore runs after every pending delivery; a paused subscription
  /// checks again when it resumes.
  void _maybeFinishIncoming() {
    if (!_remoteEof || _incoming.isClosed || _finishScheduled) return;
    final subscription = _dataSubscription;
    if (subscription == null) return; // finished from _listen
    _finishScheduled = true;
    Timer.run(() {
      _finishScheduled = false;
      if (_incoming.isClosed) return;
      final current = _dataSubscription;
      if (current == null || current.isPaused) return;
      final channel = this.channel;
      if (channel is MuxChannel && channel.bufferedBytes > 0) {
        _maybeFinishIncoming();
        return;
      }
      _closeIncoming();
    });
  }

  void _closeIncoming() {
    if (!_incoming.isClosed) unawaited(_incoming.close());
  }

  void _onChannelDone(String code) {
    _closeCode ??= code;
    // Data already queued in _incoming is still delivered before done.
    _closeIncoming();
    if (!_peerEof.isCompleted) _peerEof.complete();
    unawaited(_controlSubscription.cancel());
    if (!_done.isCompleted) _done.complete();
  }

  void _write(List<int> bytes) {
    if (_localEof || _destroyed || channel.isClosed || bytes.isEmpty) return;
    final copy = Uint8List.fromList(bytes);
    _sendTail = _sendTail.then((_) async {
      if (_sendError != null || channel.isClosed) return;
      try {
        await channel.send(copy);
      } on Object catch (error) {
        _sendError = error;
      }
    });
  }

  @override
  Future<void> flush() async {
    await _sendTail;
    final error = _sendError;
    if (error != null && !channel.isClosed) throw error;
  }

  /// Half-closes our direction: pending writes go first, then CTRL `eof`.
  Future<void> shutdownOutput() async {
    if (_localEof) return;
    _localEof = true;
    await _sendTail;
    if (channel.isClosed) return;
    try {
      await channel.sendControl(const {'t': 'eof'});
    } on Object {
      return;
    }
    if (_remoteEof) await channel.close('eof');
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await shutdownOutput().timeout(remoteEgressCloseGrace, onTimeout: () {});
    if (!channel.isClosed) {
      await _peerEof.future.timeout(remoteEgressCloseGrace, onTimeout: () {});
    }
    await channel.close(_remoteEof ? 'eof' : 'closed');
    _closeIncoming();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _localEof = true;
    unawaited(channel.close('closed'));
    _closeIncoming();
    if (!_done.isCompleted) _done.complete();
  }
}

class _EgressSink implements StreamSink<List<int>> {
  _EgressSink(this._socket);

  final RemoteEgressSocket _socket;
  final _closed = Completer<void>();

  @override
  void add(List<int> data) => _socket._write(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) => _socket.destroy();

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      _socket._write(chunk);
      await _socket._sendTail;
    }
  }

  @override
  Future<void> close() async {
    if (!_closed.isCompleted) {
      _closed.complete(_socket.shutdownOutput());
    }
    return _closed.future;
  }

  @override
  Future<void> get done => _socket.done;
}
