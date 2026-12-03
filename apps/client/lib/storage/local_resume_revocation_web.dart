import 'package:web/web.dart' as web;

String _marker(String key) => 'atermius.resume-revoked.$key';

Future<bool> isRevoked(String key) async {
  try {
    return web.window.localStorage.getItem(_marker(key)) == '1';
  } catch (_) {
    return true;
  }
}

Future<void> setRevoked(String key, bool revoked) async {
  if (revoked) {
    web.window.localStorage.setItem(_marker(key), '1');
  } else {
    web.window.localStorage.removeItem(_marker(key));
  }
}
