import 'native_file_drag.dart';

NativeFileDragOut createNativeFileDragOut() => const _Unsupported();

/// The browser: Flutter draws into a canvas and can't start an HTML drag of
/// files that only exist once they are downloaded.
class _Unsupported implements NativeFileDragOut {
  const _Unsupported();

  @override
  bool get isSupported => false;

  @override
  Future<NativeFileDragResult> start(NativeFileDragRequest request) async =>
      NativeFileDragResult.unavailable;
}
