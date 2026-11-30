import 'mcp_bind.dart';
import 'mcp_listener_contract.dart';
import 'mcp_shared_desktop.dart';

const supported = false;

Future<SharedDesktopMcpListener> start({
  required int port,
  required McpBind bind,
  required String token,
  required String scope,
  required McpRequestHandler handler,
  required McpWindowTargets Function(String? runId) targets,
  required McpDesktopSessions listSessions,
  required int Function() lastFocused,
  required void Function() onChanged,
}) async => throw UnsupportedError('Shared MCP requires a desktop process.');
