import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:win32/win32.dart';

import '../remote_access/contracts.dart' show RemoteAccessProtocol;
import 'app_background_store.dart';
import 'background_agent.dart';

/// Keeps [appBackgroundFileName] in the application-support directory
/// (Android: the app's files directory, which the backup rules exclude).
///
/// The file is replaced atomically (written beside it, then renamed) and
/// only this OS user can read it. Writers of this and other Atermius
/// processes take turns through [appBackgroundLockFileName]. On macOS and
/// iOS every new file is marked as excluded from backups.
class FileAppBackgroundStore implements AppBackgroundStore {
  FileAppBackgroundStore({
    Future<Directory> Function()? directory,
    Future<String?> Function()? machineIdentity,
    this.platformName,
    Future<void> Function(String path)? excludeFromBackup,
  }) : _directory = directory ?? getApplicationSupportDirectory,
       _machineIdentity = machineIdentity ?? readMachineIdentity,
       _excludeFromBackup = excludeFromBackup ?? excludePathFromBackup;

  final Future<Directory> Function() _directory;
  final Future<String?> Function() _machineIdentity;
  final Future<void> Function(String path) _excludeFromBackup;

  /// Mixed into the device id; the running platform when null.
  final String? platformName;

  /// Writers of this process, per file: POSIX file locks do not exclude two
  /// handles of the same process.
  static final _queues = <String, Future<void>>{};
  Future<String?>? _deviceId;

  Future<File> _file(String name) async =>
      File('${(await _directory()).path}${Platform.pathSeparator}$name');

  @override
  Future<String?> read() async => _readFile(await _file(appBackgroundFileName));

  @override
  Future<String?> readLegacyMcp() async =>
      _readFile(await _file(appBackgroundLegacyMcpFileName));

  @override
  Future<String?> update(String? Function(String? current) change) async {
    final file = await _file(appBackgroundFileName);
    final previous = _queues[file.path] ?? Future<void>.value();
    final result = previous.then((_) async {
      await file.parent.create(recursive: true);
      final lock = await _lock(
        File(
          '${file.parent.path}${Platform.pathSeparator}'
          '$appBackgroundLockFileName',
        ),
      );
      try {
        final current = await _readFile(file);
        final next = change(current);
        if (next == null || next == current) return current;
        await _replace(file, next);
        return next;
      } finally {
        try {
          // Closing releases the lock.
          await lock?.close();
        } on FileSystemException {
          // Released with the process at the latest.
        }
      }
    });
    _queues[file.path] = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<String?> deviceId() => _deviceId ??= _computeDeviceId();

  Future<String?> _computeDeviceId() async {
    String? raw;
    try {
      raw = await _machineIdentity().timeout(const Duration(seconds: 5));
    } on Object {
      raw = null;
    }
    final identity = raw?.trim();
    if (identity == null || identity.isEmpty) return null;
    return appBackgroundDeviceId(
      platformName ?? Platform.operatingSystem,
      identity,
    );
  }

  /// The text of [file]; null when there is none or it is too large to be
  /// ours. Throws when it exists but cannot be read.
  static Future<String?> _readFile(File file) async {
    for (var attempt = 0; ; attempt++) {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return null;
      if (type != FileSystemEntityType.file) {
        throw FileSystemException('Not a regular file', file.path);
      }
      try {
        if (await file.length() > appBackgroundMaxFileLength) return '';
        return utf8.decode(await file.readAsBytes(), allowMalformed: true);
      } on FileSystemException {
        // Windows refuses a read for a moment while another process renames
        // its new file over this one.
        if (attempt >= 3) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
    }
  }

  Future<void> _replace(File file, String text) async {
    final temporary = await file.parent.createTemp('.app-background-');
    try {
      final candidate = File('${temporary.path}/value');
      await candidate.writeAsString(text, flush: true);
      await _restrict(candidate);
      for (var attempt = 0; ; attempt++) {
        try {
          await candidate.rename(file.path);
          break;
        } on FileSystemException {
          // Windows: a reader of another process has the file open.
          if (attempt >= 4) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
      }
    } finally {
      try {
        await temporary.delete(recursive: true);
      } on FileSystemException {
        // An empty leftover directory; the file is already in place.
      }
    }
    // A renamed file is a new file: mark it again every time.
    if (Platform.isMacOS || Platform.isIOS) {
      unawaited(_excludeFromBackup(file.path).catchError((Object _) {}));
    }
  }

  /// Owner-only permissions where the data directory may be readable by
  /// other users. Windows profiles and mobile sandboxes are private already.
  static Future<void> _restrict(File file) async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    try {
      await Process.run('chmod', ['600', file.path]);
    } on Object {
      // Best effort.
    }
  }

  /// The lock file, locked; null when it cannot be locked within about two
  /// seconds. The write then goes ahead: it is atomic either way, and a
  /// stuck lock must not make the setting unsavable.
  static Future<RandomAccessFile?> _lock(File file) async {
    RandomAccessFile? handle;
    try {
      handle = await file.open(mode: FileMode.append);
      for (var attempt = 0; attempt < 80; attempt++) {
        try {
          await handle.lock(FileLock.exclusive);
          return handle;
        } on FileSystemException catch (error) {
          // Held by another process: EAGAIN/EACCES (Unix),
          // ERROR_LOCK_VIOLATION (Windows). Anything else will not pass.
          if (![11, 13, 33, 35].contains(error.osError?.errorCode)) break;
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }
    } on FileSystemException {
      // No lock file here.
    }
    try {
      await handle?.close();
    } on FileSystemException {
      // Nothing was locked.
    }
    return null;
  }
}

/// The device id stored in [appBackgroundFileName]: a hash of the platform's
/// machine identity, so that the raw identity never lands in a file and a
/// copy of the file on another device names a different device.
String appBackgroundDeviceId(String platform, String identity) => sha256
    .convert(utf8.encode('atermius-app-background-v1|$platform|$identity'))
    .toString()
    .substring(0, 32);

/// The platform's identity of this machine, which a backup or a copied
/// profile cannot carry to another one: `/etc/machine-id` on Linux,
/// `MachineGuid` on Windows, `IOPlatformUUID` on macOS and the app-scoped
/// `ANDROID_ID` on Android (hashed natively). Null when none is available.
Future<String?> readMachineIdentity() async {
  if (Platform.environment.containsKey('FLUTTER_TEST')) {
    // Tests must not depend on (or reveal) the machine they run on.
    return 'flutter-test';
  }
  if (Platform.isLinux) {
    for (final path in ['/etc/machine-id', '/var/lib/dbus/machine-id']) {
      try {
        final text = (await File(path).readAsString()).trim();
        if (text.isNotEmpty) return text;
      } on FileSystemException {
        // Try the next one.
      }
    }
    return null;
  }
  if (Platform.isWindows) return _windowsMachineGuid();
  if (Platform.isMacOS) {
    try {
      final result = await Process.run('/usr/sbin/ioreg', [
        '-rd1',
        '-c',
        'IOPlatformExpertDevice',
      ]).timeout(const Duration(seconds: 5));
      final match = RegExp(r'"IOPlatformUUID"\s*=\s*"([0-9A-Fa-f-]{16,64})"')
          .firstMatch('${result.stdout}');
      return match?.group(1);
    } on Object {
      return null;
    }
  }
  if (Platform.isAndroid) return BackgroundAgent.instance.deviceId();
  return null;
}

String? _windowsMachineGuid() {
  try {
    return using<String?>((arena) {
      final size = arena<Uint32>()..value = 256;
      final data = arena<Uint16>(128);
      final status = RegGetValue(
        HKEY_LOCAL_MACHINE,
        r'SOFTWARE\Microsoft\Cryptography'.toNativeUtf16(allocator: arena),
        'MachineGuid'.toNativeUtf16(allocator: arena),
        RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY,
        nullptr,
        data,
        size,
      );
      if (status != ERROR_SUCCESS) return null;
      return data.cast<Utf16>().toDartString();
    });
  } on Object {
    return null;
  }
}

/// Asks the iOS or macOS runner to exclude [path] from backups
/// (`NSURLIsExcludedFromBackupKey`). Best effort: a runner without the
/// channel leaves the file as it is, which device scoping already covers.
Future<void> excludePathFromBackup(String path) async {
  try {
    await const MethodChannel(RemoteAccessProtocol.backupExclusionChannel)
        .invokeMethod<Object?>('exclude', path)
        .timeout(const Duration(seconds: 3));
  } on Object {
    // Best effort.
  }
}

/// The slot is an exclusive lock on a file of its own in the
/// application-support directory, held while this process is hidden.
class FileResidentSlot implements AppBackgroundResidentSlot {
  FileResidentSlot({Future<Directory> Function()? directory})
    : _directory = directory ?? getApplicationSupportDirectory;

  static const fileName = 'app-background-resident-v1.lock';

  final Future<Directory> Function() _directory;
  RandomAccessFile? _held;

  @override
  Future<bool> claim() async {
    if (_held != null) return true;
    RandomAccessFile handle;
    try {
      final directory = await _directory();
      await directory.create(recursive: true);
      handle = await File('${directory.path}${Platform.pathSeparator}$fileName')
          .open(mode: FileMode.append);
    } on Object {
      // No lock file here: hide as a single window would.
      return true;
    }
    try {
      await handle.lock(FileLock.exclusive);
      _held = handle;
      return true;
    } on FileSystemException catch (error) {
      try {
        await handle.close();
      } on FileSystemException {
        // Nothing was locked.
      }
      // Held by another process: EAGAIN/EACCES (Unix), ERROR_LOCK_VIOLATION
      // (Windows). A file system without locks cannot tell: hide.
      return ![11, 13, 33, 35].contains(error.osError?.errorCode);
    }
  }

  @override
  Future<void> release() async {
    final handle = _held;
    _held = null;
    try {
      // Closing releases the lock.
      await handle?.close();
    } on FileSystemException {
      // Released with the process at the latest.
    }
  }
}

AppBackgroundResidentSlot createResidentSlot() =>
    Platform.environment.containsKey('FLUTTER_TEST') ||
        !(Platform.isWindows || Platform.isLinux || Platform.isMacOS)
    ? const FreeResidentSlot()
    : FileResidentSlot();

AppBackgroundStore createStore() {
  if (Platform.isIOS) {
    // Neither setting exists on iOS; nothing is kept.
    return MemoryAppBackgroundStore(device: null);
  }
  return FileAppBackgroundStore();
}
