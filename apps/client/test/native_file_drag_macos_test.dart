import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/platform/native_file_drag_io.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The macOS runner (macos/Runner/FileDragOutChannel.swift) drives
/// [ChannelNativeFileDragOut] in an order the other runners don't:
/// - an AppKit drag cannot be cancelled from code, so after `reentered` the
///   same system drag is taken back by the next `start` (same items, new id
///   and folder) when the pointer leaves the window again;
/// - Finder asks for file promises after the drag ended (`ended: dropped`,
///   then one `produce` per promised item), and the runner moves the
///   produced items out of the folder before it reports `finished`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var channels = 0;
  late MethodChannel channel;
  late List<Map<Object?, Object?>> starts;
  late Directory cache;
  var produced = 0;

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('native-file-drag-macos-');
    starts = [];
    produced = 0;
    channel = MethodChannel('test/file_drag_out_macos/${channels++}');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') {
        starts.add(call.arguments as Map<Object?, Object?>);
        return true;
      }
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await cache.delete(recursive: true);
  });

  /// A call from the runner; completes with Dart's answer.
  Future<Object?> fromRunner(String method, int id, [String? result]) {
    final reply = Completer<Object?>();
    messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall(method, {'id': id, 'result': ?result}),
      ),
      (data) => reply.complete(
        data == null ? null : channel.codec.decodeEnvelope(data),
      ),
    );
    return reply.future;
  }

  Future<void> until(bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  final request = NativeFileDragRequest(
    items: const [
      NativeFileDragItem('notes.txt', directory: false),
      NativeFileDragItem('logs', directory: true),
    ],
    produce: (target) async {
      produced++;
      final file = await target.openFile(['notes.txt']);
      await file.write(utf8.encode('hello'));
      await file.commit();
      await target.createDirectory(['logs']);
      final inner = await target.openFile(['logs', 'a.log']);
      await inner.write(utf8.encode('log'));
      await inner.commit();
      return true;
    },
  );

  ChannelNativeFileDragOut dragOut({Duration keep = nativeFileDragKeep}) =>
      ChannelNativeFileDragOut(
        channel: channel,
        cacheDirectory: () async => cache,
        supported: true,
        finishGrace: Duration.zero,
        keep: keep,
      );

  test('back over the window, out again, dropped on Finder', () async {
    final out = dragOut();
    final first = out.start(request);
    await until(() => starts.length == 1);
    final firstId = starts[0]['id']! as int;
    final firstPaths = (starts[0]['paths']! as List).cast<String>();
    expect(firstPaths.map(p.basename), ['notes.txt', 'logs']);
    expect(starts[0]['directories'], [false, true]);

    // Back over the window: the in-window drag goes on, nothing downloaded.
    await fromRunner('ended', firstId, 'reentered');
    expect(await first, NativeFileDragResult.reentered);
    await until(() => !Directory(p.dirname(firstPaths.first)).existsSync());
    expect(produced, 0);

    // Out again: the same AppKit drag now stands for this start.
    final second = out.start(request);
    await until(() => starts.length == 2);
    final secondId = starts[1]['id']! as int;
    final secondPaths = (starts[1]['paths']! as List).cast<String>();
    expect(secondId, isNot(firstId));
    expect(secondPaths.map(p.basename), ['notes.txt', 'logs']);

    // Finder takes the drop first and asks for the promises afterwards,
    // once per item.
    await fromRunner('ended', secondId, 'dropped');
    expect(await second, NativeFileDragResult.dropped);
    expect(await fromRunner('produce', secondId), isTrue);
    expect(await fromRunner('produce', secondId), isTrue);
    expect(produced, 1);
    expect(File(secondPaths[0]).readAsStringSync(), 'hello');
    expect(File(p.join(secondPaths[1], 'a.log')).readAsStringSync(), 'log');

    // The runner moved both items to where Finder wanted them.
    final desktop = await Directory(p.join(cache.path, 'Desktop')).create();
    await File(secondPaths[0]).rename(p.join(desktop.path, 'notes.txt'));
    await Directory(secondPaths[1]).rename(p.join(desktop.path, 'logs'));
    await fromRunner('finished', secondId);
    await until(() => !Directory(p.dirname(secondPaths.first)).existsSync());
    expect(File(p.join(desktop.path, 'notes.txt')).readAsStringSync(), 'hello');
    expect(File(p.join(desktop.path, 'logs', 'a.log')).existsSync(), isTrue);
  });

  test('released back inside the window: nothing is downloaded', () async {
    final pending = dragOut().start(request);
    await until(() => starts.length == 1);
    final id = starts.single['id']! as int;
    final folder = p.dirname((starts.single['paths']! as List).first as String);
    await fromRunner('ended', id, 'reentered');
    expect(await pending, NativeFileDragResult.reentered);
    // The promise-less AppKit drag still reports its end afterwards.
    await fromRunner('finished', id);
    expect(await fromRunner('produce', id), isFalse);
    expect(produced, 0);
    await until(() => !Directory(folder).existsSync());
  });

  test('taken back after reentry, dropped, and never finished: the files '
      'go after a while', () async {
    // A promise the receiver never answers keeps the AppKit drag (and its
    // "finished") from ever coming; the produced copy still goes.
    final out = dragOut(keep: const Duration(milliseconds: 50));
    final first = out.start(request);
    await until(() => starts.length == 1);
    await fromRunner('ended', starts[0]['id']! as int, 'reentered');
    expect(await first, NativeFileDragResult.reentered);

    final second = out.start(request);
    await until(() => starts.length == 2);
    final id = starts[1]['id']! as int;
    final folder = p.dirname((starts[1]['paths']! as List).first as String);
    await fromRunner('ended', id, 'dropped');
    expect(await second, NativeFileDragResult.dropped);
    expect(await fromRunner('produce', id), isTrue);
    expect(Directory(folder).existsSync(), isTrue);
    await until(() => !Directory(folder).existsSync());
    expect(
      await fromRunner('produce', id),
      isFalse,
      reason: 'the drag is forgotten with its folder',
    );
    expect(produced, 1);
  });
}
