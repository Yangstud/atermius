import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Moves the browser focus from a semantics element to the Flutter view that
/// holds it, before that element goes away.
///
/// With Flutter web semantics on (a screen reader), a focused control is a
/// DOM element of the semantics tree. When it is removed while focused (the
/// button that closed a dialog), the browser leaves the focus on the page
/// body. The engine then reports the view as unfocused, and the framework
/// parks focus on its root scope: the control that focus went back to (the
/// terminal under the dialog) gets no keys until it is clicked. With the
/// focus on the view element instead, the view stays focused, and the
/// semantics element of the newly focused control takes the DOM focus as
/// soon as it is built.
void keepDomFocusInFlutterView() {
  final active = web.document.activeElement;
  if (active == null || active.closest('flt-semantics-host') == null) return;
  final view = active.closest('flutter-view');
  if (view == null || !view.isA<web.HTMLElement>()) return;
  (view as web.HTMLElement).focus(web.FocusOptions(preventScroll: true));
}
