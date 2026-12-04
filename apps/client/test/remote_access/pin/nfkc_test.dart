import 'dart:convert';

import 'package:aterm_client/remote_access/pin/nfkc.dart';
import 'package:aterm_client/remote_access/pin/nfkc_data.dart';
import 'package:aterm_client/remote_access/pin/pin_policy.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nfkc_digests.dart';

/// xorshift32, mirrored from tool/gen_nfkc.py.
class _XorShift {
  _XorShift(this.state);
  int state;
  int next() {
    var x = state;
    x ^= (x << 13) & 0xffffffff;
    x ^= x >> 17;
    x ^= (x << 5) & 0xffffffff;
    state = x & 0xffffffff;
    return state;
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

bool _isSurrogate(int cp) => cp >= 0xd800 && cp <= 0xdfff;

List<int> _pool() {
  // Mirrors sequence_pool() in the tool: every code point with a combining
  // class or a decomposition, conjoining jamo, Hangul syllables, then digits
  // and capital letters. The size is checked against the tool's output.
  final pool = <int>[];
  for (var cp = 0; cp < 0x110000; cp++) {
    if (_isSurrogate(cp)) continue;
    final text = String.fromCharCode(cp);
    if (nfkcCombiningClass(cp) != 0 ||
        nfkd(text) != text ||
        (cp >= 0x1100 && cp <= 0x11ff)) {
      pool.add(cp);
    }
  }
  for (var cp = 0x30; cp < 0x3a; cp++) {
    pool.add(cp);
  }
  for (var cp = 0x41; cp < 0x5b; cp++) {
    pool.add(cp);
  }
  return pool;
}

void main() {
  test('NFKC data matches the Unicode version of the digests', () {
    expect(nfkcUnicodeVersion, nfkcDigestUnicodeVersion);
  });

  test('NFKC of every scalar value matches Python unicodedata', () {
    final output = _DigestSink();
    final hasher = sha256.startChunkedConversion(output);
    for (var cp = 0; cp < 0x110000; cp++) {
      if (_isSurrogate(cp)) continue;
      hasher.add(utf8.encode(nfkc(String.fromCharCode(cp))));
      hasher.add(const [0]);
    }
    hasher.close();
    expect(output.value.toString(), nfkcEveryCodePointDigest);
  });

  test('NFKC of combining sequences matches Python unicodedata', () {
    final pool = _pool();
    expect(pool.length, nfkcSequencePoolSize);
    final rng = _XorShift(0x2468ace1);
    final output = _DigestSink();
    final hasher = sha256.startChunkedConversion(output);
    for (var i = 0; i < 20000; i++) {
      final length = 1 + rng.next() % 8;
      final codes = <int>[];
      for (var j = 0; j < length; j++) {
        codes.add(pool[rng.next() % pool.length]);
      }
      hasher.add(utf8.encode(nfkc(String.fromCharCodes(codes))));
      hasher.add(const [0]);
    }
    hasher.close();
    expect(output.value.toString(), nfkcSequenceDigest);
  });

  test('known PIN normalisations', () {
    expect(nfkc('１２３４５６'), '123456');
    expect(nfkc('①②③④⑤⑥'), '123456');
    expect(nfkc('Ⅻ'), 'XII');
    expect(nfkc('é'), 'é');
    expect(nfkc('각'), '각');
    expect(nfkc('Å'), 'Å');
    expect(nfkc('Å'), 'Å');
    expect(nfkc('ą́'), 'ą́');
    expect(nfkc('ﬁ'), 'fi');
  });

  group('RemotePinPolicy', () {
    test('accepts 6 to 32 characters after NFKC', () {
      expect(RemotePinPolicy.validate('246810'), '246810');
      expect(RemotePinPolicy.validate('２４６８１０'), '246810');
      expect(RemotePinPolicy.validate('a' * 31 + 'b'), 'a' * 31 + 'b');
    });

    test('rejects short, long and all-identical PINs', () {
      expect(RemotePinPolicy.problem('12345'), RemotePinPolicy.tooShort);
      expect(
        RemotePinPolicy.problem('1234567890' * 3 + '123'),
        RemotePinPolicy.tooLong,
      );
      expect(RemotePinPolicy.problem('111111'), RemotePinPolicy.allIdentical);
      expect(RemotePinPolicy.problem('１１１111'), RemotePinPolicy.allIdentical);
      // A ligature expands, so 3 code points become 6 characters.
      expect(RemotePinPolicy.problem('ﬃﬃ'), isNull);
      expect(RemotePinPolicy.problem('123456'), isNull);
    });

    test('policy errors never contain the PIN', () {
      for (final pin in ['98765', '777777', '9' * 40]) {
        try {
          RemotePinPolicy.validate(pin);
          fail('expected a policy error');
        } on FormatException catch (error) {
          expect(error.toString(), isNot(contains(pin)));
        }
      }
    });
  });
}
