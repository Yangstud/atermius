import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/srp/srp6_standard_groups.dart';
import 'package:pointycastle/srp/srp6_util.dart';
import 'package:sodium/sodium_sumo.dart';

import '../contracts.dart';
import '../pin/pin_policy.dart';
import 'codec.dart';

/// SRP-6a over an Argon2id-stretched PIN (protocol §10.8, design I18).
///
/// Group RFC 5054 2048-bit with g = 2 and SHA-256, with pointycastle 4.0.0
/// `SRP6Util` semantics. `M1` is compared by the caller in constant time on
/// the 32 bytes (never through `verifyClientEvidenceMessage`).
abstract final class RemoteSrp {
  static const method = 'SRP6A-2048-SHA256-ARGON2ID13';
  static const padLength = 256;
  static const argonOps = 3;
  static const argonMem = 64 * 1024 * 1024;
  static const minArgonOps = 3;
  static const maxArgonOps = 10;
  static const minArgonMem = 64 * 1024 * 1024;
  static const maxArgonMem = 256 * 1024 * 1024;
  static const argonSaltBytes = 16;
  static const srpSaltBytes = 32;

  static BigInt get n => SRP6StandardGroups.rfc5054_2048.N;
  static BigInt get g => SRP6StandardGroups.rfc5054_2048.g;

  /// `I = UTF-8("atermius-remote-pin-v1:" + account_id + ":" + target_device_id)`.
  static Uint8List identity(String accountId, String targetDeviceId) =>
      Uint8List.fromList(
        utf8.encode('atermius-remote-pin-v1:$accountId:$targetDeviceId'),
      );

  static bool argonParametersAllowed(int ops, int mem) =>
      ops >= minArgonOps &&
      ops <= maxArgonOps &&
      mem >= minArgonMem &&
      mem <= maxArgonMem;

  /// `P = UTF-8(b64u(Argon2id13(NFKC(pin), argon_salt, ops, mem, 32)))`.
  ///
  /// The UTF-8 copy of the PIN and the raw Argon2 output are wiped before
  /// returning; the caller wipes the returned bytes after use.
  static Uint8List stretch(
    SodiumSumo sodium, {
    required String pin,
    required Uint8List argonSalt,
    required int ops,
    required int mem,
  }) {
    if (argonSalt.length != argonSaltBytes) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    final password = Int8List.fromList(
      utf8.encode(RemotePinPolicy.normalize(pin)),
    );
    try {
      final key = sodium.crypto.pwhash.callRaw(
        outLen: 32,
        password: password,
        salt: argonSalt,
        opsLimit: ops,
        memLimit: mem,
        alg: CryptoPwhashAlgorithm.argon2id13,
      );
      try {
        final raw = key.extractBytes();
        try {
          return Uint8List.fromList(utf8.encode(RemoteCodec.b64u(raw)));
        } finally {
          remoteWipe(raw);
        }
      } finally {
        key.dispose();
      }
    } finally {
      remoteWipe(password);
    }
  }

  /// `x = H(srp_salt || H(I || ":" || P))`.
  static BigInt x(Uint8List srpSalt, Uint8List identity, Uint8List password) =>
      SRP6Util.calculateX(SHA256Digest(), n, srpSalt, identity, password);

  /// `v = g^x mod N`.
  static BigInt verifier(BigInt x) => g.modPow(x, n);

  /// `k = H(PAD(N) || PAD(g))`.
  static BigInt k() => SRP6Util.calculateK(SHA256Digest(), n, g);

  /// `A = g^a mod N`.
  static BigInt publicA(BigInt a) => g.modPow(a, n);

  /// `B = k*v + g^b mod N`.
  static BigInt publicB(BigInt v, BigInt b) => (k() * v + g.modPow(b, n)) % n;

  /// `u = H(PAD(A) || PAD(B))`.
  static BigInt u(BigInt a, BigInt b) =>
      SRP6Util.calculateU(SHA256Digest(), n, a, b);

  /// Requester `S = (B - k*g^x)^(a + u*x) mod N`.
  static BigInt requesterS({
    required BigInt b,
    required BigInt x,
    required BigInt a,
    required BigInt u,
  }) {
    final base = (b - (k() * g.modPow(x, n)) % n) % n;
    return base.modPow(a + u * x, n);
  }

  /// Target `S = (A * v^u)^b mod N`.
  static BigInt targetS({
    required BigInt a,
    required BigInt v,
    required BigInt u,
    required BigInt b,
  }) => ((v.modPow(u, n) * a) % n).modPow(b, n);

  /// `M1 = H(PAD(A) || PAD(B) || PAD(S))`, as 32 bytes.
  static Uint8List m1(BigInt a, BigInt b, BigInt s) =>
      bytes32(SRP6Util.calculateM1(SHA256Digest(), n, a, b, s));

  /// `M2 = H(PAD(A) || PAD(M1) || PAD(S))`, as 32 bytes.
  static Uint8List m2(BigInt a, Uint8List m1, BigInt s) => bytes32(
    SRP6Util.calculateM2(SHA256Digest(), n, a, SRP6Util.decodeBigInt(m1), s),
  );

  /// `K_srp = H(PAD(S))`, as 32 bytes.
  static Uint8List sessionKey(BigInt s) =>
      bytes32(SRP6Util.calculateKey(SHA256Digest(), n, s));

  /// Big-endian, left-padded to [length] bytes.
  static Uint8List pad(BigInt value, [int length = padLength]) =>
      SRP6Util.getPadded(value, length);

  static Uint8List bytes32(BigInt value) => pad(value, 32);

  static BigInt decode(List<int> bytes) => SRP6Util.decodeBigInt(bytes);

  /// A 256-bit private value with the top bit set, as pointycastle's
  /// `generatePrivateValue` produces.
  static BigInt privateValue(Uint8List random32) {
    if (random32.length != 32) throw ArgumentError('32 random bytes needed');
    final bytes = Uint8List.fromList(random32);
    bytes[0] |= 0x80;
    final value = decode(bytes);
    remoteWipe(bytes);
    return value;
  }

  /// `value mod N != 0` (public values A and B).
  static bool validPublic(BigInt value) => value % n != BigInt.zero;
}
