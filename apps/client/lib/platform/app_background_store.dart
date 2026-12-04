import 'app_background_store_native.dart'
    if (dart.library.js_interop) 'app_background_store_web.dart'
    as platform;

/// The file that holds this device's Background Service and Auto Start
/// choices, in the application-support directory. Device-local: never
/// synced, excluded from backups, and scoped by [AppBackgroundStore.deviceId]
/// so that a copy restored onto another device is ignored.
const appBackgroundFileName = 'app-background-v1.json';

/// The lock file writers of every Atermius process take turns through. Kept
/// next to [appBackgroundFileName] and excluded from backups with it.
const appBackgroundLockFileName = 'app-background-v1.lock';

/// The MCP device settings an earlier version kept Background and Auto Start
/// in (as `resident` and `startAtLogin`). Read once, for the migration; never
/// written here, so an older build still finds its own values.
const appBackgroundLegacyMcpFileName = 'mcp-listen-v1.json';

/// A file larger than this is not ours.
const appBackgroundMaxFileLength = 512;

/// Raw storage of [appBackgroundFileName]. The settings model and every rule
/// live in `AppBackgroundController`; this only reads and replaces bytes.
abstract interface class AppBackgroundStore {
  /// The saved text, or null when there is no file. Throws when a file
  /// exists but cannot be read, so it is never mistaken for a missing one.
  Future<String?> read();

  /// Replaces the file with what [change] returns for its current text (null
  /// when absent), holding the cross-process lock for the whole step. When
  /// [change] returns null nothing is written. Returns the text the file
  /// holds afterwards.
  Future<String?> update(String? Function(String? current) change);

  /// The earlier MCP device settings, or null when there are none. Throws
  /// when they exist but cannot be read.
  Future<String?> readLegacyMcp();

  /// A stable identifier of this device (never of a copy of its files):
  /// a hash of the platform's machine identity. Null when it cannot be
  /// determined.
  Future<String?> deviceId();
}

/// In-memory store for tests and for platforms that keep nothing (the
/// browser, iOS).
class MemoryAppBackgroundStore implements AppBackgroundStore {
  MemoryAppBackgroundStore({this.value, this.legacy, this.device = 'device-a'});

  String? value;
  String? legacy;
  String? device;
  int writes = 0;
  Object? readError;
  Object? writeError;
  Object? legacyError;

  @override
  Future<String?> read() async {
    if (readError case final error?) throw error;
    return value;
  }

  @override
  Future<String?> update(String? Function(String? current) change) async {
    if (readError case final error?) throw error;
    final next = change(value);
    if (next == null) return value;
    if (writeError case final error?) throw error;
    writes++;
    return value = next;
  }

  @override
  Future<String?> readLegacyMcp() async {
    if (legacyError case final error?) throw error;
    return legacy;
  }

  @override
  Future<String?> deviceId() async => device;
}

AppBackgroundStore createAppBackgroundStore() => platform.createStore();

/// Lets only one Atermius process of this OS user sit hidden behind a tray
/// or status item: a second window closed meanwhile quits instead of adding
/// another hidden process and another icon.
abstract interface class AppBackgroundResidentSlot {
  /// Takes the slot; false while another process holds it. Never throws.
  Future<bool> claim();

  /// Gives the slot back (also when the process ends).
  Future<void> release();
}

/// Always free: tests, and platforms with a single window process.
class FreeResidentSlot implements AppBackgroundResidentSlot {
  const FreeResidentSlot();

  @override
  Future<bool> claim() async => true;

  @override
  Future<void> release() async {}
}

AppBackgroundResidentSlot createAppBackgroundResidentSlot() =>
    platform.createResidentSlot();
