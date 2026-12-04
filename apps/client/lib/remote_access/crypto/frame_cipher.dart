import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';

import '../contracts.dart';
import 'codec.dart';

/// Link frame types (protocol §9.3).
abstract final class RemoteFrameType {
  static const hello = 0x01;
  static const open = 0x02;
  static const accept = 0x03;
  static const reject = 0x04;
  static const data = 0x05;
  static const window = 0x06;
  static const close = 0x07;
  static const ctrl = 0x08;
  static const ping = 0x09;
  static const pong = 0x0A;
  static const linkClose = 0x0F;
}

/// Builds the 14-byte frame header (protocol §9.2).
Uint8List remoteFrameHeader({
  required int type,
  required int channelId,
  required int seq,
}) {
  if (channelId < 0 || channelId > 0xffffffff || seq < 0) {
    throw ArgumentError('frame header field out of range');
  }
  final header = Uint8List(RemoteAccessProtocol.headerBytes);
  header[0] = RemoteAccessProtocol.frameVersion;
  header[1] = type;
  header[2] = (channelId >> 24) & 0xff;
  header[3] = (channelId >> 16) & 0xff;
  header[4] = (channelId >> 8) & 0xff;
  header[5] = channelId & 0xff;
  // seq is u64 BE; values stay far below 2^53 (Web-safe).
  final high = seq ~/ 0x100000000;
  final low = seq % 0x100000000;
  for (var i = 0; i < 4; i++) {
    header[6 + i] = (high >> (24 - 8 * i)) & 0xff;
    header[10 + i] = (low >> (24 - 8 * i)) & 0xff;
  }
  return header;
}

/// The header's `seq`, or null when it does not fit in 53 bits.
int? remoteFrameSeq(Uint8List header) {
  if (header.length != RemoteAccessProtocol.headerBytes) return null;
  var high = 0;
  var low = 0;
  for (var i = 0; i < 4; i++) {
    high = high * 256 + header[6 + i];
    low = low * 256 + header[10 + i];
  }
  if (high >= 0x200000) return null;
  return high * 0x100000000 + low;
}

/// XChaCha20-Poly1305-IETF frame cipher for one device-terminated link
/// (protocol §11).
///
/// `nonce = iv || seq_be64`, `aad = "ARL1" || link_id(16) || header(14)`.
/// Each direction must use exactly the previous `seq` + 1, starting where the
/// handshake's HELLO frames left off. Any deviation, any failed tag or any
/// use after a failure throws `RemoteAccessException(PROTOCOL_ERROR)`.
final class RemoteXChaChaFrameCipher implements RemoteFrameCipher {
  RemoteXChaChaFrameCipher({
    required Sodium sodium,
    required Uint8List linkId,
    required Uint8List sendKey,
    required Uint8List sendIv,
    required Uint8List receiveKey,
    required Uint8List receiveIv,
    required int nextSendSeq,
    required int nextReceiveSeq,
  }) : _sodium = sodium,
       _sendKey = sodium.secureCopy(sendKey),
       _receiveKey = sodium.secureCopy(receiveKey),
       _sendIv = Uint8List.fromList(sendIv),
       _receiveIv = Uint8List.fromList(receiveIv),
       _aadPrefix = Uint8List.fromList([...ascii.encode('ARL1'), ...linkId]),
       _nextSend = nextSendSeq,
       _nextReceive = nextReceiveSeq {
    if (linkId.length != 16 ||
        sendKey.length != 32 ||
        receiveKey.length != 32 ||
        sendIv.length != 16 ||
        receiveIv.length != 16) {
      throw ArgumentError('invalid frame cipher material');
    }
  }

  final Sodium _sodium;
  final SecureKey _sendKey;
  final SecureKey _receiveKey;
  final Uint8List _sendIv;
  final Uint8List _receiveIv;
  final Uint8List _aadPrefix;
  int _nextSend;
  int _nextReceive;
  bool _failed = false;
  bool _disposed = false;

  /// The `seq` the next sealed frame must carry.
  int get nextSendSeq => _nextSend;

  /// The `seq` the next opened frame must carry.
  int get nextReceiveSeq => _nextReceive;

  Never _fail() {
    _failed = true;
    throw const RemoteAccessException(RemoteErrorCode.protocolError);
  }

  int _checkHeader(Uint8List header, int expected) {
    if (_failed || _disposed) _fail();
    if (header.length != RemoteAccessProtocol.headerBytes ||
        header[0] != RemoteAccessProtocol.frameVersion ||
        header[1] == RemoteFrameType.hello) {
      _fail();
    }
    final seq = remoteFrameSeq(header);
    if (seq == null || seq != expected) _fail();
    return seq;
  }

  Uint8List _nonce(Uint8List iv, Uint8List header) {
    final nonce = Uint8List(24);
    nonce.setRange(0, 16, iv);
    nonce.setRange(16, 24, header, 6);
    return nonce;
  }

  Uint8List _aad(Uint8List header) {
    final aad = Uint8List(_aadPrefix.length + header.length);
    aad.setRange(0, _aadPrefix.length, _aadPrefix);
    aad.setRange(_aadPrefix.length, aad.length, header);
    return aad;
  }

  @override
  Uint8List seal(Uint8List header, Uint8List plaintext) {
    _checkHeader(header, _nextSend);
    if (plaintext.length > RemoteAccessProtocol.maxFramePayload) _fail();
    final body = _sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
      message: plaintext,
      additionalData: _aad(header),
      nonce: _nonce(_sendIv, header),
      key: _sendKey,
    );
    _nextSend++;
    return body;
  }

  @override
  Uint8List open(Uint8List header, Uint8List body) {
    _checkHeader(header, _nextReceive);
    if (body.length < 16 ||
        body.length > RemoteAccessProtocol.maxFramePayload + 16) {
      _fail();
    }
    final Uint8List plaintext;
    try {
      plaintext = _sodium.crypto.aeadXChaCha20Poly1305IETF.decrypt(
        cipherText: body,
        additionalData: _aad(header),
        nonce: _nonce(_receiveIv, header),
        key: _receiveKey,
      );
    } on Object {
      _fail();
    }
    _nextReceive++;
    return plaintext;
  }

  /// Releases the keys. Later calls throw.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _sendKey.dispose();
    _receiveKey.dispose();
    remoteWipe(_sendIv);
    remoteWipe(_receiveIv);
  }

  @override
  String toString() => 'RemoteXChaChaFrameCipher(<redacted>)';
}
