import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// Takes text the browser is about to insert into Flutter's text input
/// element; returns true when it was taken.
typedef BrowserPasteHandler = bool Function(String text);

// A terminal takes its keyboard input from a single-line <input>. The browser
// turns every line break of text it inserts there into a space, so a pasted
// script reached the program as one long line. The text is taken before the
// browser inserts it: a paste (a phone's long-press Paste, the browser's
// Edit menu, a middle click) and a keyboard commit that holds line breaks
// (a phone keyboard's clipboard). Typing and key shortcuts are left alone.

Object? _owner;
BrowserPasteHandler? _handler;
bool _listening = false;

/// Sends such text to [handler] while [owner], the focused terminal, holds
/// the claim. A later claim replaces an earlier one.
void claimBrowserPaste(Object owner, BrowserPasteHandler handler) {
  _owner = owner;
  _handler = handler;
  if (_listening) return;
  _listening = true;
  // Capture phase on the document: before the engine's own listeners on the
  // input element see the event.
  final document = globalContext['document'] as JSObject;
  for (final (type, listener) in [
    ('paste', _onPaste),
    ('beforeinput', _onBeforeInput),
  ]) {
    document.callMethod<JSAny?>(
      'addEventListener'.toJS,
      type.toJS,
      listener.toJS,
      true.toJS,
    );
  }
}

void releaseBrowserPaste(Object owner) {
  if (!identical(_owner, owner)) return;
  _owner = null;
  _handler = null;
}

void _onPaste(JSObject event) {
  final handler = _handler;
  if (handler == null || !_isFlutterTextInput(event['target'])) return;
  final text = _plainText(event['clipboardData']) ?? '';
  // No text (an image, a file): the browser's default does nothing either.
  if (text.isEmpty) return;
  if (handler(text)) _consume(event);
}

const _insertions = {
  'insertText',
  'insertReplacementText',
  'insertFromPaste',
  'insertFromDrop',
  'insertFromYank',
};

void _onBeforeInput(JSObject event) {
  final handler = _handler;
  if (handler == null || !_bool(event['cancelable'])) return;
  if (!_insertions.contains(_string(event['inputType']))) return;
  if (!_isFlutterTextInput(event['target'])) return;
  final text =
      _string(event['data']) ?? _plainText(event['dataTransfer']) ?? '';
  // Single-line text is typing (or a paste the paste event already took).
  if (!text.contains('\n') && !text.contains('\r')) return;
  if (handler(text)) _consume(event);
}

void _consume(JSObject event) {
  event.callMethod<JSAny?>('preventDefault'.toJS);
  event.callMethod<JSAny?>('stopImmediatePropagation'.toJS);
}

/// The text input element of Flutter's text editing or of its semantics
/// tree; never an element of a platform view or of the page around Flutter.
bool _isFlutterTextInput(JSAny? target) {
  if (target == null || !target.isA<JSObject>()) return false;
  final element = target as JSObject;
  final tag = _string(element['tagName']);
  if (tag != 'INPUT' && tag != 'TEXTAREA') return false;
  final host = element.callMethod<JSAny?>(
    'closest'.toJS,
    'flt-text-editing-host, flt-semantics-host'.toJS,
  );
  return host != null;
}

/// The plain text of a DataTransfer (a clipboard or a drop), if any.
String? _plainText(JSAny? transfer) {
  if (transfer == null || !transfer.isA<JSObject>()) return null;
  return _string(
    (transfer as JSObject)
        .callMethod<JSAny?>('getData'.toJS, 'text/plain'.toJS),
  );
}

String? _string(JSAny? value) =>
    value != null && value.isA<JSString>() ? (value as JSString).toDart : null;

bool _bool(JSAny? value) =>
    value != null && value.isA<JSBoolean>() && (value as JSBoolean).toDart;
