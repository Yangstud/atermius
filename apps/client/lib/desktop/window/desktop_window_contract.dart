import 'dart:ui';

import '../../domain/window_placement.dart';

class DesktopWindowLaunch {
  const DesktopWindowLaunch({
    required this.port,
    required this.sessionId,
    required this.capability,
    this.tab = false,
    this.workspace,
  });
  final int port;
  final String sessionId;
  final String capability;

  /// The desktop is shown as a tab of this (workspace) window. False for a
  /// monitor window, which only renders.
  final bool tab;

  /// Which workspace the tab came from, as for a moved terminal tab.
  final String? workspace;
}

/// What a detached desktop window shows: the whole desktop, or one remote
/// monitor region ([viewport]) optionally covering the local [coverMonitor].
class DesktopWindowSpec {
  const DesktopWindowSpec({
    required this.title,
    this.viewport,
    this.coverMonitor,
    this.initialPlacement,
    this.workspace,
    this.hostId,
  });
  final String title;
  final Rect? viewport;
  final Rect? coverMonitor;
  final SavedWindowPlacement? initialPlacement;

  /// The workspace the tab is moved out of, so the new window opens the
  /// same one. Only for the whole desktop ([isTab]).
  final String? workspace;

  /// The saved Host the desktop belongs to, so the window that shows the
  /// tab can give it that Host's icon.
  final String? hostId;

  /// The whole desktop moves into a workspace window as a tab. A monitor
  /// region gets a plain window of its own instead.
  bool get isTab => viewport == null && coverMonitor == null;
}
