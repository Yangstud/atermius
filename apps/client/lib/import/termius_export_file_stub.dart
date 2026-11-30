import 'dart:async';
import 'dart:typed_data';

bool get supportsRestrictedDesktopSave => false;

Future<bool> saveRestricted({
  required String fileName,
  required Future<Uint8List> Function() loadBytes,
  required bool restrictToOwner,
  FutureOr<void> Function()? check,
}) => throw UnsupportedError('Restricted desktop saves are unavailable.');
