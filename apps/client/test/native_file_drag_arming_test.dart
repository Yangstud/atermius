import 'dart:async';
import 'dart:io';

import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/platform/native_file_drag_arming.dart';
import 'package:aterm_client/platform/native_file_drag_arming_io.dart';
import 'package:aterm_client/sftp/local_download_target.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The runner side of `atermius/file_drag_out_ios`, faked: records what Dart
/// sends and sends what UIKit would report.
class _Runner {
  _Runner() {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (missing) throw MissingPluginException();
      return call.method == 'disarm' ? null : true;
    });
  }

  static const channel = MethodChannel(nativeFileDragArmingChannel);
  final calls = <MethodCall>[];
  bool missing = false;

  TestDefaultBinaryMessenger get messenger =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  List<String> get methods => [for (final call in calls) call.method];

  /// Sends [method] from the runner and returns Dart's reply.
  Future<Object?> send(String method, Map<String, Object?> arguments) async {
    const codec = StandardMethodCodec();
    final reply = Completer<Object?>();
    await messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
      (data) =>
          reply.complete(data == null ? null : codec.decodeEnvelope(data)),
    );
    return reply.future;
  }

  void dispose() => messenger.setMockMethodCallHandler(channel, null);
}

class _Events {
  final log = <String>[];

  NativeFileDragArmingEvents get events => NativeFileDragArmingEvents(
    lifted: () => log.add('lifted'),
    began: () => log.add('began'),
    ended: (result, {required began}) =>
        log.add('ended ${result.name} began=$began'),
  );
}

/// A request for one file whose download writes [text] (or fails).
NativeFileDragRequest _request(
  String name, {
  String text = 'remote bytes',
  bool fails = false,
  List<LocalDownloadTarget>? targets,
}) => NativeFileDragRequest(
  items: [NativeFileDragItem(name, directory: false)],
  produce: (target) async {
    targets?.add(target);
    if (fails) return false;
    final writer = await target.openFile([name]);
    await writer.write(Uint8List.fromList(text.codeUnits));
    await writer.commit();
    return true;
  },
);

/// Lets channel messages and the cache folder's file work finish.
Future<void> _settle() async {
  await pumpEventQueue();
  await Future<void>.delayed(const Duration(milliseconds: 20));
  await pumpEventQueue();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory cache;
  late _Runner runner;
  late ChannelNativeFileDragArming arming;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('drag-arming-test-');
    runner = _Runner();
    arming = ChannelNativeFileDragArming(
      cacheDirectory: () async => cache,
      supported: true,
      finishGrace: const Duration(milliseconds: 50),
      unclaimedDrop: const Duration(milliseconds: 100),
    );
  });

  tearDown(() {
    runner.dispose();
    if (cache.existsSync()) cache.deleteSync(recursive: true);
  });

  const row = Rect.fromLTWH(0, 100, 390, 44);

  test('a file list turns the interaction on, the last one off', () async {
    arming.retain();
    arming.retain();
    arming.release();
    await _settle();
    expect(runner.methods, ['enable']);
    expect(runner.calls.single.arguments, {'enabled': true});
    arming.release();
    arming.release(); // unbalanced: ignored
    await _settle();
    expect(runner.methods, ['enable', 'enable']);
    expect(runner.calls.last.arguments, {'enabled': false});
  });

  test('rows are armed only while a file list holds the interaction', () async {
    expect(arming.arm(row, _request('a.txt'), _Events().events), isNull);
    arming.retain();
    final armed = arming.arm(row, _request('a.txt'), _Events().events);
    expect(armed, isNotNull);
    await _settle();
    final arm = runner.calls.last;
    expect(arm.method, 'arm');
    expect(arm.arguments, {
      'id': armed!.id,
      'rect': [0.0, 100.0, 390.0, 44.0],
      'items': [
        {'name': 'a.txt', 'directory': false},
      ],
    });
    expect(
      arming.arm(Rect.zero, _request('a.txt'), _Events().events),
      isNull,
      reason: 'an empty rect',
    );
  });

  test('a touch that ends without a lift disarms its row', () async {
    arming.retain();
    final events = _Events();
    final armed = arming.arm(row, _request('a.txt'), events.events)!;
    armed.disarm();
    armed.disarm();
    await _settle();
    expect(runner.methods, ['enable', 'arm', 'disarm']);
    expect(runner.calls.last.arguments, {'id': armed.id});
    // A late report for it is ignored.
    await runner.send('lift', {'id': armed.id});
    expect(events.log, isEmpty);
  });

  test('a lift that ends without a drag downloads nothing', () async {
    final targets = <LocalDownloadTarget>[];
    arming.retain();
    final events = _Events();
    final armed = arming.arm(
      row,
      _request('a.txt', targets: targets),
      events.events,
    )!;
    await runner.send('lift', {'id': armed.id});
    armed.disarm(); // Flutter's touch was cancelled by the lift
    await runner.send('ended', {
      'id': armed.id,
      'result': 'cancelled',
      'began': false,
    });
    expect(events.log, ['lifted', 'ended cancelled began=false']);
    expect(runner.methods, isNot(contains('disarm')));
    expect(await runner.send('produce', {'id': armed.id}), isNull);
    expect(targets, isEmpty);
    final root = Directory(p.join(cache.path, 'drag-out'));
    expect(
      root.existsSync() ? root.listSync() : const <FileSystemEntity>[],
      isEmpty,
    );
  });

  test(
    'a drop downloads once when the receiver asks, then cleans up',
    () async {
      final targets = <LocalDownloadTarget>[];
      arming.retain();
      final events = _Events();
      final armed = arming.arm(
        row,
        _request('report.pdf', text: 'pdf bytes', targets: targets),
        events.events,
      )!;
      await runner.send('lift', {'id': armed.id});
      await runner.send('began', {'id': armed.id});
      await runner.send('ended', {
        'id': armed.id,
        'result': 'dropped',
        'began': true,
      });
      expect(events.log, ['lifted', 'began', 'ended dropped began=true']);
      expect(targets, isEmpty, reason: 'nothing before the receiver asks');

      final replies = await Future.wait([
        runner.send('produce', {'id': armed.id}),
        runner.send('produce', {'id': armed.id}),
      ]);
      expect(targets, hasLength(1), reason: 'one download for both requests');
      final paths = (replies.first! as List).cast<String>();
      expect(replies.last, paths);
      expect(paths, hasLength(1));
      expect(p.basename(paths.single), 'report.pdf');
      expect(p.isWithin(p.join(cache.path, 'drag-out'), paths.single), isTrue);
      expect(File(paths.single).readAsStringSync(), 'pdf bytes');

      await runner.send('finished', {'id': armed.id});
      expect(File(paths.single).existsSync(), isTrue, reason: 'kept a moment');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(Directory(p.dirname(paths.single)).existsSync(), isFalse);
    },
  );

  /// Lifts, drags and drops [armed] on another app.
  Future<void> drop(NativeFileDragArmed armed) async {
    await runner.send('lift', {'id': armed.id});
    await runner.send('began', {'id': armed.id});
    await runner.send('ended', {
      'id': armed.id,
      'result': 'dropped',
      'began': true,
    });
  }

  test(
    'produced files the runner never reports received go after a while',
    () async {
      // UIKit skips sessionDidTransferItems when the receiver cancelled its
      // copy or went away.
      final arming = ChannelNativeFileDragArming(
        cacheDirectory: () async => cache,
        supported: true,
        keep: const Duration(milliseconds: 100),
      );
      arming.retain();
      final armed = arming.arm(row, _request('a.txt'), _Events().events)!;
      await drop(armed);
      final paths = (await runner.send('produce', {'id': armed.id}))! as List;
      final folder = Directory(p.dirname(paths.single as String));
      expect(folder.existsSync(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(folder.existsSync(), isFalse);
      expect(
        await runner.send('produce', {'id': armed.id}),
        isNull,
        reason: 'the drag is forgotten with its folder',
      );
    },
  );

  test('a report that the receiver has the files, sent while they still '
      'download, is not lost to the keep time', () async {
    final gate = Completer<void>();
    arming.retain();
    final armed = arming.arm(
      row,
      NativeFileDragRequest(
        items: const [NativeFileDragItem('a.txt', directory: false)],
        produce: (target) async {
          await gate.future;
          final writer = await target.openFile(['a.txt']);
          await writer.write(Uint8List.fromList('x'.codeUnits));
          await writer.commit();
          return true;
        },
      ),
      _Events().events,
    )!;
    await drop(armed);
    final reply = runner.send('produce', {'id': armed.id});
    await _settle();
    await runner.send('finished', {'id': armed.id});
    await Future<void>.delayed(const Duration(milliseconds: 80));
    gate.complete();
    final paths = (await reply)! as List;
    final folder = Directory(p.dirname(paths.single as String));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(
      folder.existsSync(),
      isFalse,
      reason: 'the report is not lost to the keep time (an hour here)',
    );
  });

  test('the next drag removes an old produced drop that is still waiting '
      'for its receiver', () async {
    arming.retain();
    final first = arming.arm(row, _request('a.txt'), _Events().events)!;
    await drop(first);
    final paths = (await runner.send('produce', {'id': first.id}))! as List;
    final folder = Directory(p.dirname(paths.single as String));
    final old = DateTime.now().subtract(const Duration(hours: 2));
    Process.runSync('touch', [
      '-d',
      '@${old.millisecondsSinceEpoch ~/ 1000}',
      folder.path,
    ]);

    final second = arming.arm(row, _request('b.txt'), _Events().events)!;
    await drop(second);
    final next = (await runner.send('produce', {'id': second.id}))! as List;
    await _settle();
    expect(folder.existsSync(), isFalse);
    expect(File(next.single as String).existsSync(), isTrue);
    expect(
      await runner.send('produce', {'id': first.id}),
      isNull,
      reason: 'the old drag is forgotten',
    );
  }, skip: Platform.isWindows ? 'sets times with touch' : false);

  test('a failed download answers null and leaves nothing', () async {
    arming.retain();
    final armed = arming.arm(
      row,
      _request('a.txt', fails: true),
      _Events().events,
    )!;
    await runner.send('lift', {'id': armed.id});
    await runner.send('ended', {
      'id': armed.id,
      'result': 'dropped',
      'began': true,
    });
    expect(await runner.send('produce', {'id': armed.id}), isNull);
    expect(Directory(p.join(cache.path, 'drag-out')).listSync(), isEmpty);
  });

  test('a drop nobody asks for expires', () async {
    final targets = <LocalDownloadTarget>[];
    arming.retain();
    final armed = arming.arm(
      row,
      _request('a.txt', targets: targets),
      _Events().events,
    )!;
    await runner.send('lift', {'id': armed.id});
    await runner.send('ended', {
      'id': armed.id,
      'result': 'dropped',
      'began': true,
    });
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await runner.send('produce', {'id': armed.id}), isNull);
    expect(targets, isEmpty);
  });

  test('a new touch replaces an armed row that never lifted', () async {
    arming.retain();
    final first = _Events();
    final a = arming.arm(row, _request('a.txt'), first.events)!;
    final b = arming.arm(row, _request('b.txt'), _Events().events)!;
    expect(b.id, isNot(a.id));
    await runner.send('lift', {'id': a.id});
    expect(first.log, isEmpty, reason: 'the runner only lifts the last arm');
  });

  test('releasing the last file list forgets an armed row', () async {
    arming.retain();
    final events = _Events();
    final armed = arming.arm(row, _request('a.txt'), events.events)!;
    arming.release();
    await runner.send('lift', {'id': armed.id});
    expect(events.log, isEmpty);
  });

  test('old drag folders of earlier runs are cleared, others kept', () async {
    final root = Directory(p.join(cache.path, 'drag-out'))
      ..createSync(recursive: true);
    final old = Directory(p.join(root.path, 'drag-old'))..createSync();
    File(p.join(old.path, 'x')).writeAsStringSync('x');
    final keep = Directory(p.join(root.path, 'mine'))..createSync();
    final fresh = Directory(p.join(root.path, 'drag-fresh'))..createSync();
    final past = DateTime.now().subtract(const Duration(hours: 2));
    Process.runSync('touch', ['-d', past.toIso8601String(), old.path]);
    arming.retain();
    await _settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(old.existsSync(), isFalse);
    expect(keep.existsSync(), isTrue);
    expect(fresh.existsSync(), isTrue);
  });

  test('a runner without the channel turns the feature off', () async {
    runner.missing = true;
    arming.retain();
    for (var i = 0; i < 100 && arming.isSupported; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(runner.methods, ['enable']);
    expect(arming.isSupported, isFalse);
    expect(arming.arm(row, _request('a.txt'), _Events().events), isNull);
  });

  test('other platforms never arm', () {
    final other = ChannelNativeFileDragArming(
      cacheDirectory: () async => cache,
      supported: false,
    );
    other.retain();
    expect(other.isSupported, isFalse);
    expect(other.arm(row, _request('a.txt'), _Events().events), isNull);
    expect(NativeFileDragArming.instance, isA<NativeFileDragArming>());
  });
}
