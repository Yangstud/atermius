import 'package:flutter/material.dart';

import 'app_theme.dart';

/// What a visible session pane currently paints below the workspace tabs.
enum WorkspacePaneSurface { page, connection, terminal }

/// Shared by the connection panel, tab strip and system-status inset.
Color connectionSurfaceColor(BuildContext context) => context.palette.surface;

/// Resolves the top bars once per frame from the selected and visible panes.
/// A covered session uses the connection panel's solid surface. An all-terminal
/// workspace uses its terminal wallpaper; other pages retain the app canvas.
@immutable
class WorkspaceChromeSurface {
  const WorkspaceChromeSurface._({
    this.backgroundColor,
    this.terminalBackground,
  });

  static const page = WorkspaceChromeSurface._();

  factory WorkspaceChromeSurface.forPanes(
    BuildContext context, {
    required String? selectedId,
    required Map<String, WorkspacePaneSurface> panes,
    required Color? terminalBackground,
  }) {
    if (!panes.containsKey(selectedId)) return page;
    if (panes[selectedId] == WorkspacePaneSurface.connection) {
      return WorkspaceChromeSurface._(
        backgroundColor: connectionSurfaceColor(context),
      );
    }
    if (terminalBackground != null &&
        panes.isNotEmpty &&
        panes.values.every(
          (surface) => surface == WorkspacePaneSurface.terminal,
        )) {
      return WorkspaceChromeSurface._(terminalBackground: terminalBackground);
    }
    return page;
  }

  final Color? backgroundColor;
  final Color? terminalBackground;
}
