import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/platform/native_file_drag_io.dart';
import 'package:aterm_client/sftp/local_download_target.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The Android side of the drag-out channel, as FileDragOut.kt drives it:
/// `start` from the long-press, `produce` from the content provider when the
/// receiving app opens a URI (possibly before Android reports the drop),
/// `ended`, and `finished` once the receiver left the URIs alone.
class _Android {
  _Android(String name) : channel = MethodChannel(name) {
    _messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
  }

  final MethodChannel channel;
  final calls = <MethodCall>[];

  TestDefaultBinaryMessenger get _messenger =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Map<Object?, Object?> get started => calls.single.arguments as Map;
  int get id => started['id']! as int;
  List<String> get paths => (started['paths']! as List).cast<String>();
  Directory get folder => Directory(p.dirname(paths.first));

  Future<Object?> send(String method, [Map<String, Object?>? extra]) {
    final reply = Completer<Object?>();
    _messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(method, {'id': id, ...?extra})),
      (data) => reply.complete(
        data == null ? null : channel.codec.decodeEnvelope(data),
      ),
    );
    return reply.future;
  }

  void dispose() => _messenger.setMockMethodCallHandler(channel, null);
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _write(
  LocalDownloadTarget target,
  List<String> path,
  String text,
) async {
  final writer = await target.openFile(path);
  await writer.write(utf8.encode(text));
  await writer.commit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory cache;
  var channels = 0;
  late _Android android;

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('native-file-drag-android-');
    android = _Android('test/file_drag_out_android/${channels++}');
  });

  tearDown(() async {
    android.dispose();
    await cache.delete(recursive: true);
  });

  ChannelNativeFileDragOut dragOut() => ChannelNativeFileDragOut(
    channel: android.channel,
    cacheDirectory: () async => cache,
    supported: true,
    finishGrace: Duration.zero,
  );

  NativeFileDragRequest request({
    required Future<bool> Function(LocalDownloadTarget target) produce,
  }) => NativeFileDragRequest(
    items: const [
      NativeFileDragItem('report.pdf', directory: false, size: 1234),
      NativeFileDragItem('Project', directory: true),
    ],
    produce: produce,
  );

  test('start hands Android the entry paths it serves, their kinds and the '
      'listed sizes', () async {
    final result = dragOut().start(request(produce: (_) async => true));
    await _until(() => android.calls.isNotEmpty);
    expect(android.calls.single.method, 'start');
    expect(android.started['directories'], [false, true]);
    expect(android.started['sizes'], [
      1234,
      null,
    ], reason: 'answered to a receiver that asks before the download');
    // FileDragOut.kt serves only entries directly inside a `drag-*` folder
    // of the app cache's `drag-out` folder.
    for (final path in android.paths) {
      expect(p.isAbsolute(path), isTrue);
      expect(p.basename(p.dirname(path)), startsWith('drag-'));
      expect(p.dirname(p.dirname(path)), p.join(cache.path, 'drag-out'));
    }
    expect(android.paths.map(p.basename), ['report.pdf', 'Project']);
    await android.send('ended', {'result': 'cancelled'});
    expect(await result, NativeFileDragResult.cancelled);
    expect(android.folder.existsSync(), isFalse);
  });

  test(
    'a receiver that reads inside its drop handler gets the files before '
    'Android reports the drop; they stay until Android says it is done',
    () async {
      var produced = 0;
      final result = dragOut().start(
        request(
          produce: (target) async {
            produced++;
            await _write(target, ['report.pdf'], 'pdf');
            await target.createDirectory(['Project']);
            await _write(target, ['Project', 'README.md'], '# Project');
            return true;
          },
        ),
      );
      await _until(() => android.calls.isNotEmpty);
      expect(
        android.folder.listSync(),
        isEmpty,
        reason: 'nothing before a read',
      );

      // Two URIs opened at once: one download.
      final replies = await Future.wait([
        android.send('produce'),
        android.send('produce'),
      ]);
      expect(replies, [true, true]);
      expect(produced, 1);
      expect(File(android.paths.first).readAsStringSync(), 'pdf');
      expect(
        File(p.join(android.paths.last, 'README.md')).readAsStringSync(),
        '# Project',
        reason: 'the folder Android zips while the receiver reads it',
      );

      await android.send('ended', {'result': 'dropped'});
      expect(await result, NativeFileDragResult.dropped);
      expect(File(android.paths.first).existsSync(), isTrue);

      await android.send('finished');
      await _until(() => !android.folder.existsSync());
      expect(await android.send('produce'), isFalse, reason: 'URIs are gone');
    },
  );

  test('a drop whose receiver never reads is removed when Android gives up '
      'on it, without downloading', () async {
    var produced = 0;
    final result = dragOut().start(
      request(
        produce: (_) async {
          produced++;
          return true;
        },
      ),
    );
    await _until(() => android.calls.isNotEmpty);
    await android.send('ended', {'result': 'dropped'});
    expect(await result, NativeFileDragResult.dropped);
    expect(android.folder.existsSync(), isTrue);
    await android.send('finished');
    await _until(() => !android.folder.existsSync());
    expect(produced, 0);
  });

  test('a download that fails answers the read with nothing and removes the '
      'partial copy', () async {
    final result = dragOut().start(
      request(
        produce: (target) async {
          await _write(target, ['report.pdf'], 'part');
          return false;
        },
      ),
    );
    await _until(() => android.calls.isNotEmpty);
    expect(await android.send('produce'), isFalse);
    expect(android.folder.existsSync(), isFalse);
    await android.send('ended', {'result': 'dropped'});
    expect(await result, NativeFileDragResult.dropped);
  });
}
