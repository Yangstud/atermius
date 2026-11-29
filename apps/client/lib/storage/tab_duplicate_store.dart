import 'tab_duplicate_store_native.dart'
    if (dart.library.js_interop) 'tab_duplicate_store_web.dart'
    as platform;

/// Device-local "Duplicate tab" behaviour: whether a duplicated tab is also
/// brought to the front (`1`) or only added to the tab bar (`0`).
///
/// A single non-secret flag outside the Vault and profile stores; never
/// synced, exported or backed up.
abstract interface class TabDuplicateStore {
  Future<String?> read();

  Future<void> write(String value);
}

TabDuplicateStore createTabDuplicateStore() =>
    platform.createTabDuplicateStore();

/// In-memory store for tests.
class MemoryTabDuplicateStore implements TabDuplicateStore {
  MemoryTabDuplicateStore([this.value]);

  String? value;
  int writes = 0;
  Object? failWith;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String value) async {
    writes++;
    if (failWith case final error?) throw error;
    this.value = value;
  }
}
