/// In-memory fake SSH server that drives the real dartssh2 [SSHClient] end to
/// end without sockets or real timers, so it also works under `fake_async`.
///
/// One [FakeSshServer] is one connection: hand [FakeSshServer.clientSocket]
/// to `SSHClient` (with `onVerifyHostKey: (_, _) => true`). The server speaks
/// exactly one algorithm per category (curve25519-sha256, ssh-ed25519,
/// aes128-ctr, hmac-sha2-256), all in dartssh2's default `SSHAlgorithms()`,
/// and never advertises strict kex. Rekeying is not supported.
///
/// Authentication is scripted per message through [FakeSshAuthHandler]:
///
/// ```dart
/// final server = FakeSshServer(
///   onAuth: (request) => request.isInfoResponse
///       ? FakeSshAuthStep.success()
///       : FakeSshAuthStep.infoRequest(
///           prompts: [SSHUserInfoPrompt('Password: ', false)],
///         ),
/// );
/// // or: onAuth: fakeSshAuthScript([FakeSshAuthStep.infoRequest(...), ...])
/// ```
///
/// Everything runs on microtasks in the current zone; the only timers are the
/// ones a step's `delay` asks for, and those are cancelled once the connection
/// is closed.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/kex/kex_x25519.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/message/msg_disconnect.dart';
import 'package:dartssh2/src/message/msg_kex.dart';
import 'package:dartssh2/src/message/msg_kex_ecdh.dart';
import 'package:dartssh2/src/message/msg_request.dart';
import 'package:dartssh2/src/message/msg_service.dart';
import 'package:dartssh2/src/message/msg_userauth.dart';
import 'package:dartssh2/src/ssh_kex_utils.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/ssh_packet.dart';
import 'package:dartssh2/src/utils/cipher_ext.dart';
import 'package:pointycastle/export.dart';

/// Decides how the server answers one authentication message.
///
/// Called for every USERAUTH_REQUEST whose method is in
/// [FakeSshServer.authMethods] and for every INFO_RESPONSE. May complete
/// later (fake time) or never; it can also act directly on
/// [FakeSshAuthRequest.server].
typedef FakeSshAuthHandler = FutureOr<FakeSshAuthStep> Function(
  FakeSshAuthRequest request,
);

/// An authentication message received from the client.
class FakeSshAuthRequest {
  FakeSshAuthRequest._({
    required this.server,
    required this.username,
    required this.method,
    this.password,
    this.newPassword,
    this.responses,
  });

  /// The connection the message arrived on.
  final FakeSshServer server;

  /// User name of the request (for an INFO_RESPONSE: of the
  /// keyboard-interactive request that started the exchange).
  final String username;

  /// `none`, `password`, `keyboard-interactive`, `publickey`, ...
  final String method;

  /// The password of a `password` request (the old one for a change).
  final String? password;

  /// The new password of a `password` change request.
  final String? newPassword;

  /// The answers of an SSH_MSG_USERAUTH_INFO_RESPONSE, `null` otherwise.
  final List<String>? responses;

  bool get isInfoResponse => responses != null;

  @override
  String toString() => isInfoResponse
      ? 'FakeSshAuthRequest(info-response $username: $responses)'
      : 'FakeSshAuthRequest($method $username)';
}

/// One server reaction during authentication, optionally after [delay].
class FakeSshAuthStep {
  const FakeSshAuthStep._(this.label, this._action, this.delay);

  /// Never answer: the client is left waiting (a stalled server).
  const FakeSshAuthStep.stall()
    : label = 'stall',
      _action = null,
      delay = Duration.zero;

  /// SSH_MSG_USERAUTH_SUCCESS.
  factory FakeSshAuthStep.success({Duration delay = Duration.zero}) =>
      FakeSshAuthStep._('success', (s) => s.sendAuthSuccess(), delay);

  /// SSH_MSG_USERAUTH_FAILURE; [methods] defaults to the server's methods.
  factory FakeSshAuthStep.failure({
    List<String>? methods,
    bool partialSuccess = false,
    Duration delay = Duration.zero,
  }) => FakeSshAuthStep._(
    'failure',
    (s) => s.sendAuthFailure(methods: methods, partialSuccess: partialSuccess),
    delay,
  );

  /// SSH_MSG_USERAUTH_INFO_REQUEST; the client's answers come back as a new
  /// [FakeSshAuthRequest] with [FakeSshAuthRequest.responses] set.
  factory FakeSshAuthStep.infoRequest({
    String name = '',
    String instruction = '',
    required List<SSHUserInfoPrompt> prompts,
    Duration delay = Duration.zero,
  }) => FakeSshAuthStep._(
    'info-request',
    (s) => s.sendInfoRequest(
      name: name,
      instruction: instruction,
      prompts: prompts,
    ),
    delay,
  );

  /// Close the connection without a word (EOF on the client's stream), like
  /// OpenSSH when LoginGraceTime expires.
  factory FakeSshAuthStep.closeConnection({Duration delay = Duration.zero}) =>
      FakeSshAuthStep._('close', (s) => s.closeConnection(), delay);

  /// SSH_MSG_DISCONNECT with [reasonCode] (default 2, protocol error, which is
  /// what OpenSSH's packet_disconnect sends) and [description].
  factory FakeSshAuthStep.disconnect({
    int reasonCode = 2,
    String description = 'disconnected by fake server',
    Duration delay = Duration.zero,
  }) => FakeSshAuthStep._(
    'disconnect',
    (s) => s.disconnect(reasonCode: reasonCode, description: description),
    delay,
  );

  /// Anything else, e.g. `(s) => s..sendBanner('hi')..sendAuthSuccess()`.
  factory FakeSshAuthStep.custom(
    void Function(FakeSshServer server) action, {
    Duration delay = Duration.zero,
  }) => FakeSshAuthStep._('custom', action, delay);

  final String label;
  final void Function(FakeSshServer server)? _action;

  /// Fake-time delay before the step is applied.
  final Duration delay;

  @override
  String toString() => 'FakeSshAuthStep($label, delay: $delay)';
}

/// Handler that answers authentication messages with [steps] in order and
/// stalls once they run out. `none` requests never reach it.
FakeSshAuthHandler fakeSshAuthScript(List<FakeSshAuthStep> steps) {
  var next = 0;
  return (_) =>
      next < steps.length ? steps[next++] : const FakeSshAuthStep.stall();
}

/// A `session` channel opened by the client.
class FakeSshChannel {
  FakeSshChannel._(this._server, this.localId, this.remoteId, this._maxData);

  final FakeSshServer _server;

  /// Largest CHANNEL_DATA chunk the client accepts.
  final int _maxData;

  /// Channel number on the server side.
  final int localId;

  /// Channel number on the client side.
  final int remoteId;

  /// Channel requests in arrival order (pty-req, env, shell, exec, ...).
  final List<SSH_Message_Channel_Request> requests = [];

  /// Bytes the client sent on this channel.
  final BytesBuilder received = BytesBuilder();

  bool eofReceived = false;
  bool closeReceived = false;
  bool _closeSent = false;

  List<String> get requestTypes => [for (final r in requests) r.requestType];

  String get receivedText => utf8.decode(received.toBytes());

  /// Sends [data] (a `String`, UTF-8 encoded, or bytes) to the client.
  void write(Object data) {
    final bytes = data is String ? utf8.encode(data) : data as List<int>;
    for (var i = 0; i < bytes.length; i += _maxData) {
      final end = i + _maxData < bytes.length ? i + _maxData : bytes.length;
      _server._send(
        SSH_Message_Channel_Data(
          recipientChannel: remoteId,
          data: Uint8List.fromList(bytes.sublist(i, end)),
        ),
      );
    }
  }

  void sendExitStatus(int status) => _server._send(
    SSH_Message_Channel_Request.exitStatus(
      recipientChannel: remoteId,
      exitStatus: status,
    ),
  );

  void sendEof() =>
      _server._send(SSH_Message_Channel_EOF(recipientChannel: remoteId));

  /// Sends SSH_MSG_CHANNEL_CLOSE unless it was already sent.
  void close() {
    if (_closeSent) return;
    _closeSent = true;
    _server._send(SSH_Message_Channel_Close(recipientChannel: remoteId));
  }
}

/// One fake SSH connection; see the library comment.
class FakeSshServer {
  FakeSshServer({
    FakeSshAuthHandler? onAuth,
    this.authMethods = const ['keyboard-interactive', 'password'],
    this.version = 'SSH-2.0-FakeSSH_1.0',
    this.echo = false,
    this.shellOutput,
  }) : onAuth = onAuth ?? acceptAll {
    _toClient.add(Uint8List.fromList(latin1.encode('$version\r\n')));
    _sendPayload(_serverKexInit);
  }

  /// Methods listed in USERAUTH_FAILURE. Requests for any other method (and
  /// `none`, unless listed) are refused without asking [onAuth].
  final List<String> authMethods;

  final FakeSshAuthHandler onAuth;

  /// Identification line sent to the client (without CR LF).
  final String version;

  /// Whether data received on a channel is written back to it.
  final bool echo;

  /// Written to a channel once its `shell` request has been accepted.
  final String? shellOutput;

  /// Default handler: password succeeds; keyboard-interactive asks one hidden
  /// `Password: ` prompt and then succeeds.
  static FakeSshAuthStep acceptAll(FakeSshAuthRequest request) {
    if (request.method == 'keyboard-interactive' && !request.isInfoResponse) {
      return FakeSshAuthStep.infoRequest(
        prompts: [SSHUserInfoPrompt('Password: ', false)],
      );
    }
    return FakeSshAuthStep.success();
  }

  static const hostKeyType = 'ssh-ed25519';

  /// SSH wire encoding of the server's (fixed) host public key.
  static Uint8List get hostKeyBlob => _hostKey.toPublicKey().encode();

  /// `SHA256:<base64>` fingerprint, as passed (UTF-8) to `onVerifyHostKey`.
  static String get hostKeyFingerprint {
    final digest = SHA256Digest().process(hostKeyBlob);
    return 'SHA256:${base64.encode(digest).replaceAll('=', '')}';
  }

  /// The client's end of the connection.
  late final SSHSocket clientSocket = _FakeClientSocket(this);

  /// Every authentication message received, in order (including `none`).
  final List<FakeSshAuthRequest> authRequests = [];

  /// Session channels opened by the client.
  final List<FakeSshChannel> channels = [];

  /// Names of global requests received (all answered with REQUEST_FAILURE).
  final List<String> globalRequests = [];

  /// Errors the server hit (it disconnects after the first one).
  final List<Object> errors = [];

  String? clientVersion;
  bool authenticated = false;

  /// Description of the SSH_MSG_DISCONNECT the client sent, if any.
  String? clientDisconnectDescription;

  /// Methods of the USERAUTH_REQUESTs, in order.
  List<String> get methodsTried => [
    for (final r in authRequests)
      if (!r.isInfoResponse) r.method,
  ];

  List<String> get usernames => [
    for (final r in authRequests)
      if (!r.isInfoResponse) r.username,
  ];

  List<String> get passwords => [
    for (final r in authRequests)
      if (r.password != null) r.password!,
  ];

  List<List<String>> get infoResponses => [
    for (final r in authRequests)
      if (r.responses != null) r.responses!,
  ];

  /// Whether the server stopped serving (it closed, or the client hung up).
  bool get isClosed => _closed;

  /// Whether the client closed or destroyed its socket.
  bool get isClientClosed => _clientDone.isCompleted;

  /// Completes when the client closes or destroys its socket.
  Future<void> get clientClosed => _clientDone.future;

  // --- Scripting actions, usable from steps or directly from a test. ---

  void sendInfoRequest({
    String name = '',
    String instruction = '',
    required List<SSHUserInfoPrompt> prompts,
  }) => _send(
    SSH_Message_Userauth_InfoRequest(
      name: name,
      instruction: instruction,
      lang: '',
      prompts: prompts,
    ),
  );

  void sendAuthSuccess() {
    authenticated = true;
    _send(SSH_Message_Userauth_Success());
  }

  void sendAuthFailure({List<String>? methods, bool partialSuccess = false}) =>
      _send(
        SSH_Message_Userauth_Failure(
          methodsLeft: methods ?? _advertisedMethods,
          partialSuccess: partialSuccess,
        ),
      );

  void sendBanner(String message) =>
      _send(SSH_Message_Userauth_Banner(message: message));

  /// Sends SSH_MSG_DISCONNECT and stops serving. The stream stays open until
  /// the client hangs up (it does so on receipt), so the message cannot be
  /// overtaken by the EOF.
  void disconnect({
    int reasonCode = 2,
    String description = 'disconnected by fake server',
  }) {
    if (_closed) return;
    _send(
      SSH_Message_Disconnect(reasonCode: reasonCode, description: description),
    );
    _stop();
  }

  /// Ends the connection with a plain EOF on the client's stream.
  void closeConnection() {
    _stop();
    if (!_toClient.isClosed) unawaited(_toClient.close());
  }

  /// Disposes the connection (same as [closeConnection]).
  Future<void> close() async => closeConnection();

  // --- Internals. ---

  final _toClient = StreamController<Uint8List>();
  final _clientDone = Completer<void>();
  final _timers = <Timer>{};
  var _closed = false;
  var _authUser = '';

  var _rx = Uint8List(0);
  Uint8List? _rxHead;
  var _rxSeq = 0;
  var _txSeq = 0;
  BlockCipher? _encrypt;
  BlockCipher? _decrypt;
  Mac? _txMac;
  Mac? _rxMac;
  late final Uint8List _clientKexInit;
  BigInt? _secret;
  Uint8List? _exchangeHash;

  static const _cipher = SSHCipherType.aes128ctr;
  static const _mac = SSHMacType.hmacSha256;

  late final Uint8List _serverKexInit = SSH_Message_KexInit(
    kexAlgorithms: [SSHKexType.x25519Rfc.name, SSHKexType.x25519.name],
    serverHostKeyAlgorithms: [hostKeyType],
    encryptionClientToServer: [_cipher.name],
    encryptionServerToClient: [_cipher.name],
    macClientToServer: [_mac.name],
    macServerToClient: [_mac.name],
    compressionClientToServer: ['none'],
    compressionServerToClient: ['none'],
    firstKexPacketFollows: false,
  ).encode();

  List<String> get _advertisedMethods => [
    for (final m in authMethods)
      if (m != 'none') m,
  ];

  void _stop() {
    _closed = true;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
  }

  void _onClientClosed() {
    if (!_clientDone.isCompleted) _clientDone.complete();
    // Deliver the hang-up after the bytes already in flight.
    scheduleMicrotask(closeConnection);
  }

  void _onClientBytes(Uint8List data) {
    if (_closed) return;
    _rx = Uint8List.fromList([..._rx, ...data]);
    try {
      _pump();
    } catch (error) {
      _fail(error);
    }
  }

  void _fail(Object error) {
    errors.add(error);
    if (_closed) return;
    try {
      disconnect(description: 'fake server error: $error');
    } catch (_) {
      closeConnection();
    }
  }

  void _pump() {
    if (clientVersion == null) {
      final end = _rx.indexOf(0x0a);
      if (end < 0) return;
      clientVersion = latin1.decode(_take(end + 1)).trimRight();
      if (!clientVersion!.startsWith('SSH-2.0-')) {
        throw StateError('bad client version: $clientVersion');
      }
    }
    while (!_closed) {
      final payload = _readPacket();
      if (payload == null) return;
      _handle(payload);
      _rxSeq = (_rxSeq + 1) & 0xffffffff;
    }
  }

  Uint8List _take(int length) {
    final taken = Uint8List.sublistView(_rx, 0, length);
    _rx = Uint8List.sublistView(_rx, length);
    return taken;
  }

  Uint8List? _readPacket() {
    final cipher = _decrypt;
    if (cipher == null) {
      if (_rx.length < 4) return null;
      final length = _uint32(_rx);
      _checkLength(length);
      if (_rx.length < 4 + length) return null;
      return _payloadOf(_take(4 + length));
    }
    final block = cipher.blockSize;
    if (_rxHead == null) {
      if (_rx.length < block) return null;
      _rxHead = cipher.processAll(_take(block));
    }
    final head = _rxHead!;
    final length = _uint32(head);
    _checkLength(length);
    final rest = 4 + length - block;
    final mac = _rxMac!;
    if (rest % block != 0) throw StateError('misaligned packet: $length');
    if (_rx.length < rest + mac.macSize) return null;
    final packet = Uint8List(4 + length)
      ..setAll(0, head)
      ..setAll(block, cipher.processAll(_take(rest)));
    _rxHead = null;
    final received = _take(mac.macSize);
    mac
      ..updateAll(_uint32Bytes(_rxSeq))
      ..updateAll(packet);
    final expected = mac.finish();
    for (var i = 0; i < expected.length; i++) {
      if (expected[i] != received[i]) throw StateError('client MAC mismatch');
    }
    return _payloadOf(packet);
  }

  static void _checkLength(int length) {
    if (length < 5 || length > SSHPacket.maxLength) {
      throw StateError('bad packet length $length');
    }
  }

  static Uint8List _payloadOf(Uint8List packet) =>
      Uint8List.sublistView(packet, 5, packet.length - packet[4]);

  static int _uint32(Uint8List bytes) =>
      ByteData.sublistView(bytes, 0, 4).getUint32(0);

  static Uint8List _uint32Bytes(int value) =>
      Uint8List(4)..buffer.asByteData().setUint32(0, value);

  void _send(SSHMessage message) => _sendPayload(message.encode());

  void _sendPayload(Uint8List payload) {
    if (_closed || _toClient.isClosed) return;
    final cipher = _encrypt;
    if (cipher == null) {
      _toClient.add(SSHPacket.pack(payload, align: SSHPacket.minAlign));
    } else {
      final packet = SSHPacket.pack(
        payload,
        align: max(SSHPacket.minAlign, cipher.blockSize),
      );
      final mac = _txMac!
        ..updateAll(_uint32Bytes(_txSeq))
        ..updateAll(packet);
      final macBytes = mac.finish();
      _toClient.add(
        (BytesBuilder(copy: false)
              ..add(cipher.processAll(packet))
              ..add(macBytes))
            .takeBytes(),
      );
    }
    _txSeq = (_txSeq + 1) & 0xffffffff;
  }

  void _handle(Uint8List payload) {
    final reader = SSHMessageReader(payload);
    final id = reader.readUint8();
    switch (id) {
      case SSH_Message_Disconnect.messageId:
        clientDisconnectDescription = SSH_Message_Disconnect.decode(payload)
            .description;
        closeConnection();
      case SSH_Message_KexInit.messageId:
        if (_exchangeHash != null) throw StateError('rekey is not supported');
        _onKexInit(payload);
      case SSH_Message_KexECDH_Init.messageId:
        _onKexEcdhInit(payload);
      case SSH_Message_NewKeys.messageId:
        _decrypt = _cipher.createCipher(
          _derive(SSHDeriveKeyType.clientKey, _cipher.keySize),
          _derive(SSHDeriveKeyType.clientIV, _cipher.ivSize),
          forEncryption: false,
        );
        _rxMac = _mac.createMac(
          _derive(SSHDeriveKeyType.clientMacKey, _mac.keySize),
        );
      case SSH_Message_Service_Request.messageId:
        _send(
          SSH_Message_Service_Accept(
            SSH_Message_Service_Request.decode(payload).serviceName,
          ),
        );
      case SSH_Message_Userauth_Request.messageId:
        _onUserauthRequest(reader);
      case SSH_Message_Userauth_InfoResponse.messageId:
        final responses = SSH_Message_Userauth_InfoResponse.decode(payload)
            .responses;
        _onAuthMessage(
          FakeSshAuthRequest._(
            server: this,
            username: _authUser,
            method: 'keyboard-interactive',
            responses: responses,
          ),
        );
      case SSH_Message_Global_Request.messageId:
        globalRequests.add(reader.readUtf8());
        if (reader.readBool()) _send(SSH_Message_Request_Failure());
      case SSH_Message_Channel_Open.messageId:
        _onChannelOpen(reader);
      case SSH_Message_Channel_Request.messageId:
        _onChannelRequest(payload);
      case SSH_Message_Channel_Data.messageId:
        final channel = _channel(reader.readUint32());
        final data = reader.readString();
        if (channel == null) return;
        channel.received.add(data);
        _send(
          SSH_Message_Channel_Window_Adjust(
            recipientChannel: channel.remoteId,
            bytesToAdd: data.length,
          ),
        );
        if (echo) channel.write(data);
      case SSH_Message_Channel_EOF.messageId:
        _channel(reader.readUint32())?.eofReceived = true;
      case SSH_Message_Channel_Close.messageId:
        final channel = _channel(reader.readUint32());
        channel?.closeReceived = true;
        channel?.close();
      default:
      // IGNORE, DEBUG, UNIMPLEMENTED, WINDOW_ADJUST, extended data and
      // anything unknown are dropped.
    }
  }

  void _onKexInit(Uint8List payload) {
    _clientKexInit = payload;
    final init = SSH_Message_KexInit.decode(payload);
    void require(List<String> offered, String name) {
      if (!offered.contains(name)) {
        throw StateError('client does not offer $name');
      }
    }

    require(init.serverHostKeyAlgorithms, hostKeyType);
    require(init.encryptionClientToServer, _cipher.name);
    require(init.encryptionServerToClient, _cipher.name);
    require(init.macClientToServer, _mac.name);
    require(init.macServerToClient, _mac.name);
    if (!init.kexAlgorithms.contains(SSHKexType.x25519Rfc.name) &&
        !init.kexAlgorithms.contains(SSHKexType.x25519.name)) {
      throw StateError('client does not offer curve25519-sha256');
    }
  }

  void _onKexEcdhInit(Uint8List payload) {
    final clientKey = SSH_Message_KexECDH_Init.decode(payload).ecdhPublicKey;
    final kex = SSHKexX25519();
    final secret = kex.computeSecret(clientKey);
    final hostKey = hostKeyBlob;
    final hash = SSHKexUtils.computeExchangeHash(
      digest: SHA256Digest(),
      clientVersion: clientVersion!,
      serverVersion: version,
      clientKexInit: _clientKexInit,
      serverKexInit: _serverKexInit,
      hostKey: hostKey,
      clientPublicKey: clientKey,
      serverPublicKey: kex.publicKey,
      sharedSecret: secret,
    );
    _secret = secret;
    _exchangeHash = hash;
    _send(
      SSH_Message_KexECDH_Reply(
        hostPublicKey: hostKey,
        ecdhPublicKey: kex.publicKey,
        signature: _hostKey.sign(hash).encode(),
      ),
    );
    _send(SSH_Message_NewKeys());
    _encrypt = _cipher.createCipher(
      _derive(SSHDeriveKeyType.serverKey, _cipher.keySize),
      _derive(SSHDeriveKeyType.serverIV, _cipher.ivSize),
      forEncryption: true,
    );
    _txMac = _mac.createMac(
      _derive(SSHDeriveKeyType.serverMacKey, _mac.keySize),
    );
  }

  /// The first (and only) exchange hash is also the session id.
  Uint8List _derive(SSHDeriveKeyType type, int size) => SSHKexUtils.deriveKey(
    digest: SHA256Digest(),
    sharedSecret: _secret!,
    exchangeHash: _exchangeHash!,
    keyType: type,
    sessionId: _exchangeHash!,
    keySize: size,
  );

  void _onUserauthRequest(SSHMessageReader reader) {
    final user = reader.readUtf8();
    reader.readUtf8(); // service name
    final method = reader.readUtf8();
    String? password;
    String? newPassword;
    if (method == 'password') {
      final change = reader.readBool();
      password = reader.readUtf8();
      if (change) newPassword = reader.readUtf8();
    }
    if (method == 'keyboard-interactive') _authUser = user;
    final request = FakeSshAuthRequest._(
      server: this,
      username: user,
      method: method,
      password: password,
      newPassword: newPassword,
    );
    if (!authMethods.contains(method)) {
      authRequests.add(request);
      if (!authenticated) sendAuthFailure();
      return;
    }
    _onAuthMessage(request);
  }

  void _onAuthMessage(FakeSshAuthRequest request) {
    authRequests.add(request);
    if (authenticated) return;
    Future.sync(() => onAuth(request)).then(_runStep).catchError(_fail);
  }

  void _runStep(FakeSshAuthStep step) {
    final action = step._action;
    if (_closed || action == null) return;
    void run() {
      if (_closed) return;
      try {
        action(this);
      } catch (error) {
        _fail(error);
      }
    }

    if (step.delay <= Duration.zero) {
      run();
      return;
    }
    late final Timer timer;
    timer = Timer(step.delay, () {
      _timers.remove(timer);
      run();
    });
    _timers.add(timer);
  }

  FakeSshChannel? _channel(int localId) =>
      localId < channels.length ? channels[localId] : null;

  void _onChannelOpen(SSHMessageReader reader) {
    final type = reader.readUtf8();
    final sender = reader.readUint32();
    reader.readUint32(); // client window: ignored, tests send little data
    final maxPacket = reader.readUint32();
    if (!authenticated || type != 'session') {
      _send(
        SSH_Message_Channel_Open_Failure(
          recipientChannel: sender,
          reasonCode: SSH_Message_Channel_Open_Failure.codeUnknownChannelType,
          description: 'fake server only opens session channels',
        ),
      );
      return;
    }
    final channel = FakeSshChannel._(
      this,
      channels.length,
      sender,
      max(1, maxPacket - 64),
    );
    channels.add(channel);
    _send(
      SSH_Message_Channel_Confirmation(
        recipientChannel: sender,
        senderChannel: channel.localId,
        initialWindowSize: 1 << 21,
        maximumPacketSize: 32768,
        data: Uint8List(0),
      ),
    );
  }

  void _onChannelRequest(Uint8List payload) {
    SSH_Message_Channel_Request request;
    try {
      request = SSH_Message_Channel_Request.decode(payload);
    } catch (_) {
      final reader = SSHMessageReader(payload)..skip(1);
      request = SSH_Message_Channel_Request(
        recipientChannel: reader.readUint32(),
        requestType: reader.readUtf8(),
        wantReply: reader.readBool(),
      );
    }
    final channel = _channel(request.recipientChannel);
    if (channel == null) return;
    channel.requests.add(request);
    if (request.wantReply) {
      _send(SSH_Message_Channel_Success(recipientChannel: channel.remoteId));
    }
    final output = shellOutput;
    if (request.requestType == 'shell' && output != null) {
      channel.write(output);
    }
  }
}

class _FakeClientSocket implements SSHSocket {
  _FakeClientSocket(this._server);

  final FakeSshServer _server;
  late final _sink = _FakeClientSink(_server);

  @override
  Stream<Uint8List> get stream => _server._toClient.stream;

  @override
  StreamSink<List<int>> get sink => _sink;

  @override
  Future<void> get done => _server._clientDone.future;

  @override
  Future<void> close() {
    _server._onClientClosed();
    return done;
  }

  @override
  void destroy() => _server._onClientClosed();

  @override
  Future<void> flush() async {}
}

/// Delivers client writes to the server one microtask later, in order.
class _FakeClientSink implements StreamSink<List<int>> {
  _FakeClientSink(this._server);

  final FakeSshServer _server;

  @override
  void add(List<int> data) {
    if (_server.isClientClosed) return;
    final bytes = Uint8List.fromList(data);
    scheduleMicrotask(() => _server._onClientBytes(bytes));
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.forEach(add);

  @override
  Future<void> close() {
    _server._onClientClosed();
    return done;
  }

  @override
  Future<void> get done => _server._clientDone.future;
}

/// Test-only Ed25519 host key shared by every [FakeSshServer]; its
/// fingerprint is SHA256:258gS6mqGinyvPWERgFQBYFV/4aKR0j2PQO8DAxaAk4.
final _hostKey = SSHKeyPair.fromPem('''
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACB1TGshCIQLlPcoGCSyhj6s+Rrb8HYi2Ob68HfJ+COm0QAAAJiDRfNcg0Xz
XAAAAAtzc2gtZWQyNTUxOQAAACB1TGshCIQLlPcoGCSyhj6s+Rrb8HYi2Ob68HfJ+COm0Q
AAAEDNbrZAzoa5n+ABgMkjogcvO9YK+lW2IDbJHcGoIrThTnVMayEIhAuU9ygYJLKGPqz5
GtvwdiLY5vrwd8n4I6bRAAAAD2Zha2Utc3NoLXNlcnZlcgECAwQFBg==
-----END OPENSSH PRIVATE KEY-----
''').single;
