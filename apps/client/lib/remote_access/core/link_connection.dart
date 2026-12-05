// One link WebSocket (protocol §9, §11): first frame and pairing, strict
// per-direction sequence numbers, HELLO transport for the C1 handshake, AEAD
// for every other frame after the handshake, PING/PONG, LINK_CLOSE and the
// channel multiplexer.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import '../../api/insecure_server.dart';
import '../contracts.dart';
import 'channel_mux.dart';
import 'control_socket.dart';
import 'link_frames.dart';

enum RemoteLinkRole { requester, target }

class RemoteLinkConnection implements RemoteHandshakeTransport {
  RemoteLinkConnection._(this._socket, this.role, this.linkId) {
    mux = ChannelMux(
      isRequester: role == RemoteLinkRole.requester,
      send: sendFrame,
      failLink: fail,
    );
  }

  static const pairingTimeout = Duration(seconds: 25);
  static const _maxQueuedFrames = 64;
  static const _maxQueuedHellos = 8;

  /// Connects `/remote/v1/link`, sends the ticket and waits for `linked`.
  /// Throws [RemoteAccessException] when pairing fails.
  static Future<RemoteLinkConnection> connect({
    required RemoteSocketConnector connector,
    required Uri uri,
    required InsecureServerPermission? insecure,
    required String ticket,
    required RemoteLinkRole role,
    required String linkId,
    required String expectedPeerDeviceId,
    String? expectedTerminator,
    Duration timeout = pairingTimeout,
  }) async {
    RemoteSocket socket;
    try {
      socket = await connector(uri, insecure: insecure);
      await socket.ready.timeout(const Duration(seconds: 15));
    } on RemoteSocketHandshakeException catch (error) {
      throw RemoteAccessException(
        error.statusCode == 503
            ? RemoteErrorCode.busy
            : RemoteErrorCode.linkClosed,
      );
    } on RemoteAccessException {
      rethrow;
    } on Object {
      throw const RemoteAccessException(RemoteErrorCode.linkClosed);
    }
    final connection = RemoteLinkConnection._(socket, role, linkId);
    connection._expectedPeer = expectedPeerDeviceId;
    connection._expectedTerminator = expectedTerminator;
    connection._listen();
    socket.sendText(jsonEncode({'type': 'link', 'v': 1, 'ticket': ticket}));
    try {
      await connection._linked.future.timeout(timeout);
    } on TimeoutException {
      connection.fail(RemoteErrorCode.targetTimeout);
      throw const RemoteAccessException(RemoteErrorCode.targetTimeout);
    }
    return connection;
  }

  final RemoteSocket _socket;
  final RemoteLinkRole role;
  final String linkId;
  late final ChannelMux mux;

  String? _expectedPeer;
  String? _expectedTerminator;
  final _linked = Completer<void>();
  late String terminator;
  late String peerDeviceId;
  String? peerInstanceId;
  late String peerKind;

  StreamSubscription<Object?>? _subscription;
  int _inSeq = 0;
  int _outSeq = 0;
  bool _peerLeftHandshake = false;
  bool _secured = false;
  RemoteFrameCipher? _cipher;
  final Queue<Uint8List> _hellos = Queue();
  Completer<void>? _helloWaiter;
  final Queue<LinkFrame> _queued = Queue();
  final _linkControl = StreamController<Map<String, Object?>>();
  bool _closed = false;
  String? _closeCode;
  final _done = Completer<String>();

  bool get isClosed => _closed;
  bool get isSecured => _secured;
  String? get closeCode => _closeCode;

  /// Completes with the LINK_CLOSE code (or the mapped socket close code).
  Future<String> get done => _done.future;

  /// Channel-0 CTRL messages after the handshake (protocol §12).
  Stream<Map<String, Object?>> get linkControl => _linkControl.stream;

  void _listen() {
    _subscription = _socket.stream.listen(
      _onMessage,
      onError: (Object _) => _finish(RemoteErrorCode.linkClosed),
      onDone: () => _finish(
        _closeCode ?? linkCodeForClose(_socket.closeCode, _socket.closeReason),
      ),
      cancelOnError: true,
    );
  }

  void _onMessage(Object? message) {
    if (_closed) return;
    if (!_linked.isCompleted) {
      if (message is! String) {
        fail(RemoteErrorCode.protocolError);
        return;
      }
      _onPairingText(message);
      return;
    }
    if (message is! List<int>) {
      // After `linked` only binary frames are allowed.
      fail(RemoteErrorCode.protocolError);
      return;
    }
    LinkFrame frame;
    try {
      frame = decodeLinkFrame(message);
    } on FormatException {
      fail(RemoteErrorCode.protocolError);
      return;
    }
    if (frame.seq != _inSeq) {
      fail(RemoteErrorCode.protocolError);
      return;
    }
    _inSeq++;
    if (frame.type == LinkFrameType.hello) {
      if (frame.channel != 0 ||
          _peerLeftHandshake ||
          _secured ||
          _hellos.length >= _maxQueuedHellos) {
        fail(RemoteErrorCode.protocolError);
        return;
      }
      _hellos.add(Uint8List.fromList(frame.body));
      final waiter = _helloWaiter;
      _helloWaiter = null;
      waiter?.complete();
      return;
    }
    _peerLeftHandshake = true;
    if (!_secured) {
      if (frame.type == LinkFrameType.linkClose) {
        _onLinkClose(frame.body, sealed: false);
        return;
      }
      if (_queued.length >= _maxQueuedFrames) {
        fail(RemoteErrorCode.protocolError);
        return;
      }
      _queued.add(frame);
      return;
    }
    _process(frame);
  }

  void _onPairingText(String text) {
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      fail(RemoteErrorCode.protocolError);
      return;
    }
    if (decoded is! Map) {
      fail(RemoteErrorCode.protocolError);
      return;
    }
    if (decoded['type'] == 'waiting') return;
    if (decoded['type'] != 'linked') {
      fail(RemoteErrorCode.protocolError);
      return;
    }
    final peer = decoded['peer'];
    final expectedRole = role == RemoteLinkRole.requester
        ? 'requester'
        : 'target';
    final terminatorValue = decoded['terminator'];
    if (decoded['link_id'] != linkId ||
        decoded['role'] != expectedRole ||
        (terminatorValue != 'device' && terminatorValue != 'server') ||
        (_expectedTerminator != null &&
            terminatorValue != _expectedTerminator) ||
        peer is! Map ||
        peer['device_id'] != _expectedPeer ||
        (peer['kind'] != 'device' && peer['kind'] != 'server')) {
      fail(RemoteErrorCode.protocolError);
      return;
    }
    // A requester only ever talks to a device-terminated link.
    if (role == RemoteLinkRole.requester && terminatorValue != 'device') {
      fail(RemoteErrorCode.protocolError);
      return;
    }
    terminator = terminatorValue as String;
    peerDeviceId = peer['device_id'] as String;
    final instance = peer['instance_id'];
    peerInstanceId = instance is String ? instance : null;
    peerKind = peer['kind'] as String;
    _linked.complete();
  }

  void _process(LinkFrame frame) {
    Uint8List body;
    final cipher = _cipher;
    if (cipher != null) {
      try {
        body = cipher.open(frame.header, frame.body);
      } on Object {
        fail(RemoteErrorCode.protocolError);
        return;
      }
    } else {
      body = frame.body;
    }
    switch (frame.type) {
      case LinkFrameType.ping:
        if (frame.channel != 0 || body.length != 8) {
          fail(RemoteErrorCode.protocolError);
          return;
        }
        sendFrame(LinkFrameType.pong, 0, body);
      case LinkFrameType.pong:
        if (frame.channel != 0) fail(RemoteErrorCode.protocolError);
      case LinkFrameType.linkClose:
        if (frame.channel != 0) {
          fail(RemoteErrorCode.protocolError);
          return;
        }
        _onLinkClose(body, sealed: true);
      case LinkFrameType.ctrl when frame.channel == 0:
        Map<String, Object?> message;
        try {
          message = decodeJsonBody(body);
        } on FormatException {
          fail(RemoteErrorCode.protocolError);
          return;
        }
        if (message['t'] is! String) {
          fail(RemoteErrorCode.protocolError);
          return;
        }
        if (!_linkControl.isClosed) _linkControl.add(message);
      default:
        mux.handle(frame.type, frame.channel, body);
    }
  }

  void _onLinkClose(Uint8List body, {required bool sealed}) {
    var code = RemoteErrorCode.linkClosed;
    try {
      final payload = decodeJsonBody(body);
      final value = payload['code'];
      if (value is String && value.length <= 64) code = value;
    } on Object {
      // An unreadable LINK_CLOSE still closes the link.
    }
    _closed = true;
    _closeCode = code;
    unawaited(_socket.close(linkCloseCodeFor(code)));
    _finish(code);
  }

  /// The handshake is complete: later frames use [cipher] (null on a
  /// server-terminated link, whose frames are plaintext). Frames that
  /// arrived meanwhile are processed now, in order.
  void secure(RemoteFrameCipher? cipher) {
    if (_secured || _closed) return;
    _cipher = cipher;
    _secured = true;
    while (_queued.isNotEmpty && !_closed) {
      _process(_queued.removeFirst());
    }
  }

  @override
  Future<Uint8List> receiveHello() async {
    while (true) {
      if (_hellos.isNotEmpty) return _hellos.removeFirst();
      if (_closed) {
        throw RemoteAccessException(_closeCode ?? RemoteErrorCode.linkClosed);
      }
      final waiter = _helloWaiter ??= Completer<void>();
      await waiter.future;
    }
  }

  /// Puts a HELLO body back in front of the queue (the dispatcher peeks at
  /// the first one before the C1 handshake reads it).
  void unreadHello(Uint8List body) => _hellos.addFirst(body);

  @override
  void sendHello(Uint8List body) => sendFrame(LinkFrameType.hello, 0, body);

  void sendLinkControl(Map<String, Object?> message) =>
      sendFrame(LinkFrameType.ctrl, 0, encodeJsonBody(message));

  void sendFrame(int type, int channel, Uint8List plaintext) {
    if (_closed) return;
    if (plaintext.length > LinkLimits.maxPayload) {
      throw ArgumentError.value(plaintext.length, 'plaintext', 'too large');
    }
    final header = encodeLinkHeader(type, channel, _outSeq++);
    final cipher = _cipher;
    final body = type != LinkFrameType.hello && cipher != null
        ? cipher.seal(header, plaintext)
        : plaintext;
    final frame = Uint8List(header.length + body.length)
      ..setAll(0, header)
      ..setAll(header.length, body);
    _socket.sendBytes(frame);
  }

  /// Sends LINK_CLOSE [code] and closes the socket with the mapped code
  /// (protocol §9.3 rule 6).
  void fail(String code) {
    if (_closed) return;
    if (_linked.isCompleted) {
      try {
        sendFrame(LinkFrameType.linkClose, 0, encodeJsonBody({'code': code}));
      } on Object {
        // The socket may already be gone.
      }
    }
    _closed = true;
    _closeCode = code;
    unawaited(_socket.close(linkCloseCodeFor(code)));
    if (!_linked.isCompleted) {
      _linked.completeError(RemoteAccessException(code));
      _linked.future.ignore();
    }
    _finish(code);
  }

  /// Normal close (LINK_CLOSED), or [code] when given.
  void close([String code = RemoteErrorCode.linkClosed]) => fail(code);

  void _finish(String code) {
    _closed = true;
    _closeCode ??= code;
    if (!_linked.isCompleted) {
      _linked.completeError(RemoteAccessException(_closeCode!));
      _linked.future.ignore();
    }
    mux.closeAll(_closeCode!);
    _queued.clear();
    final waiter = _helloWaiter;
    _helloWaiter = null;
    waiter?.complete();
    if (!_linkControl.isClosed) unawaited(_linkControl.close());
    if (!_done.isCompleted) _done.complete(_closeCode!);
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) unawaited(subscription.cancel());
  }
}
