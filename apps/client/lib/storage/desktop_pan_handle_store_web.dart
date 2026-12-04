import 'package:web/web.dart' as web;

import 'desktop_pan_handle_store.dart';

class BrowserDesktopPanHandleStore implements DesktopPanHandleStore {
  static const _key = 'atermius.desktop-pan-handle.v1';

  @override
  Future<String?> read() async {
    try {
      final value = web.window.localStorage.getItem(_key);
      return value != null && value.length <= desktopPanHandleStoreMaxLength
          ? value
          : null;
    } on Object {
      return null;
    }
  }

  @override
  Future<void> write(String value) async =>
      web.window.localStorage.setItem(_key, value);
}

DesktopPanHandleStore createStore() => BrowserDesktopPanHandleStore();
