import 'dart:convert';
import 'dart:typed_data';

import 'nfkc_data.dart';

/// Unicode Normalization Form KC (UAX #15) for PIN input (design I10).
///
/// Data comes from `nfkc_data.dart` (generated from Python's unicodedata;
/// see test/remote_access/pin/tool/gen_nfkc.py). Every code point and a large
/// set of combining sequences are checked against Python's `NFKC` in
/// test/remote_access/pin/nfkc_test.dart, on native and on the Web.
String nfkc(String input) {
  if (input.isEmpty) return input;
  // ASCII is already in NFKC.
  var ascii = true;
  for (var i = 0; i < input.length; i++) {
    if (input.codeUnitAt(i) >= 0x80) {
      ascii = false;
      break;
    }
  }
  if (ascii) return input;
  final tables = _NfkcTables.instance;
  final decomposed = <int>[];
  for (final rune in input.runes) {
    tables.decompose(rune, decomposed);
  }
  _canonicalOrder(decomposed, tables);
  final composed = _compose(decomposed, tables);
  return String.fromCharCodes(composed);
}

/// Unicode Normalization Form KD: full compatibility decomposition in
/// canonical order.
String nfkd(String input) {
  final tables = _NfkcTables.instance;
  final decomposed = <int>[];
  for (final rune in input.runes) {
    tables.decompose(rune, decomposed);
  }
  _canonicalOrder(decomposed, tables);
  return String.fromCharCodes(decomposed);
}

/// Canonical combining class of [codePoint] (0 for starters).
int nfkcCombiningClass(int codePoint) => _NfkcTables.instance.ccc(codePoint);

/// Unicode version of the normalization data.
const String nfkcDataUnicodeVersion = nfkcUnicodeVersion;

const _sBase = 0xAC00;
const _lBase = 0x1100;
const _vBase = 0x1161;
const _tBase = 0x11A7;
const _lCount = 19;
const _vCount = 21;
const _tCount = 28;
const _nCount = _vCount * _tCount;
const _sCount = _lCount * _nCount;

void _canonicalOrder(List<int> text, _NfkcTables tables) {
  // Stable insertion sort of every run of non-starters by combining class.
  var i = 0;
  while (i < text.length) {
    if (tables.ccc(text[i]) == 0) {
      i++;
      continue;
    }
    var end = i;
    while (end < text.length && tables.ccc(text[end]) != 0) {
      end++;
    }
    for (var j = i + 1; j < end; j++) {
      final value = text[j];
      final cls = tables.ccc(value);
      var k = j - 1;
      while (k >= i && tables.ccc(text[k]) > cls) {
        text[k + 1] = text[k];
        k--;
      }
      text[k + 1] = value;
    }
    i = end;
  }
}

List<int> _compose(List<int> text, _NfkcTables tables) {
  if (text.isEmpty) return text;
  final result = <int>[text.first];
  var starterPos = 0;
  var starter = text.first;
  var lastClass = tables.ccc(starter);
  if (lastClass != 0) lastClass = 256;
  for (var i = 1; i < text.length; i++) {
    final ch = text[i];
    final chClass = tables.ccc(ch);
    final composite = tables.compose(starter, ch);
    if (composite != null && (lastClass < chClass || lastClass == 0)) {
      result[starterPos] = composite;
      starter = composite;
      continue;
    }
    if (chClass == 0) {
      starterPos = result.length;
      starter = ch;
    }
    lastClass = chClass;
    result.add(ch);
  }
  return result;
}

final class _NfkcTables {
  _NfkcTables._(this._single, this._multi, this._classes, this._composites);

  static final _NfkcTables instance = _decode();

  final Map<int, int> _single;
  final Map<int, Int32List> _multi;
  final Map<int, int> _classes;
  final Map<int, int> _composites;

  int ccc(int codePoint) => _classes[codePoint] ?? 0;

  void decompose(int codePoint, List<int> out) {
    if (codePoint >= _sBase && codePoint < _sBase + _sCount) {
      final index = codePoint - _sBase;
      out
        ..add(_lBase + index ~/ _nCount)
        ..add(_vBase + (index % _nCount) ~/ _tCount);
      final t = _tBase + index % _tCount;
      if (t != _tBase) out.add(t);
      return;
    }
    final single = _single[codePoint];
    if (single != null) {
      out.add(single);
      return;
    }
    final multi = _multi[codePoint];
    if (multi != null) {
      out.addAll(multi);
      return;
    }
    out.add(codePoint);
  }

  int? compose(int first, int second) {
    if (first >= _lBase &&
        first < _lBase + _lCount &&
        second >= _vBase &&
        second < _vBase + _vCount) {
      return _sBase +
          ((first - _lBase) * _vCount + (second - _vBase)) * _tCount;
    }
    if (first >= _sBase &&
        first < _sBase + _sCount &&
        (first - _sBase) % _tCount == 0 &&
        second > _tBase &&
        second < _tBase + _tCount) {
      return first + (second - _tBase);
    }
    return _composites[first * 0x110000 + second];
  }

  static _NfkcTables _decode() {
    final bytes = base64.decode(nfkcData);
    var offset = 0;
    int next() {
      var result = 0;
      var shift = 0;
      while (true) {
        final byte = bytes[offset++];
        result += (byte & 0x7f) * (1 << shift);
        if (byte < 0x80) return result;
        shift += 7;
      }
    }

    int unzigzag(int value) => value.isEven ? value ~/ 2 : -((value + 1) ~/ 2);

    final single = <int, int>{};
    final runs = next();
    var previous = 0;
    for (var i = 0; i < runs; i++) {
      final start = previous + next();
      final length = next();
      final target = next();
      for (var j = 0; j < length; j++) {
        single[start + j] = target + j;
      }
      previous = start + length;
    }
    final multi = <int, Int32List>{};
    final multiCount = next();
    previous = 0;
    for (var i = 0; i < multiCount; i++) {
      final codePoint = previous + next();
      previous = codePoint;
      final length = next();
      final sequence = Int32List(length);
      var last = 0;
      for (var j = 0; j < length; j++) {
        last += unzigzag(next());
        sequence[j] = last;
      }
      multi[codePoint] = sequence;
    }
    final classes = <int, int>{};
    final classRanges = next();
    previous = 0;
    for (var i = 0; i < classRanges; i++) {
      final start = previous + next();
      final end = start + next();
      final value = next();
      for (var cp = start; cp <= end; cp++) {
        classes[cp] = value;
      }
      previous = end;
    }
    final composites = <int, int>{};
    final pairs = next();
    previous = 0;
    for (var i = 0; i < pairs; i++) {
      final first = previous + next();
      previous = first;
      final second = next();
      final composite = first + unzigzag(next());
      composites[first * 0x110000 + second] = composite;
    }
    if (offset != bytes.length) {
      throw StateError('NFKC data has trailing bytes');
    }
    return _NfkcTables._(single, multi, classes, composites);
  }
}
