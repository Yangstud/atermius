// Reads and writes the committed vector files on native test runs; on the
// Web only the embedded copy is available.
export 'vector_io_web.dart' if (dart.library.io) 'vector_io_native.dart';
