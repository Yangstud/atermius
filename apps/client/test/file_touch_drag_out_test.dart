import 'dart:async';

import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/sftp/remote_file_operations.dart';
import 'package:aterm_client/ssh/file_workspace_controller.dart';
import 'package:aterm_client/ssh/local_profile_sftp_controller.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/file_drag_out.dart';
import 'package:aterm_client/ui/file_touch_drag_out.dart';
import 'package:aterm_client/ui/remote_file_workspace.dart';
import 'package:dartssh2/dartssh2.dart';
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
  Future<void> close() async {}
}

/// The system drag: records what was handed to it and stays "running"
/// until the test ends it.
class _FakeDragOut implements NativeFileDragOut {
  bool supported = true;
  final requests = <NativeFileDragRequest>[];
  Completer<NativeFileDragResult> running = Completer();

  @override
  bool get isSupported => supported;

  @override
  Future<NativeFileDragResult> start(NativeFileDragRequest request) {
    requests.add(request);
    return running.future;
  }
}

SftpName _entry(String name, {SftpFileType type = SftpFileType.regularFile}) =>
    SftpName(
      filename: name,
      longname: name,
      attr: SftpFileAttrs(
        size: 5,
        mode: SftpFileMode.value(
          (type == SftpFileType.directory
                  ? 0x4000
                  : type == SftpFileType.symbolicLink
                  ? 0xA000
                  : 0x8000) |
              0x1a4,
        ),
      ),
    );

void main() {
  late _FakeDragOut dragOut;
  late MemoryRemoteFs fs;

  FileWorkspaceController controller() => FileWorkspaceController(
    connection: SshConnection(client: _Client(), session: _Session()),
    protocol: SshTransferProtocol.sftp,
    initialPath: '/srv',
    transportFactory: (_) async => _Transport(fs),
  );

  setUp(() {
    dragOut = _FakeDragOut();
    NativeFileDragOut.debugInstance = dragOut;
    fs = MemoryRemoteFs()
      ..addDirectory('/srv')
      ..addDirectory('/srv/dir')
      ..addFile('/srv/a.txt', 'hello');
  });

  tearDown(() {
    NativeFileDragOut.debugInstance = null;
  });

  group('FileLongPressDragOut', () {
    late FileWorkspaceController files;
    late List<Offset> menus;
    late int holds;
    late int taps;

    setUp(() {
      files = controller();
      menus = [];
      holds = 0;
      taps = 0;
    });

    tearDown(() async {
      if (!dragOut.running.isCompleted) {
        dragOut.running.complete(NativeFileDragResult.cancelled);
      }
      await files.close();
      files.dispose();
    });

    Future<void> pump(
      WidgetTester tester, {
      SftpName? entry,
      bool enabled = true,
    }) async {
      final item = entry ?? _entry('a.txt');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: FileLongPressDragOut(
                outgoing: FileDragOutEntries(files, '/srv', [item]),
                onHold: () => holds++,
                onMenu: enabled ? menus.add : null,
                child: InkWell(
                  onTap: () => taps++,
                  child: const SizedBox(
                    key: ValueKey('row'),
                    width: 300,
                    height: 40,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    Offset rowCenter(WidgetTester tester) =>
        tester.getCenter(find.byKey(const ValueKey('row')));

    testWidgets('hold and release opens the menu where the row was held', (
      tester,
    ) async {
      await pump(tester);
      final at = rowCenter(tester);
      final gesture = await tester.startGesture(at);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      expect(holds, 1, reason: 'the hold is recognized while the finger rests');
      expect(menus, isEmpty, reason: 'no menu under a possible drag');
      await gesture.moveBy(const Offset(4, 3)); // a little finger jitter
      await gesture.up();
      await tester.pump();
      expect(menus, [at]);
      expect(dragOut.requests, isEmpty);
      expect(taps, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('hold then move hands the row to the system drag and never '
        'opens the menu', (tester) async {
      await pump(tester);
      final gesture = await tester.startGesture(rowCenter(tester));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(30, 0));
      await tester.pump();
      expect(dragOut.requests, hasLength(1));
      final request = dragOut.requests.single;
      expect(request.items.single.name, 'a.txt');
      expect(request.items.single.directory, isFalse);
      expect(request.items.single.size, 5);
      // Moving on (until the system takes the pointer) starts nothing else.
      await gesture.moveBy(const Offset(200, 40));
      await tester.pump();
      expect(dragOut.requests, hasLength(1));
      // Android cancels the app's pointer once its drag runs.
      await gesture.cancel();
      await tester.pump();
      expect(menus, isEmpty);
      dragOut.running.complete(NativeFileDragResult.dropped);
      await tester.pump();
      expect(menus, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('a drag that ends with the finger up opens no menu', (
      tester,
    ) async {
      await pump(tester);
      final gesture = await tester.startGesture(rowCenter(tester));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(0, 40));
      await gesture.up();
      await tester.pump();
      expect(dragOut.requests, hasLength(1));
      expect(menus, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets(
      'a second hold while the system drag runs only opens the menu',
      (tester) async {
        await pump(tester);
        var gesture = await tester.startGesture(rowCenter(tester));
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await gesture.moveBy(const Offset(40, 0));
        await gesture.cancel();
        await tester.pump();
        expect(dragOut.requests, hasLength(1));

        gesture = await tester.startGesture(rowCenter(tester));
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        expect(menus, hasLength(1), reason: 'nothing can leave: menu at once');
        await gesture.moveBy(const Offset(40, 0));
        await gesture.up();
        await tester.pump();
        expect(dragOut.requests, hasLength(1));
        expect(menus, hasLength(1));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets('where nothing can leave the menu opens at once', (
      tester,
    ) async {
      dragOut.supported = false;
      await pump(tester);
      final gesture = await tester.startGesture(rowCenter(tester));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      expect(menus, hasLength(1));
      expect(holds, 0);
      await gesture.moveBy(const Offset(60, 0));
      await gesture.up();
      await tester.pump();
      expect(menus, hasLength(1));
      expect(dragOut.requests, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('links stay in the app', (tester) async {
      await pump(
        tester,
        entry: _entry('link', type: SftpFileType.symbolicLink),
      );
      final gesture = await tester.startGesture(rowCenter(tester));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      expect(menus, hasLength(1));
      await gesture.moveBy(const Offset(60, 0));
      await gesture.up();
      await tester.pump();
      expect(dragOut.requests, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('desktop platforms keep the immediate menu (their rows drag '
        'with the mouse)', (tester) async {
      await pump(tester);
      final gesture = await tester.startGesture(rowCenter(tester));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      expect(menus, hasLength(1));
      await gesture.moveBy(const Offset(60, 0));
      await gesture.up();
      await tester.pump();
      expect(dragOut.requests, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('a disabled row ignores the hold; taps still reach the row', (
      tester,
    ) async {
      await pump(tester, enabled: false);
      final gesture = await tester.startGesture(rowCenter(tester));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(60, 0));
      await gesture.up();
      await tester.pump();
      expect(menus, isEmpty);
      expect(holds, 0);
      expect(dragOut.requests, isEmpty);

      await pump(tester);
      await tester.tap(find.byKey(const ValueKey('row')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(taps, 1);
      expect(menus, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  testWidgets('a file row of the workspace: hold and move drags it out, hold '
      'and release opens its menu', (tester) async {
    final files = controller();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(body: RemoteFileWorkspace(controller: files)),
      ),
    );
    await tester.pumpAndSettle();
    final row = find.text('a.txt');
    expect(row, findsOneWidget);

    var gesture = await tester.startGesture(tester.getCenter(row));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveBy(const Offset(0, 60));
    await tester.pump();
    await gesture.cancel();
    await tester.pumpAndSettle();
    expect(dragOut.requests.single.items.single.name, 'a.txt');
    expect(find.byKey(const ValueKey('file_menu_rename')), findsNothing);
    dragOut.running.complete(NativeFileDragResult.cancelled);
    await tester.pumpAndSettle();

    gesture = await tester.startGesture(tester.getCenter(row));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('file_menu_rename')), findsOneWidget);
    expect(dragOut.requests, hasLength(1));

    await tester.pumpWidget(const SizedBox.shrink());
    await files.close();
    files.dispose();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
