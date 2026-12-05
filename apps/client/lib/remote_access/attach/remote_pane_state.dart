// Window-side state of terminal panes that remote attach needs, shared
// between AppController and the session workspace without either importing
// the other:
// - which sessions the workspace view shows right now (A's visible tab owns
//   the PTY size, design I16);
// - which attached tabs on C are view-only, for the "View only" indicator
//   (design §9: input is dropped without the lease).
import 'dart:async';

import 'package:flutter/foundation.dart';

/// The "View only" state of one attached tab.
@immutable
class RemoteViewOnlyState {
  const RemoteViewOnlyState({this.takeControl});

  /// Asks the target for the controller lease; with `takeover` it is taken
  /// from another viewer. Throws RemoteAccessException (`CONTROL_BUSY`,
  /// `FEATURE_OFF`, …) when denied. Null: control cannot be asked for.
  final Future<void> Function({bool takeover})? takeControl;
}

class RemoteTerminalPanes extends ChangeNotifier {
  RemoteTerminalPanes._();

  static final RemoteTerminalPanes instance = RemoteTerminalPanes._();

  final Map<Object, Set<String>> _shownBy = {};
  final Map<String, RemoteViewOnlyState> _viewOnly = {};

  /// Whether a workspace view lays out a pane for [sessionId].
  bool shown(String sessionId) =>
      _shownBy.values.any((ids) => ids.contains(sessionId));

  /// Called by a workspace view (one [owner] per view) after each layout
  /// with the session ids of its panes; [releaseShown] when it goes away.
  void setShown(Object owner, Set<String> sessionIds) {
    final previous = _shownBy[owner];
    if (sessionIds.isEmpty) {
      if (_shownBy.remove(owner) != null) notifyListeners();
      return;
    }
    if (previous != null && setEquals(previous, sessionIds)) return;
    _shownBy[owner] = Set.unmodifiable(sessionIds);
    notifyListeners();
  }

  /// Called from a workspace view's `dispose`: forgets [owner] at once, but
  /// tells listeners only after the current frame. The view is unmounted
  /// while the framework finalizes the tree, and a listener in another pane
  /// (the View only indicator) must not be marked dirty then.
  void releaseShown(Object owner) {
    if (_shownBy.remove(owner) == null) return;
    if (_releaseNotifyScheduled) return;
    _releaseNotifyScheduled = true;
    scheduleMicrotask(() {
      _releaseNotifyScheduled = false;
      notifyListeners();
    });
  }

  bool _releaseNotifyScheduled = false;

  RemoteViewOnlyState? viewOnly(String sessionId) => _viewOnly[sessionId];

  void setViewOnly(String sessionId, RemoteViewOnlyState? state) {
    final previous = _viewOnly[sessionId];
    if (state == null) {
      if (_viewOnly.remove(sessionId) != null) notifyListeners();
      return;
    }
    if (identical(previous, state)) return;
    _viewOnly[sessionId] = state;
    notifyListeners();
  }

  @visibleForTesting
  void reset() {
    _shownBy.clear();
    _viewOnly.clear();
    notifyListeners();
  }
}
