import 'package:flutter/services.dart';

/// Converts characters produced by full-width keyboards before field-specific
/// filtering, so codes and numeric settings retain their ASCII wire format.
class AsciiInputFormatter extends TextInputFormatter {
  const AsciiInputFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) => newValue.copyWith(
    text: String.fromCharCodes(
      newValue.text.codeUnits.map(
        (unit) => unit >= 0xff01 && unit <= 0xff5e ? unit - 0xfee0 : unit,
      ),
    ),
  );
}
