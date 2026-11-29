@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/platform/resident_beacon_io.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  Future<Directory> where() async => dir;
  File marker() => File('${dir.path}/${FileResidentBeacon.fileName}');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('atermius-beacon-');
  });
  tearDown(() => dir.delete(recursive: true));

  test('a second start wakes the hidden instance', () async {
    final beacon = FileResidentBeacon(directory: where);
    var shown = 0;
    await beacon.raise(() async => shown++);
    final written = jsonDecode(await marker().readAsString()) as Map;
    expect(written['pid'], pid);
    expect(written['key'], matches(RegExp(r'^[0-9a-f]{32}$')));
    if (!Platform.isWindows) {
      // Only this user's processes may read the key.
      expect((await marker().stat()).mode & 0x3f, 0);
    }

    expect(await FileResidentBeacon.wake(directory: where), isTrue);
    expect(shown, 1);
    // Asking is all there is: anything else, or a wrong key, is refused.
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (final path in ['/show?key=${'0' * 32}', '/show', '/', '/quit']) {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${written['port']}$path'),
      );
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 404, reason: path);
    }
    expect(shown, 1);

    // Shown again: nothing answers and nothing is left behind.
    await beacon.lower();
    expect(await marker().exists(), isFalse);
    expect(await FileResidentBeacon.wake(directory: where), isFalse);
  });

  test('without a hidden instance a start goes on as usual', () async {
    expect(await FileResidentBeacon.wake(directory: where), isFalse);

    // A trace left by an instance that is gone is removed.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    await marker().writeAsString(
      jsonEncode({'v': 1, 'pid': 1, 'port': port, 'key': 'a' * 32}),
    );
    expect(
      await FileResidentBeacon.wake(
        directory: where,
        limit: const Duration(milliseconds: 500),
      ),
      isFalse,
    );
    expect(await marker().exists(), isFalse);

    // So is one that cannot be understood.
    await marker().writeAsString('{"v":1,"port":"x"}');
    expect(await FileResidentBeacon.wake(directory: where), isFalse);
    expect(await marker().exists(), isFalse);
  });

  test('an instance removes only its own trace', () async {
    final first = FileResidentBeacon(directory: where);
    final second = FileResidentBeacon(directory: where);
    var shown = '';
    await first.raise(() async => shown += '1');
    // Another instance hid later and owns the file now.
    await second.raise(() async => shown += '2');
    await first.lower();
    expect(await marker().exists(), isTrue);
    expect(await FileResidentBeacon.wake(directory: where), isTrue);
    expect(shown, '2');
    await second.lower();
    expect(await marker().exists(), isFalse);
  });

  test('raising again replaces the listener; lowering twice is harmless',
      () async {
    final beacon = FileResidentBeacon(directory: where);
    var shown = '';
    await beacon.raise(() async => shown += 'a');
    await beacon.raise(() async => shown += 'b');
    expect(await FileResidentBeacon.wake(directory: where), isTrue);
    expect(shown, 'b');
    await beacon.lower();
    await beacon.lower();
    expect(await marker().exists(), isFalse);
  });
}
