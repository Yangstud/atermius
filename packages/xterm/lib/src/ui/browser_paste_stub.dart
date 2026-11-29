/// Takes text the browser is about to insert into Flutter's text input
/// element; returns true when it was taken.
typedef BrowserPasteHandler = bool Function(String text);

/// Only the Web has a browser that inserts text by itself.
void claimBrowserPaste(Object owner, BrowserPasteHandler handler) {}

void releaseBrowserPaste(Object owner) {}
