import 'package:web/web.dart' as web;

import 'tab_duplicate_store.dart';

/// Browser store in localStorage.
class BrowserTabDuplicateStore implements TabDuplicateStore {
  static const _key = 'atermius.tab-duplicate.v1';

  @override
  Future<String?> read() async {
    try {
      final value = web.window.localStorage.getItem(_key);
      return value == null || value.length > 16 ? null : value;
    } on Object {
      return null;
    }
  }

  @override
  Future<void> write(String value) async =>
      web.window.localStorage.setItem(_key, value);
}

TabDuplicateStore createTabDuplicateStore() => BrowserTabDuplicateStore();
