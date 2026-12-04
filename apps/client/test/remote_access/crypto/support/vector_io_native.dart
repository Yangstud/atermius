import 'dart:io';

const vectorJsonPath = '../../protocol/test-vectors/remote-access-v1.json';
const vectorDartPath =
    'test/remote_access/crypto/support/remote_access_v1_vectors.dart';

/// The committed JSON file, or null when it does not exist yet.
String? readVectorFile() {
  final file = File(vectorJsonPath);
  return file.existsSync() ? file.readAsStringSync() : null;
}

/// `RA_WRITE_VECTORS=1 flutter test test/remote_access/crypto/vectors_test.dart`
bool get writeVectorsRequested =>
    Platform.environment['RA_WRITE_VECTORS'] == '1';

void writeVectorFiles(String json, String dartSource) {
  File(vectorJsonPath)
    ..createSync(recursive: true)
    ..writeAsStringSync(json);
  File(vectorDartPath).writeAsStringSync(dartSource);
}
