import 'dart:async';
import 'dart:convert';

import 'package:web/web.dart' as web;

import 'scope.dart';
import 'scope_files.dart';

/// Browser scope files. The Web client is never a target (design I5), so
/// only peers.json lives here, in localStorage under the scope prefix.
RemoteScopeFiles openRemoteScopeFiles({
  required RemoteAccessScope scope,
  String? appSupportPath,
}) => BrowserRemoteScopeFiles(scope.browserKeyPrefix);

final class BrowserRemoteScopeFiles implements RemoteScopeFiles {
  BrowserRemoteScopeFiles(this.prefix);

  final String prefix;

  @override
  String? get path => null;

  @override
  Future<T> locked<T>(String lockName, Future<T> Function() action) =>
      RemoteLocalMutex.run('browser:$prefix$lockName', action);

  @override
  Future<Map<String, Object?>?> readJson(
    String name, {
    int maxBytes = remoteScopeMaxFileBytes,
  }) async {
    try {
      final text = web.window.localStorage.getItem('$prefix$name');
      if (text == null || text.length > maxBytes) return null;
      return decodeRemoteJsonObject(text);
    } on Object {
      return null;
    }
  }

  @override
  Future<bool> exists(String name) async {
    try {
      return web.window.localStorage.getItem('$prefix$name') != null;
    } on Object {
      return false;
    }
  }

  @override
  Future<void> writeJson(String name, Map<String, Object?> value) async {
    web.window.localStorage.setItem('$prefix$name', jsonEncode(value));
  }

  @override
  Future<void> delete(String name) async {
    web.window.localStorage.removeItem('$prefix$name');
  }

  @override
  Stream<void> watch(
    String name, {
    Duration interval = const Duration(milliseconds: 500),
  }) {
    Timer? timer;
    String? last;
    late final StreamController<void> controller;
    void poll() {
      String? next;
      try {
        next = web.window.localStorage.getItem('$prefix$name') ?? '';
      } on Object {
        next = '';
      }
      if (last != null && next != last) controller.add(null);
      last = next;
    }

    controller = StreamController<void>(
      onListen: () {
        poll();
        timer = Timer.periodic(interval, (_) => poll());
      },
      onCancel: () {
        timer?.cancel();
        timer = null;
      },
    );
    return controller.stream;
  }
}
