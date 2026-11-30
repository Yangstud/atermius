import 'mcp_bind.dart';
import 'mcp_listener_contract.dart';
import 'mcp_shared_desktop_stub.dart'
    if (dart.library.io) 'mcp_shared_desktop_io.dart'
    as platform;

/// A window joins the device listener without binding the public address.
bool get sharedDesktopMcpSupported => platform.supported;

typedef McpDesktopSessions = Future<List<Map<String, Object?>>> Function(
  String? hostId,
);

typedef McpWindowTargets = ({Set<String> sessions, bool ownsRun});

abstract interface class SharedDesktopMcpListener
    implements McpAddressedListener, McpObservableListener {
  bool get ownsEndpoint;

  Future<void> reconfigure({required int port, required McpBind bind});
  Future<void> rekey(String token);

  void rememberConfiguration({
    required int port,
    required McpBind bind,
    required String? token,
  });
}

Future<SharedDesktopMcpListener> startSharedDesktopMcp({
  required int port,
  required McpBind bind,
  required String token,
  required String scope,
  required McpRequestHandler handler,
  required McpWindowTargets Function(String? runId) targets,
  required McpDesktopSessions listSessions,
  required int Function() lastFocused,
  required void Function() onChanged,
}) => platform.start(
  port: port,
  bind: bind,
  token: token,
  scope: scope,
  handler: handler,
  targets: targets,
  listSessions: listSessions,
  lastFocused: lastFocused,
  onChanged: onChanged,
);
