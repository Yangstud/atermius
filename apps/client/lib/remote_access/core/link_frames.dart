// Link frame layout (protocol §9.2, §9.3) and the LINK_CLOSE close-code
// mapping (§16.2).
import 'dart:convert';
import 'dart:typed_data';

abstract final class LinkFrameType {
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

  static bool isKnown(int type) =>
      (type >= hello && type <= pong) || type == linkClose;
}

abstract final class LinkLimits {
  static const headerBytes = 14;
  static const maxPayload = 32768;
  static const tagBytes = 16;
  static const maxBody = maxPayload + tagBytes;
  static const maxChannels = 16;
  static const minWindow = 4096;
  static const maxWindow = 16 * 1024 * 1024;
  static const maxChannelId = 0x7fffffff;
}

class LinkFrame {
  const LinkFrame(this.type, this.channel, this.seq, this.header, this.body);

  final int type;
  final int channel;
  final int seq;

  /// The 14 header bytes exactly as received (AEAD additional data).
  final Uint8List header;
  final Uint8List body;
}

Uint8List encodeLinkHeader(int type, int channel, int seq) {
  final header = ByteData(LinkLimits.headerBytes)
    ..setUint8(0, 1)
    ..setUint8(1, type)
    ..setUint32(2, channel)
    ..setUint32(6, seq >> 32)
    ..setUint32(10, seq & 0xffffffff);
  return header.buffer.asUint8List();
}

/// Parses one binary WebSocket message. Throws [FormatException] on a bad
/// version, type or size; sequence checking is the caller's.
LinkFrame decodeLinkFrame(List<int> message) {
  final bytes = message is Uint8List ? message : Uint8List.fromList(message);
  if (bytes.length < LinkLimits.headerBytes) {
    throw const FormatException('Short link frame.');
  }
  if (bytes.length - LinkLimits.headerBytes > LinkLimits.maxBody) {
    throw const FormatException('Oversized link frame.');
  }
  final view = ByteData.sublistView(bytes);
  if (view.getUint8(0) != 1) {
    throw const FormatException('Unknown link frame version.');
  }
  final type = view.getUint8(1);
  if (!LinkFrameType.isKnown(type)) {
    throw const FormatException('Unknown link frame type.');
  }
  final high = view.getUint32(6);
  if (high >= 0x200000) {
    // Beyond 2^53; no link lives that long.
    throw const FormatException('Link sequence out of range.');
  }
  final seq = high * 0x100000000 + view.getUint32(10);
  return LinkFrame(
    type,
    view.getUint32(2),
    seq,
    Uint8List.sublistView(bytes, 0, LinkLimits.headerBytes),
    Uint8List.sublistView(bytes, LinkLimits.headerBytes),
  );
}

Uint8List encodeJsonBody(Map<String, Object?> value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));

/// Decodes a JSON object body; throws [FormatException] otherwise.
Map<String, Object?> decodeJsonBody(List<int> body) {
  final decoded = jsonDecode(utf8.decode(body));
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Expected a JSON object.');
  }
  return decoded;
}

/// Handshake reject codes (protocol §16.1) that map to close 4403.
const _refusalCodes = {
  'REMOTE_ACCESS_OFF',
  'DEVICE_LOCKED',
  'GRANT_REVOKED',
  'PEER_DENIED',
  'PEER_NOT_ALLOWED',
  'ACCOUNT_MISMATCH',
  'PEER_UNKNOWN',
  'PEER_KEY_CHANGED',
  'HELLO_REPLAYED',
  'BAD_SIGNATURE',
  'UNSUPPORTED_SUITE',
  'GRANT_UNKNOWN',
  'PIN_REQUIRED',
  'PIN_INVALID',
  'PIN_LOCKED',
  'PIN_HARD_LOCKED',
  'PIN_CHANGED',
  'PIN_CANCELLED',
  'PIN_ATTEMPTS_EXHAUSTED',
  'TARGET_UNVERIFIED',
  'UNVERIFIED_DECLINED',
  'HANDSHAKE_RATE_LIMITED',
  'SERVER_GRANT_INVALID',
};

/// The WebSocket close code a LINK_CLOSE sender uses for its own socket.
int linkCloseCodeFor(String code) {
  if (code == 'LINK_CLOSED') return 1000;
  if (code == 'PROTOCOL_ERROR') return 4400;
  if (code == 'HANDSHAKE_TIMEOUT') return 4408;
  if (_refusalCodes.contains(code)) return 4403;
  return 4500;
}

/// Best-effort reverse mapping of a link WebSocket close code (§9.4) to a
/// RemoteErrorCode, for a socket that closed without a readable LINK_CLOSE.
String linkCodeForCloseCode(int? closeCode) => switch (closeCode) {
  1000 => 'LINK_CLOSED',
  4400 => 'PROTOCOL_ERROR',
  4401 => 'LINK_CLOSED',
  4403 => 'REMOTE_ACCESS_OFF',
  4404 => 'REMOTE_DEVICE_NOT_FOUND',
  4408 => 'REMOTE_TARGET_TIMEOUT',
  4409 => 'LINK_CLOSED',
  4410 => 'LINK_CLOSED',
  4429 => 'REMOTE_LIMIT_REACHED',
  _ => 'LINK_CLOSED',
};

/// Close reasons the server puts on a link socket that name the refusal
/// more precisely than the close code (protocol §9.4): a declined offer
/// (`link.decline` code), a revoked device and the pairing timeout.
const _closeReasonCodes = {
  4403: {
    'REMOTE_ACCESS_OFF',
    'DEVICE_LOCKED',
    'PEER_DENIED',
    'LIMIT',
    'GRANT_REVOKED',
    'SERVER_GRANT_INVALID',
  },
  4404: {'REMOTE_TARGET_TIMEOUT', 'REMOTE_TARGET_OFFLINE'},
  4408: {'REMOTE_TARGET_TIMEOUT'},
};

/// [linkCodeForCloseCode], refined by the socket's close [reason] when the
/// server named one of the codes it uses for that close code. Any other
/// reason text is ignored.
String linkCodeForClose(int? closeCode, String? reason) {
  final known = _closeReasonCodes[closeCode];
  if (known != null && reason != null && known.contains(reason)) {
    return reason;
  }
  return linkCodeForCloseCode(closeCode);
}

bool isCanonicalUuid(Object? value) =>
    value is String &&
    RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
        .hasMatch(value);
