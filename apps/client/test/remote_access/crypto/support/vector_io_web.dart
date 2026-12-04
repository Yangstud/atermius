/// Null on the Web: the embedded copy is the only one.
String? readVectorFile() => null;

bool get writeVectorsRequested => false;

void writeVectorFiles(String json, String dartSource) =>
    throw UnsupportedError('vectors are written on native test runs');
