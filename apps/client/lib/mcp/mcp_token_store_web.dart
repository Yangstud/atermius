import 'mcp_token_store.dart';

/// Browsers cannot host the MCP listener, so there is no token to keep.
class UnavailableMcpTokenStore implements McpTokenStore {
  static Future<T> _unavailable<T>() =>
      Future.error(UnsupportedError('MCP is unavailable in the browser.'));

  @override
  Future<String?> read(String scope) => _unavailable();

  @override
  Future<String> create(String token) => _unavailable();

  @override
  Future<void> write(String token) => _unavailable();
}

McpTokenStore createStore() => UnavailableMcpTokenStore();
