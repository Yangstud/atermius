import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path_provider/path_provider.dart';

import 'resident_beacon.dart';

/// A loopback listener on a port of its own, named in a file only this
/// user's processes can read together with a random key. Another start
/// reads the file and asks `GET /show?key=…`.
class FileResidentBeacon implements ResidentBeacon {
  FileResidentBeacon({Future<Directory> Function()? directory})
    : _directory = directory ?? getApplicationSupportDirectory;

  static const fileName = 'resident-window-v1.json';
  static const _maxLength = 512;

  final Future<Directory> Function() _directory;
  HttpServer? _server;
  String? _key;
  int _generation = 0;

  static Future<File> _file(Future<Directory> Function() directory) async =>
      File('${(await directory()).path}/$fileName');

  @override
  Future<void> raise(Future<void> Function() onShow) async {
    final generation = ++_generation;
    try {
      await _close();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final random = Random.secure();
      final key = [
        for (var i = 0; i < 16; i++)
          random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ].join();
      if (generation != _generation) {
        await server.close(force: true);
        return;
      }
      _server = server;
      _key = key;
      server.listen((request) {
        final asked =
            request.method == 'GET' &&
            request.uri.path == '/show' &&
            request.uri.queryParameters['key'] == key;
        request.response.statusCode = asked ? 200 : 404;
        unawaited(request.response.close().catchError((Object _) {}));
        if (asked) unawaited(onShow().catchError((Object _) {}));
      }, onError: (Object _) {});
      final file = await _file(_directory);
      await file.parent.create(recursive: true);
      final temporary = await file.parent.createTemp('.resident-');
      try {
        final candidate = File('${temporary.path}/value');
        await candidate.writeAsString(
          jsonEncode({'v': 1, 'pid': pid, 'port': server.port, 'key': key}),
          flush: true,
        );
        if (!Platform.isWindows) {
          await Process.run('chmod', ['600', candidate.path]);
        }
        await candidate.rename(file.path);
      } finally {
        await temporary.delete(recursive: true);
      }
      if (generation != _generation) await lower();
    } on Object {
      await _close();
    }
  }

  Future<void> _close() async {
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } on Object {
        // Already gone.
      }
    }
  }

  @override
  Future<void> lower() async {
    ++_generation;
    final key = _key;
    _key = null;
    await _close();
    if (key == null) return;
    try {
      final file = await _file(_directory);
      // Only our own trace: another instance may have hidden meanwhile.
      if (_read(await file.readAsString())?.key == key) await file.delete();
    } on Object {
      // Nothing to remove.
    }
  }

  static ({int port, String key})? _read(String text) {
    if (text.length > _maxLength) return null;
    try {
      final value = jsonDecode(text);
      if (value is! Map || value['v'] != 1) return null;
      final port = value['port'], key = value['key'];
      if (port is! int || port < 1 || port > 65535) return null;
      if (key is! String || !RegExp(r'^[0-9a-f]{32}$').hasMatch(key)) {
        return null;
      }
      return (port: port, key: key);
    } on FormatException {
      return null;
    }
  }

  /// Asks the instance the file names to show its window. True when it
  /// answered; a file nobody answers for is removed.
  static Future<bool> wake({
    Future<Directory> Function()? directory,
    Duration limit = const Duration(milliseconds: 1500),
  }) async {
    try {
      final file = await _file(directory ?? getApplicationSupportDirectory);
      if (!await file.exists()) return false;
      final beacon = _read(await file.readAsString());
      var answered = false;
      if (beacon != null) {
        final client = HttpClient()..connectionTimeout = limit;
        try {
          final request = await client
              .getUrl(
                Uri(
                  scheme: 'http',
                  host: InternetAddress.loopbackIPv4.address,
                  port: beacon.port,
                  path: '/show',
                  queryParameters: {'key': beacon.key},
                ),
              )
              .timeout(limit);
          final response = await request.close().timeout(limit);
          await response.drain<void>().timeout(limit);
          answered = response.statusCode == 200;
        } on Object {
          answered = false;
        } finally {
          client.close(force: true);
        }
      }
      if (!answered) {
        try {
          await file.delete();
        } on Object {
          // Left for the next start.
        }
      }
      return answered;
    } on Object {
      return false;
    }
  }
}

bool get _applies =>
    (Platform.isWindows || Platform.isLinux) &&
    !Platform.environment.containsKey('FLUTTER_TEST');

ResidentBeacon createResidentBeacon() =>
    _applies ? FileResidentBeacon() : const NoResidentBeacon();

Future<bool> handOverToHiddenInstance() async {
  if (!_applies || !await FileResidentBeacon.wake()) return false;
  // The other instance shows its window; this one has nothing to add.
  exit(0);
}
