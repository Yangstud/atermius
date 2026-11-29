import 'dart:convert';
import 'dart:math';

import 'mcp_token_store_io.dart'
    if (dart.library.js_interop) 'mcp_token_store_web.dart'
    as platform;

/// The MCP bearer token of this device: one token for every workspace (local
/// profile, account, Vault) of this device and OS user. It stays the same
/// across stops, restarts, app launches and workspace switches and changes
/// only when the user resets it, so an AI client configured once keeps
/// working. Never synced: a token issued on this device must not follow the
/// account to another one.
abstract interface class McpTokenStore {
  /// The saved token, or null when the device has none yet. [scope] is the
  /// workspace being unlocked; it is only used to take over the token an
  /// earlier version saved for that workspace. Throws when the store cannot
  /// be read; callers must not overwrite a token they could not read.
  Future<String?> read(String scope);

  /// Saves [token] unless the device already has one (another window may
  /// have saved it a moment ago) and returns the token that is saved now.
  /// Throws, and writes nothing, when what is stored cannot be read.
  Future<String> create(String token);

  /// Replaces the device's token: the user reset it.
  Future<void> write(String token);
}

/// 256 random bits, base64url without padding (43 characters).
String newMcpToken() =>
    base64UrlEncode(List<int>.generate(32, (_) => Random.secure().nextInt(256)))
        .replaceAll('=', '');

final _tokenPattern = RegExp(r'^[A-Za-z0-9_-]{43}$');

/// Whether [value] has the shape [newMcpToken] produces.
bool mcpTokenValid(String? value) =>
    value != null && _tokenPattern.hasMatch(value);

/// For tests and embedded hosts.
class MemoryMcpTokenStore implements McpTokenStore {
  MemoryMcpTokenStore([this.value]);

  /// The device's token as stored (possibly malformed).
  String? value;
  Object? readError, writeError;
  int writes = 0;

  @override
  Future<String?> read(String scope) async {
    if (readError case final error?) throw error;
    return value;
  }

  @override
  Future<String> create(String token) async {
    if (readError case final error?) throw error;
    if (writeError case final error?) throw error;
    if (value case final saved? when mcpTokenValid(saved)) return saved;
    writes++;
    return value = token;
  }

  @override
  Future<void> write(String token) async {
    if (writeError case final error?) throw error;
    writes++;
    value = token;
  }
}

McpTokenStore createMcpTokenStore() => platform.createStore();
