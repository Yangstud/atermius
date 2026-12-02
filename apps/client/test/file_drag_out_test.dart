import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:aterm_client/attachments/attachment_file_saver_model.dart';
import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/sftp/local_download_target.dart';
import 'package:aterm_client/sftp/remote_file_operations.dart';
import 'package:aterm_client/ssh/file_workspace_controller.dart';
import 'package:aterm_client/ssh/local_profile_sftp_controller.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/remote_file_workspace.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/memory_remote_fs.dart';

class _Client extends Fake implements SSHClient {}

class _Session extends Fake implements SSHSession {}

class _Transport extends Fake
    implements LocalProfileSftpTransport, RemoteFileSystemOperations {
  _Transport(this.fs);
  final MemoryRemoteFs fs;
  @override
  Future<List<SftpName>> listDirectory(String path) => fs.listDirectory(path);
  @override
  Future<SftpFileAttrs?> lstat(String path) => fs.lstat(path);
  @override
  Stream<List<SftpName>> readDirectory(String path) => fs.readDirectory(path);
  @override
  Future<void> createDirectory(String path) => fs.createDirectory(path);
  @override
  Future<void> renameNoReplace(String from, String to) =>
      fs.renameNoReplace(from, to);
  @override
  Future<void> removeFile(String path) => fs.removeFile(path);
  @override
  Future<void> removeDirectory(String path) => fs.removeDirectory(path);
  @override
  Future<void> close() async {}
}

/// A local folder in memory.
class _Target implements LocalDownloadTarget {
  final directories = <String>[];
  final files = <String, String>{};
  final aborted = <String>[];

  @override
  Future<void> createDirectory(List<String> segments) async =>
      directories.add(segments.join('/'));

  @override
  Future<AttachmentStreamingSaveWriter> openFile(List<String> segments) async =>
      _Writer(this, segments.join('/'));
}

class _Writer implements AttachmentStreamingSaveWriter {
  _Writer(this.target, this.path);
  final _Target target;
  final String path;
  final _bytes = BytesBuilder();

  @override
  Future<void> write(Uint8List plaintextChunk) async =>
      _bytes.add(plaintextChunk);

  @override
  Future<void> commit() async =>
      target.files[path] = latin1.decode(_bytes.takeBytes());

  @override
  Future<void> abort() async => target.aborted.add(path);
}

/// Serves files of [fs] one byte at a time; [hold] holds every file back
/// until it completes or the transfer is cancelled.
class _Downloads {
  _Downloads(this.fs);
  final MemoryRemoteFs fs;
  final started = <String>[];
  Completer<void>? hold;
  Object? error;

  Future<int> call({
    required String remotePath,
    required AttachmentStreamingSaveWriter destination,
    required SshTransferCancellation cancellation,
    required void Function(SshTransferProgress progress) onProgress,
  }) async {
    started.add(remotePath);
    try {
      final hold = this.hold;
      if (hold != null) {
        await Future.any([hold.future, cancellation.whenCancelled]);
      }
      cancellation.check();
      if (error != null) throw error!;
      final bytes = fs.nodes[remotePath]!.bytes!;
      for (var i = 0; i < bytes.length; i++) {
        await destination.write(Uint8List.fromList([bytes[i]]));
        onProgress(
          SshTransferProgress(
            i + 1,
            bytes.length,
            SshTransferPhase.transferring,
          ),
        );
      }
      await destination.commit();
      return bytes.length;
    } catch (_) {
      await destination.abort();
      rethrow;
    }
  }
}

class _FakeDragOut implements NativeFileDragOut {
  @override
  bool isSupported = true;
  final requests = <NativeFileDragRequest>[];
  Completer<NativeFileDragResult>? running;

  @override
  Future<NativeFileDragResult> start(NativeFileDragRequest request) {
    requests.add(request);
    return (running = Completer<NativeFileDragResult>()).future;
  }
}

void main() {
  late MemoryRemoteFs fs;
  late _Downloads downloads;

  setUp(() {
    fs = MemoryRemoteFs()
      ..addDirectory('/srv')
      ..addFile('/srv/a.txt', 'A')
      ..addDirectory('/srv/dir')
      ..addFile('/srv/dir/b.txt', 'BB')
      ..addDirectory('/srv/dir/sub')
      ..addFile('/srv/dir/sub/c.txt', 'CCC');
    downloads = _Downloads(fs);
  });

  FileWorkspaceController controller({
    SshTransferProtocol protocol = SshTransferProtocol.sftp,
  }) => FileWorkspaceController(
    connection: SshConnection(client: _Client(), session: _Session()),
    protocol: protocol,
    initialPath: '/srv',
    transportFactory: (_) async => _Transport(fs),
    downloader: downloads.call,
  );

  Future<List<SftpName>> entries(List<String> names) async {
    final listing = await fs.listDirectory('/srv');
    return [
      for (final name in names)
        listing.firstWhere((entry) => entry.filename == name),
    ];
  }

  group('FileWorkspaceController.downloadEntries', () {
    test('downloads files and whole folders into the target', () async {
      final model = controller();
      final target = _Target();
      final seen = <(int, int)>[];
      RemoteFileActivity? activity;
      await model.downloadEntries(
        '/srv',
        await entries(['a.txt', 'dir']),
        target,
        onActivity: (running) {
          activity = running;
          running.addListener(() => seen.add((running.done, running.total)));
        },
      );
      expect(activity!.kind, RemoteFileActivityKind.download);
      expect(target.files, {
        'a.txt': 'A',
        'dir/b.txt': 'BB',
        'dir/sub/c.txt': 'CCC',
      });
      expect(target.directories, ['dir', 'dir/sub']);
      expect(downloads.started.toSet(), {
        '/srv/a.txt',
        '/srv/dir/b.txt',
        '/srv/dir/sub/c.txt',
      });
      expect(seen.last, (6, 6));
      expect(model.activity, isNull);
      await model.close();
    });

    test('a link in a folder stops it before anything is written', () async {
      fs.addLink('/srv/dir/link', '/etc');
      final model = controller();
      final target = _Target();
      await expectLater(
        model.downloadEntries('/srv', await entries(['dir']), target),
        throwsA(
          isA<RemoteFileOperationException>().having(
            (error) => error.error,
            'error',
            RemoteFileOperationError.unsupportedEntry,
          ),
        ),
      );
      expect(target.directories, isEmpty);
      expect(downloads.started, isEmpty);
      await model.close();
    });

    test('Cancel stops the running file and the rest', () async {
      final model = controller();
      final target = _Target();
      RemoteFileActivity? activity;
      downloads.hold = Completer<void>();
      final running = model.downloadEntries(
        '/srv',
        await entries(['dir']),
        target,
        onActivity: (value) => activity = value,
      );
      while (downloads.started.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      activity!.cancel();
      await expectLater(running, throwsA(isA<SshTransferCancelled>()));
      expect(downloads.started, ['/srv/dir/b.txt']);
      expect(target.files, isEmpty);
      await model.close();
    });

    test('cancelled as it starts, nothing is downloaded', () async {
      final model = controller();
      await expectLater(
        model.downloadEntries(
          '/srv',
          await entries(['a.txt']),
          _Target(),
          onActivity: (activity) => activity.cancel(),
        ),
        throwsA(isA<SshTransferCancelled>()),
      );
      expect(downloads.started, isEmpty);
      await model.close();
    });

    test('a busy or closed tab refuses', () async {
      final model = controller();
      final release = downloads.hold = Completer<void>();
      final first = model.downloadEntries(
        '/srv',
        await entries(['a.txt']),
        _Target(),
      );
      await Future<void>.delayed(Duration.zero);
      while (model.activity == null) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await expectLater(
        model.downloadEntries('/srv', await entries(['a.txt']), _Target()),
        throwsA(isA<StateError>()),
      );
      release.complete();
      await first;
      await model.close();
      await expectLater(
        model.downloadEntries('/srv', await entries(['a.txt']), _Target()),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('dragging rows out of the window', () {
    late _FakeDragOut dragOut;

    setUp(() {
      dragOut = _FakeDragOut();
      NativeFileDragOut.debugInstance = dragOut;
    });

    tearDown(() => NativeFileDragOut.debugInstance = null);

    Future<FileWorkspaceController> pump(WidgetTester tester) async {
      // Desktop rows are draggable; reset in [finish].
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final model = controller();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(body: RemoteFileWorkspace(controller: model)),
        ),
      );
      await tester.pumpAndSettle();
      return model;
    }

    Future<void> finish(
      WidgetTester tester,
      FileWorkspaceController model,
    ) async {
      await tester.pumpWidget(const SizedBox());
      await model.close();
      debugDefaultTargetPlatformOverride = null;
    }

    /// Pumps until [future] is done (it may wait for the widget tree).
    Future<T> settle<T>(WidgetTester tester, Future<T> future) async {
      late T value;
      var done = false;
      unawaited(
        future.then((result) {
          value = result;
          done = true;
        }),
      );
      for (var i = 0; i < 100 && !done; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(done, isTrue);
      return value;
    }

    Offset row(WidgetTester tester, String name) =>
        tester.getCenter(find.byKey(ValueKey('remote_file_row_$name')));

    Future<TestGesture> dragOutOf(
      WidgetTester tester,
      String name, {
      PointerDeviceKind kind = PointerDeviceKind.mouse,
    }) async {
      final from = row(tester, name);
      final gesture = await tester.startGesture(from, kind: kind);
      await tester.pump();
      final outside = Offset(-40, from.dy);
      for (var i = 1; i <= 10; i++) {
        await gesture.moveTo(Offset.lerp(from, outside, i / 10)!);
        await tester.pump();
      }
      return gesture;
    }

    testWidgets('leaving the window starts one OS drag; back inside, the '
        'in-window drag goes on', (tester) async {
      final model = await pump(tester);
      try {
        final gesture = await dragOutOf(tester, 'a.txt');
        expect(dragOut.requests, hasLength(1));
        final items = dragOut.requests.single.items;
        expect(items.map((item) => (item.name, item.directory)), [
          ('a.txt', false),
        ]);
        await gesture.moveTo(const Offset(-80, 100));
        await tester.pump();
        expect(dragOut.requests, hasLength(1), reason: 'one at a time');

        dragOut.running!.complete(NativeFileDragResult.reentered);
        await tester.pump();
        final to = row(tester, 'dir');
        for (var i = 1; i <= 5; i++) {
          await gesture.moveTo(Offset.lerp(const Offset(-80, 100), to, i / 5)!);
          await tester.pump();
        }
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Move item'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(dragOut.requests, hasLength(1));
        expect(downloads.started, isEmpty);
      } finally {
        await finish(tester, model);
      }
    });

    testWidgets('the receiver asking downloads into the drag folder, with '
        'progress in the activity bar', (tester) async {
      final model = await pump(tester);
      try {
        final gesture = await dragOutOf(tester, 'dir');
        expect(dragOut.requests.single.items.single.directory, isTrue);
        final release = downloads.hold = Completer<void>();
        final target = _Target();
        final produced = dragOut.requests.single.produce(target);
        await tester.pump();
        await tester.pump();
        expect(find.text('Downloading "dir"…'), findsOneWidget);
        release.complete();
        expect(await settle(tester, produced), isTrue);
        expect(target.files, {'dir/b.txt': 'BB', 'dir/sub/c.txt': 'CCC'});

        dragOut.running!.complete(NativeFileDragResult.dropped);
        await gesture.moveTo(const Offset(-100000, -100000));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Move item'), findsNothing);
        expect(find.textContaining('Downloading'), findsNothing);
      } finally {
        await finish(tester, model);
      }
    });

    testWidgets('a failed download is a notice; an abandoned one is quiet', (
      tester,
    ) async {
      final model = await pump(tester);
      try {
        var gesture = await dragOutOf(tester, 'a.txt');
        downloads.error = const RemoteFileOperationException(
          RemoteFileOperationError.sourceChanged,
        );
        expect(
          await settle(tester, dragOut.requests.last.produce(_Target())),
          isFalse,
        );
        expect(
          find.textContaining("\"a.txt\" couldn't be copied out of the window"),
          findsOneWidget,
        );
        dragOut.running!.complete(NativeFileDragResult.dropped);
        await gesture.up();
        await tester.pump(const Duration(seconds: 10));
        await tester.pumpAndSettle();

        downloads.error = null;
        gesture = await dragOutOf(tester, 'a.txt');
        expect(dragOut.requests, hasLength(2));
        final request = dragOut.requests.last;
        downloads.hold = Completer<void>();
        final target = _Target();
        final produced = request.produce(target);
        await tester.pump();
        await tester.pump();
        expect(find.text('Downloading "a.txt"…'), findsOneWidget);
        request.abandon!();
        expect(await settle(tester, produced), isFalse);
        expect(target.files, isEmpty);
        expect(find.textContaining("couldn't be copied"), findsNothing);
        dragOut.running!.complete(NativeFileDragResult.cancelled);
        await gesture.up();
        await tester.pumpAndSettle();
      } finally {
        await finish(tester, model);
      }
    });

    testWidgets('a drag starts from an unselected or a selected row', (
      tester,
    ) async {
      final model = await pump(tester);
      try {
        expect(model.selected, isNull);
        var gesture = await dragOutOf(tester, 'a.txt');
        expect(model.selected?.filename, 'a.txt', reason: 'press selects');
        expect(dragOut.requests, hasLength(1));
        dragOut.running!.complete(NativeFileDragResult.cancelled);
        await gesture.moveTo(const Offset(-100000, -100000));
        await gesture.up();
        await tester.pumpAndSettle();

        // Selected by a click first, then dragged out.
        await tester.tap(find.byKey(const ValueKey('remote_file_row_dir')));
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
        expect(model.selected?.filename, 'dir');
        expect(model.path, '/srv', reason: 'a single click only selects');
        gesture = await dragOutOf(tester, 'dir');
        expect(dragOut.requests, hasLength(2));
        expect(dragOut.requests.last.items.single.name, 'dir');
        dragOut.running!.complete(NativeFileDragResult.cancelled);
        await gesture.moveTo(const Offset(-100000, -100000));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Move item'), findsNothing);
      } finally {
        await finish(tester, model);
      }
    });

    testWidgets('a folder that springs open mid-drag does not stop the drag '
        'leaving the window', (tester) async {
      final model = await pump(tester);
      try {
        final from = row(tester, 'a.txt');
        final gesture = await tester.startGesture(
          from,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        final over = row(tester, 'dir');
        for (var i = 1; i <= 5; i++) {
          await gesture.moveTo(Offset.lerp(from, over, i / 5)!);
          await tester.pump();
        }
        // Held over the folder: it opens and replaces the dragged row.
        await tester.pump(const Duration(milliseconds: 1100));
        for (var i = 0; i < 5; i++) {
          await tester.pump();
        }
        expect(model.path, '/srv/dir');
        expect(find.byKey(const ValueKey('remote_file_row_a.txt')), findsNothing);
        expect(dragOut.requests, isEmpty);

        final outside = Offset(-40, over.dy);
        for (var i = 1; i <= 5; i++) {
          await gesture.moveTo(Offset.lerp(over, outside, i / 5)!);
          await tester.pump();
        }
        expect(dragOut.requests, hasLength(1));
        final request = dragOut.requests.single;
        expect(request.items.single.name, 'a.txt');
        final target = _Target();
        expect(await settle(tester, request.produce(target)), isTrue);
        expect(downloads.started, ['/srv/a.txt']);
        expect(target.files, {'a.txt': 'A'});

        dragOut.running!.complete(NativeFileDragResult.dropped);
        await gesture.moveTo(const Offset(-100000, -100000));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Move item'), findsNothing);
        expect(model.path, '/srv/dir');
      } finally {
        await finish(tester, model);
      }
    });

    testWidgets('touch, links and unsupported systems stay in the window', (
      tester,
    ) async {
      fs.addLink('/srv/link', '/srv/a.txt');
      final model = await pump(tester);
      try {
        var gesture = await dragOutOf(
          tester,
          'a.txt',
          kind: PointerDeviceKind.touch,
        );
        await gesture.up();
        await tester.pumpAndSettle();
        gesture = await dragOutOf(tester, 'link');
        await gesture.up();
        await tester.pumpAndSettle();
        dragOut.isSupported = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            home: Scaffold(body: RemoteFileWorkspace(controller: model)),
          ),
        );
        gesture = await dragOutOf(tester, 'a.txt');
        await gesture.up();
        await tester.pumpAndSettle();
        expect(dragOut.requests, isEmpty);
      } finally {
        await finish(tester, model);
      }
    });
  });
}
