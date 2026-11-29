import 'package:flutter/widgets.dart';

import '../mcp/mcp_ui.dart';
import 'mcp_ui_scope.dart';

/// Keeps a part of the interface out of reach of AI clients connected
/// through MCP: nothing inside [child] appears in a `ui_snapshot`, and every
/// `ui_*` action on it (a click, typed text, a key while the focus is
/// inside, a pointer landing on it) is refused. The same holds for menus and
/// dialogs opened from inside.
///
/// It wraps what decides the AI's own authorization (the AI / MCP settings
/// and their confirmation dialogs), so an AI client can never grant itself
/// access through the interface. It draws nothing and changes no layout.
class McpUiProtected extends StatelessWidget {
  const McpUiProtected({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      McpUiScope(tags: const [McpUiTag.protected()], child: child);
}
