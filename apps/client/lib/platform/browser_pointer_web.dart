import 'package:web/web.dart' as web;

/// Whether the browser's primary pointer is a finger: coarse and unable to
/// hover. True on phones and tablets whatever operating system the browser
/// reports, false on a laptop with a touch screen while its mouse or
/// trackpad is the primary pointer.
bool browserPrimaryPointerIsTouch() {
  try {
    return web.window.matchMedia('(pointer: coarse) and (hover: none)').matches;
  } on Object {
    return false;
  }
}
