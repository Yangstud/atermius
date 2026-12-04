import 'nfkc.dart';

/// PIN rules (design I10): 6-32 characters after Unicode NFKC normalisation,
/// and not a single repeated character.
///
/// Errors are [FormatException]s whose message is one of the codes below.
/// They never contain the PIN.
abstract final class RemotePinPolicy {
  static const minLength = 6;
  static const maxLength = 32;

  static const tooShort = 'PIN_TOO_SHORT';
  static const tooLong = 'PIN_TOO_LONG';
  static const allIdentical = 'PIN_ALL_IDENTICAL';

  /// NFKC form used for stretching on both sides of the handshake.
  static String normalize(String pin) => nfkc(pin);

  /// Returns the normalized PIN or throws [FormatException] with one of the
  /// codes above.
  static String validate(String pin) {
    final normalized = normalize(pin);
    final runes = normalized.runes.toList(growable: false);
    if (runes.length < minLength) throw const FormatException(tooShort);
    if (runes.length > maxLength) throw const FormatException(tooLong);
    if (runes.every((rune) => rune == runes.first)) {
      throw const FormatException(allIdentical);
    }
    return normalized;
  }

  /// The validation code for [pin], or null when it is acceptable.
  static String? problem(String pin) {
    try {
      validate(pin);
      return null;
    } on FormatException catch (error) {
      return error.message;
    }
  }
}
