import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/platform/native_file_drag_io.dart';
import 'package:aterm_client/sftp/local_download_target.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The runner's end of the drag-out channel.
class _Runner {
  _Runner(String name) : channel = MethodChannel(name) {
    _messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return startReply;
    });
  }

  final MethodChannel channel;
  final calls = <MethodCall>[];
  Object? startReply = true;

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
  String name,
  String text,
) async {
  final writer = await target.openFile([name]);
  await writer.write(utf8.encode(text));
  await writer.commit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory cache;
  var channels = 0;
  late _Runner runner;

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('native-file-drag-');
    runner = _Runner('test/file_drag_out/${channels++}');
  });

  tearDown(() async {
    runner.dispose();
    await cache.delete(recursive: true);
  });

  ChannelNativeFileDragOut dragOut({
    Duration finishGrace = Duration.zero,
    Duration unclaimedDrop = const Duration(minutes: 10),
    Duration keep = nativeFileDragKeep,
  }) => ChannelNativeFileDragOut(
    channel: runner.channel,
    cacheDirectory: () async => cache,
    supported: true,
    finishGrace: finishGrace,
    unclaimedDrop: unclaimedDrop,
    keep: keep,
  );

  group('ChannelNativeFileDragOut', () {
    test('produces the files when the receiver asks and removes them once it '
        'finished copying', () async {
      var produced = 0;
      final result = dragOut().start(
        NativeFileDragRequest(
          items: const [
            NativeFileDragItem('report.txt', directory: false),
            NativeFileDragItem('photos', directory: true),
          ],
          produce: (target) async {
            produced++;
            await _write(target, 'report.txt', 'hello');
            await target.createDirectory(['photos']);
            return true;
          },
        ),
      );
      await _until(() => runner.calls.isNotEmpty);
      expect(runner.calls.single.method, 'start');
      expect(runner.paths.map(p.basename), ['report.txt', 'photos']);
      expect(runner.started['directories'], [false, true]);
      expect(
        p.dirname(runner.folder.path),
        p.join(cache.path, 'drag-out'),
        reason: 'every drag has its own folder in the cache',
      );
      expect(p.basename(runner.folder.path), startsWith('drag-'));
      if (!Platform.isWindows) {
        expect(runner.folder.parent.statSync().mode & 0x1ff, 0x1c0);
      }
      expect(
        runner.folder.listSync(),
        isEmpty,
        reason: 'nothing is downloaded before a receiver asks',
      );

      expect(await runner.send('produce'), isTrue);
      expect(await runner.send('produce'), isTrue, reason: 'asked twice');
      expect(produced, 1);
      expect(File(runner.paths.first).readAsStringSync(), 'hello');
      expect(Directory(runner.paths.last).existsSync(), isTrue);

      await runner.send('ended', {'result': 'dropped'});
      expect(await result, NativeFileDragResult.dropped);
      expect(
        File(runner.paths.first).existsSync(),
        isTrue,
        reason: 'kept for a receiver that copies in the background',
      );
      await runner.send('finished');
      await _until(() => !runner.folder.existsSync());
    });

    for (final ending in ['cancelled', 'reentered']) {
      test('a drag $ending before any receiver asked leaves nothing', () async {
        var produced = 0;
        final result = dragOut().start(
          NativeFileDragRequest(
            items: const [NativeFileDragItem('a.txt', directory: false)],
            produce: (_) async {
              produced++;
              return true;
            },
          ),
        );
        await _until(() => runner.calls.isNotEmpty);
        await runner.send('ended', {'result': ending});
        expect(
          await result,
          ending == 'cancelled'
              ? NativeFileDragResult.cancelled
              : NativeFileDragResult.reentered,
        );
        expect(runner.folder.existsSync(), isFalse);
        expect(await runner.send('produce'), isFalse, reason: 'too late');
        expect(produced, 0);
      });

      test('a download a hovering receiver started stops when the drag is '
          '$ending', () async {
        final release = Completer<bool>();
        var abandoned = 0;
        final result = dragOut().start(
          NativeFileDragRequest(
            items: const [NativeFileDragItem('big.bin', directory: false)],
            produce: (target) async {
              await _write(target, 'big.bin', 'part');
              return release.future;
            },
            abandon: () {
              abandoned++;
              release.complete(false);
            },
          ),
        );
        await _until(() => runner.calls.isNotEmpty);
        final reply = runner.send('produce');
        await _until(() => File(runner.paths.first).existsSync());
        await runner.send('ended', {'result': ending});
        await result;
        expect(await reply, isFalse);
        expect(abandoned, 1);
        await _until(() => !runner.folder.existsSync());
      });
    }

    test('a produced drop whose receiver never reports the end of its copy '
        'is removed after a while', () async {
      // Linux receivers, and Windows ones that copy at once, never send
      // "finished".
      final result = dragOut(keep: const Duration(milliseconds: 50)).start(
        NativeFileDragRequest(
          items: const [NativeFileDragItem('a.txt', directory: false)],
          produce: (target) async {
            await _write(target, 'a.txt', 'copy');
            return true;
          },
        ),
      );
      await _until(() => runner.calls.isNotEmpty);
      expect(await runner.send('produce'), isTrue);
      await runner.send('ended', {'result': 'dropped'});
      expect(await result, NativeFileDragResult.dropped);
      expect(File(runner.paths.first).readAsStringSync(), 'copy');
      await _until(() => !runner.folder.existsSync());
      expect(
        await runner.send('produce'),
        isFalse,
        reason: 'the drag is forgotten with its folder',
      );
    });

    test('the next drag removes an old produced drop that is still waiting '
        'for its receiver', () async {
      final drag = dragOut();
      final first = drag.start(
        NativeFileDragRequest(
          items: const [NativeFileDragItem('a.txt', directory: false)],
          produce: (target) async {
            await _write(target, 'a.txt', 'copy');
            return true;
          },
        ),
      );
      await _until(() => runner.calls.isNotEmpty);
      final folder = runner.folder;
      final firstId = runner.id;
      expect(await runner.send('produce'), isTrue);
      await runner.send('ended', {'result': 'dropped'});
      expect(await first, NativeFileDragResult.dropped);
      final old = DateTime.now().subtract(const Duration(hours: 2));
      Process.runSync('touch', [
        '-d',
        '@${old.millisecondsSinceEpoch ~/ 1000}',
        folder.path,
      ]);

      runner.calls.clear();
      final second = drag.start(
        NativeFileDragRequest(
          items: const [NativeFileDragItem('b.txt', directory: false)],
          produce: (_) async => true,
        ),
      );
      await _until(() => runner.calls.isNotEmpty);
      await _until(() => !folder.existsSync());
      expect(runner.folder.existsSync(), isTrue, reason: 'the running drag');
      await runner.send('ended', {'result': 'cancelled'});
      expect(await second, NativeFileDragResult.cancelled);
      final reply = Completer<Object?>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.handlePlatformMessage(
        runner.channel.name,
        runner.channel.codec.encodeMethodCall(
          MethodCall('produce', {'id': firstId}),
        ),
        (data) => reply.complete(
          data == null ? null : runner.channel.codec.decodeEnvelope(data),
        ),
      );
      expect(await reply.future, isFalse, reason: 'the old drag is forgotten');
    }, skip: Platform.isWindows ? 'sets times with touch' : false);

    test('a drop nobody claims is removed after a while', () async {
      final result = dragOut(unclaimedDrop: const Duration(milliseconds: 20))
          .start(
            NativeFileDragRequest(
              items: const [NativeFileDragItem('a.txt', directory: false)],
              produce: (_) async => true,
            ),
          );
      await _until(() => runner.calls.isNotEmpty);
      await runner.send('ended', {'result': 'dropped'});
      expect(await result, NativeFileDragResult.dropped);
      await _until(() => !runner.folder.existsSync());
    });

    test('a failed download removes its folder', () async {
      final result = dragOut().start(
        NativeFileDragRequest(
          items: const [NativeFileDragItem('a.txt', directory: false)],
          produce: (target) async {
            await _write(target, 'a.txt', 'part');
            return false;
          },
        ),
      );
      await _until(() => runner.calls.isNotEmpty);
      expect(await runner.send('produce'), isFalse);
      expect(runner.folder.existsSync(), isFalse);
      await runner.send('ended', {'result': 'dropped'});
      expect(await result, NativeFileDragResult.dropped);
    });

    test('one drag at a time, and none the runner refuses', () async {
      final drag = dragOut();
      NativeFileDragRequest request() => NativeFileDragRequest(
        items: const [NativeFileDragItem('a.txt', directory: false)],
        produce: (_) async => true,
      );
      final first = drag.start(request());
      expect(await drag.start(request()), NativeFileDragResult.unavailable);
      await _until(() => runner.calls.isNotEmpty);
      await runner.send('ended', {'result': 'cancelled'});
      expect(await first, NativeFileDragResult.cancelled);

      runner.calls.clear();
      runner.startReply = false;
      expect(await drag.start(request()), NativeFileDragResult.unavailable);
      expect(runner.folder.existsSync(), isFalse);
      expect(
        await drag.start(
          NativeFileDragRequest(items: const [], produce: (_) async => true),
        ),
        NativeFileDragResult.unavailable,
      );
    });

    test('a runner without the channel turns the feature off', () async {
      runner.dispose();
      final drag = dragOut();
      expect(drag.isSupported, isTrue);
      final result = await drag.start(
        NativeFileDragRequest(
          items: const [NativeFileDragItem('a.txt', directory: false)],
          produce: (_) async => true,
        ),
      );
      expect(result, NativeFileDragResult.unavailable);
      expect(drag.isSupported, isFalse);
      final root = Directory(p.join(cache.path, 'drag-out'));
      expect(root.listSync(), isEmpty);
    });

    test('removes only its own old drag folders', () async {
      final root = Directory(p.join(cache.path, 'drag-out'))
        ..createSync(recursive: true);
      final outside = Directory(p.join(cache.path, 'outside'))..createSync();
      File(p.join(outside.path, 'keep.txt')).writeAsStringSync('keep');
      Directory(p.join(root.path, 'drag-old', 'sub'))
          .createSync(recursive: true);
      Directory(p.join(root.path, 'drag-new')).createSync();
      Directory(p.join(root.path, 'other-old')).createSync();
      File(p.join(root.path, 'drag-file')).writeAsStringSync('x');
      Link(p.join(root.path, 'drag-link')).createSync(outside.path);
      final old = DateTime.now().subtract(const Duration(hours: 2));
      final stamp = '@${old.millisecondsSinceEpoch ~/ 1000}';
      for (final name in ['drag-old', 'other-old', 'drag-file']) {
        Process.runSync('touch', ['-d', stamp, p.join(root.path, name)]);
      }
      Process.runSync('touch', [
        '-h',
        '-d',
        stamp,
        p.join(root.path, 'drag-link'),
      ]);

      expect(dragOut().isSupported, isTrue);
      await _until(
        () => !Directory(p.join(root.path, 'drag-old')).existsSync(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(root.listSync().map((entity) => p.basename(entity.path)).toSet(), {
        'drag-new',
        'other-old',
        'drag-file',
        'drag-link',
      });
      expect(File(p.join(outside.path, 'keep.txt')).readAsStringSync(), 'keep');
    }, skip: Platform.isWindows ? 'sets times with touch' : false);
  });

  group('DragOutFolderTarget', () {
    test('Windows names: forbidden characters, device names and case', () {
      final target = DragOutFolderTarget(cache, windows: true);
      expect(target.resolve(['a:b?.txt']), ['a_b_.txt']);
      expect(target.resolve(['CON']), ['_CON']);
      expect(target.resolve(['Report.TXT']), ['Report.TXT']);
      expect(target.resolve(['report.txt']), ['report (2).txt']);
      expect(target.resolve(['report.txt']), ['report (2).txt']);
      expect(target.resolve(['dir', 'a<b']), ['dir', 'a_b']);
    });

    test('other systems keep every name the server validated', () {
      final target = DragOutFolderTarget(
        cache,
        windows: false,
        caseInsensitive: false,
      );
      expect(target.resolve(['a:b?.txt']), ['a:b?.txt']);
      expect(target.resolve(['Report.TXT']), ['Report.TXT']);
      expect(target.resolve(['report.txt']), ['report.txt']);
    });

    test('macOS keeps every name but tells apart names that differ only in '
        'case', () {
      // APFS ignores case by default: a kernel tree has both of these.
      final target = DragOutFolderTarget(
        cache,
        windows: false,
        caseInsensitive: true,
      );
      expect(target.resolve(['Makefile']), ['Makefile']);
      expect(target.resolve(['makefile']), ['makefile (2)']);
      expect(target.resolve(['a:b?.txt']), ['a:b?.txt']);
      expect(target.resolve(['dir', 'xt_CONNMARK.h']), [
        'dir',
        'xt_CONNMARK.h',
      ]);
      expect(target.resolve(['dir', 'xt_connmark.h']), [
        'dir',
        'xt_connmark (2).h',
      ]);
      expect(DragOutFolderTarget(cache, windows: true).resolve(['A']), ['A']);
    });

    test('an entry inside a dragged folder whose name the file system already '
        'has for another entry gets the next free name', () async {
      // As APFS does with the composed and decomposed forms of one accented
      // name: here the place is simply taken before the entry is created.
      final target = DragOutFolderTarget(
        cache,
        windows: false,
        caseInsensitive: false,
      );
      await target.createDirectory(['dir']);
      File(p.join(cache.path, 'dir', 'b.txt')).writeAsStringSync('other');
      Directory(p.join(cache.path, 'dir', 'sub')).createSync();

      final writer = await target.openFile(['dir', 'b.txt']);
      await writer.write(utf8.encode('mine'));
      await writer.commit();
      expect(target.resolve(['dir', 'b.txt']), ['dir', 'b (2).txt']);
      expect(
        File(p.join(cache.path, 'dir', 'b (2).txt')).readAsStringSync(),
        'mine',
      );
      expect(
        File(p.join(cache.path, 'dir', 'b.txt')).readAsStringSync(),
        'other',
      );

      await target.createDirectory(['dir', 'sub']);
      final nested = await target.openFile(['dir', 'sub', 'c.txt']);
      await nested.write(utf8.encode('c'));
      await nested.commit();
      expect(
        File(p.join(cache.path, 'dir', 'sub (2)', 'c.txt')).readAsStringSync(),
        'c',
      );
      expect(Directory(p.join(cache.path, 'dir', 'sub')).listSync(), isEmpty);

      // Never twice for one entry, and the dragged entries keep the paths
      // the runner was given.
      await expectLater(
        target.openFile(['dir', 'b.txt']),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        target.createDirectory(['dir', 'sub']),
        throwsA(isA<FileSystemException>()),
      );
      File(p.join(cache.path, 'top.txt')).writeAsStringSync('other');
      await expectLater(
        target.openFile(['top.txt']),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.resolve(['top.txt']), ['top.txt']);
    });

    test('writes only new entries inside its folder', () async {
      final target = DragOutFolderTarget(cache, windows: false);
      await target.createDirectory(['dir']);
      await expectLater(
        target.createDirectory(['dir']),
        throwsA(isA<FileSystemException>()),
      );
      await _write(target, 'kept.txt', 'kept');
      expect(File(p.join(cache.path, 'kept.txt')).readAsStringSync(), 'kept');
      await expectLater(
        target.openFile(['kept.txt']),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(p.join(cache.path, 'kept.txt')).readAsStringSync(), 'kept');
      await expectLater(
        target.createDirectory(['..']),
        throwsA(isA<FileSystemException>()),
      );

      final partial = await target.openFile(['partial.bin']);
      await partial.write(utf8.encode('half'));
      await partial.abort();
      expect(File(p.join(cache.path, 'partial.bin')).existsSync(), isFalse);
    });
  });

  test('nativeDragLocalName', () {
    expect(nativeDragLocalName('a|b*c"d', windows: true), 'a_b_c_d');
    expect(nativeDragLocalName('notes. ', windows: true), 'notes__');
    expect(nativeDragLocalName('com1.txt', windows: true), '_com1.txt');
    expect(nativeDragLocalName('nul', windows: true), '_nul');
    expect(nativeDragLocalName('console', windows: true), 'console');
    expect(nativeDragLocalName('tab\there', windows: true), 'tab_here');
    expect(nativeDragLocalName('a|b. ', windows: false), 'a|b. ');
  });
}
