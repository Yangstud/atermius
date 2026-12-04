import 'dart:convert';

import 'package:web/web.dart' as web;

import '../storage/scope_files.dart' show RemoteLocalMutex;
import 'server_source_ack.dart';

const _key = 'atermius.$serverSourceAckFileName';

ServerSourceAckBackend serverSourceAckBackend(
  Future<String?> Function() appSupportPath,
) => _BrowserBackend();

/// localStorage of this origin, shared by the tabs of the same browser.
class _BrowserBackend implements ServerSourceAckBackend {
  @override
  Future<Map<String, Object?>?> read() async {
    try {
      return decodeServerSourceAcks(web.window.localStorage.getItem(_key));
    } on Object {
      return null;
    }
  }

  @override
  Future<void> update(
    Map<String, Object?>? Function(Map<String, Object?> current) update,
  ) => RemoteLocalMutex.run(_key, () async {
    final changed = update(await read() ?? <String, Object?>{});
    if (changed == null) return;
    try {
      web.window.localStorage.setItem(_key, jsonEncode(changed));
    } on Object {
      // Storage full or disabled: the acknowledgement lasts this session.
    }
  });
}
