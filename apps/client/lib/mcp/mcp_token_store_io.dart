import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'mcp_access_policy.dart' show mcpAccessPolicyMaxScopeLength;
import 'mcp_token_store.dart';

/// Where versions before the device-wide token kept one token per workspace
/// scope: the platform's protected storage (Keychain, Android Keystore,
/// Windows DPAPI, Secret Service), keyed by a hash of the scope. Only read,
/// to take such a token over once; the entries are never rewritten or
/// deleted.
class LegacySecureMcpTokens {
  LegacySecureMcpTokens([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  /// The storage key of [scope]'s token.
  static String keyFor(String scope) {
    if (scope.isEmpty || scope.length > mcpAccessPolicyMaxScopeLength) {
      throw ArgumentError.value(scope.length, 'scope');
    }
    return 'atermius.mcp-token.v1.${sha256.convert(utf8.encode(scope))}';
  }

  Future<String?> read(String scope) => _storage.read(key: keyFor(scope));
}

const mcpTokenFileName = 'mcp-token-v1.json';
const _lockFileName = 'mcp-token-v1.lock';
const _maxFileLength = 256;

/// Keeps the device's single token in its own small file,
/// `mcp-token-v1.json` in the application-support directory, which only this
/// OS user can read.
///
/// The file is replaced atomically (written beside it, then renamed), so a
/// reader never sees half a token, and writers of this and other Atermius
/// processes take turns through a lock file. Nothing else is stored in the
/// file: no other write can damage it and it never shares a container with
/// other secrets.
class FileMcpTokenStore implements McpTokenStore {
  FileMcpTokenStore({
    Future<Directory> Function()? directory,
    this.legacy,
    this.legacyTimeout = const Duration(seconds: 3),
  }) : _directory = directory ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directory;

  /// Reads the token an earlier version saved for a workspace scope.
  final Future<String?> Function(String scope)? legacy;

  /// How long the earlier storage may take (a keyring can wait for its
  /// password); after that the device simply gets a new token.
  final Duration legacyTimeout;

  /// Writers of this process, per file: POSIX file locks do not exclude two
  /// handles of the same process.
  static final _queues = <String, Future<void>>{};

  Future<File> _file() async =>
      File('${(await _directory()).path}/$mcpTokenFileName');

  @override
  Future<String?> read(String scope) async {
    final file = await _file();
    final stored = await _readFile(file);
    if (stored.exists) return stored.token;
    // First run with the device-wide token: keep the one the user's AI
    // client was already configured with for this workspace.
    final legacy = await _legacyToken(scope);
    return legacy == null ? null : create(legacy);
  }

  @override
  Future<String> create(String token) => _exclusive((file) async {
    final stored = await _readFile(file);
    if (stored.token case final saved?) return saved;
    await _replace(file, token);
    return token;
  });

  @override
  Future<void> write(String token) =>
      _exclusive((file) => _replace(file, token));

  Future<String?> _legacyToken(String scope) async {
    final read = legacy;
    if (read == null) return null;
    try {
      final token = await read(scope).timeout(legacyTimeout);
      return mcpTokenValid(token) ? token : null;
    } on Object {
      // No keyring, a locked one, a damaged container: nothing to take over.
      return null;
    }
  }

  /// What the file holds. A missing file and a malformed one both mean "no
  /// token yet"; a file that exists but cannot be read throws, so that it is
  /// never taken for missing and overwritten.
  Future<({bool exists, String? token})> _readFile(File file) async {
    for (var attempt = 0; ; attempt++) {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return (exists: false, token: null);
      }
      if (type != FileSystemEntityType.file) {
        throw FileSystemException('Not a regular file', file.path);
      }
      try {
        if (await file.length() > _maxFileLength) {
          return (exists: true, token: null);
        }
        final text = utf8.decode(
          await file.readAsBytes(),
          allowMalformed: true,
        );
        return (exists: true, token: _decode(text));
      } on FileSystemException {
        // Windows refuses a read for a moment while another process renames
        // its new file over this one.
        if (attempt >= 3) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
    }
  }

  static String? _decode(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map && decoded['v'] == 1) {
        final token = decoded['token'];
        if (token is String && mcpTokenValid(token)) return token;
      }
    } on FormatException {
      // Malformed.
    }
    return null;
  }

  Future<void> _replace(File file, String token) async {
    if (!mcpTokenValid(token)) throw ArgumentError.value(token.length, 'token');
    final temporary = await file.parent.createTemp('.mcp-token-');
    try {
      final candidate = File('${temporary.path}/value');
      await candidate.writeAsString(
        jsonEncode({'v': 1, 'token': token}),
        flush: true,
      );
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
        // An empty leftover directory; the token is already in place.
      }
    }
  }

  /// Owner-only permissions where the data directory may be readable by
  /// other users (the temporary directory already is owner-only). Windows
  /// profiles and mobile app sandboxes are private as they are.
  static Future<void> _restrict(File file) async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    try {
      await Process.run('chmod', ['600', file.path]);
    } on Object {
      // Best effort.
    }
  }

  /// Runs [action] alone: after every earlier writer of this process, and
  /// holding the lock file against other processes.
  Future<T> _exclusive<T>(Future<T> Function(File file) action) async {
    final file = await _file();
    final previous = _queues[file.path] ?? Future<void>.value();
    final result = previous.then((_) async {
      await file.parent.create(recursive: true);
      final lock = await _lock(File('${file.parent.path}/$_lockFileName'));
      try {
        return await action(file);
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

  /// The lock file, locked; null when it cannot be locked within about two
  /// seconds. The write then goes ahead: it is atomic either way, and a
  /// stuck lock must not make the token unsavable.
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

McpTokenStore createStore() =>
    FileMcpTokenStore(legacy: LegacySecureMcpTokens().read);
