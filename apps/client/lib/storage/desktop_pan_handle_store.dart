import 'desktop_pan_handle_store_native.dart'
    if (dart.library.js_interop) 'desktop_pan_handle_store_web.dart'
    as platform;

/// Device-local place of the remote desktop's slide handle, chosen by moving
/// it. Like the keyboard mode it is screen chrome: never synced, no secrets.
abstract interface class DesktopPanHandleStore {
  Future<String?> read();
  Future<void> write(String value);
}

DesktopPanHandleStore createDesktopPanHandleStore() => platform.createStore();

/// Longest accepted stored value; anything larger is ignored.
const desktopPanHandleStoreMaxLength = 32;

/// In-memory store for tests.
class MemoryDesktopPanHandleStore implements DesktopPanHandleStore {
  MemoryDesktopPanHandleStore([this.value]);
  String? value;
  int writes = 0;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String value) async {
    writes++;
    this.value = value;
  }
}
