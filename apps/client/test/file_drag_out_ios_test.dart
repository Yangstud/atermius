import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/platform/native_file_drag_arming.dart';
import 'package:aterm_client/sftp/remote_file_operations.dart';
import 'package:aterm_client/ssh/file_workspace_controller.dart';
import 'package:aterm_client/ssh/local_profile_sftp_controller.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/file_drag_out.dart';
import 'package:aterm_client/ui/file_drag_out_ios.dart';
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

/// UIKit's side, faked: records the armed rows; the test reports lift,
/// drag and end the way the runner does.
class _FakeArming implements NativeFileDragArming {
  final armed = <_Armed>[];
  int holders = 0;

  @override
  bool get isSupported => true;

  @override
  void retain() => holders++;

  @override
  void release() => holders--;

  @override
  NativeFileDragArmed? arm(
    Rect rect,
    NativeFileDragRequest request,
    NativeFileDragArmingEvents events,
  ) {
    final row = _Armed(armed.length + 1, rect, request, events);
    armed.add(row);
    return row;
  }
}

class _Armed implements NativeFileDragArmed {
  _Armed(this.id, this.rect, this.request, this.events);

  @override
  final int id;
  final Rect rect;
  final NativeFileDragRequest request;
  final NativeFileDragArmingEvents events;
  bool disarmed = false;

  @override
  void disarm() => disarmed = true;

  void lift() => events.lifted!();
  void begin() => events.began!();
  void end({required bool dropped, required bool began}) => events.ended!(
    dropped ? NativeFileDragResult.dropped : NativeFileDragResult.cancelled,
    began: began,
  );
}

void main() {
  late MemoryRemoteFs fs;
  late _FakeArming arming;

  FileWorkspaceController controller() => FileWorkspaceController(
    connection: SshConnection(client: _Client(), session: _Session()),
    protocol: SshTransferProtocol.sftp,
    initialPath: '/srv',
    transportFactory: (_) async => _Transport(fs),
  );

  setUp(() {
    fs = MemoryRemoteFs()
      ..addDirectory('/srv')
      ..addDirectory('/srv/dir')
      ..addFile('/srv/a.txt', 'A')
      ..addLink('/srv/link', '/srv/a.txt');
    arming = _FakeArming();
    NativeFileDragArming.debugInstance = arming;
  });

  tearDown(() => NativeFileDragArming.debugInstance = null);

  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

  group('IosFileDragOutHold', () {
    late FileWorkspaceController files;
    late List<String> log;

    Future<void> pumpRow(
      WidgetTester tester, {
      bool canLeave = true,
      bool enabled = true,
    }) async {
      files = controller();
      await tester.runAsync(files.refresh);
      final entry = files.entries.firstWhere((e) => e.filename == 'a.txt');
      log = [];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: const EdgeInsets.only(top: 100),
                child: SizedBox(
                  width: 300,
                  height: 40,
                  child: IosFileDragOutHold(
                    outgoing: canLeave
                        ? FileDragOutEntries(files, '/srv', [entry])
                        : null,
                    onHold: () => log.add('hold'),
                    onMenu: enabled
                        ? (position) => log.add(
                            'menu ${position.dx.round()},${position.dy.round()}',
                          )
                        : null,
                    child: GestureDetector(
                      onTap: () => log.add('tap'),
                      child: const ColoredBox(color: Colors.white),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    const touch = Offset(20, 110);

    testWidgets('a touch arms the row where it is on screen', variant: ios, (
      tester,
    ) async {
      await pumpRow(tester);
      expect(arming.holders, 1);
      await tester.tapAt(touch);
      await tester.pump(kDoubleTapTimeout);
      expect(arming.armed, hasLength(1));
      final row = arming.armed.single;
      expect(row.rect, const Rect.fromLTWH(0, 100, 300, 40));
      expect(row.request.items.single.name, 'a.txt');
      expect(row.request.items.single.directory, isFalse);
      expect(row.disarmed, isTrue, reason: 'released without a lift');
      expect(log, ['tap'], reason: 'a tap stays a tap');
      await tester.pumpWidget(const SizedBox());
      expect(arming.holders, 0);
    });

    testWidgets(
      'hold and release without UIKit lifting opens the menu at '
      'the release',
      variant: ios,
      (tester) async {
        await pumpRow(tester);
        final gesture = await tester.startGesture(touch);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        expect(log, ['hold'], reason: 'no menu while the finger is down');
        await gesture.up();
        await tester.pump();
        expect(log, ['hold', 'menu 20,110']);
      },
    );

    testWidgets(
      'UIKit takes the touch for the lift: the menu opens when the '
      'lift ends without a drag',
      variant: ios,
      (tester) async {
        await pumpRow(tester);
        final gesture = await tester.startGesture(touch);
        await tester.pump(const Duration(milliseconds: 300));
        final row = arming.armed.single;
        row.lift();
        await gesture.cancel(); // UIKit cancels Flutter's touch
        await tester.pump(kLongPressTimeout);
        expect(log, ['hold']);
        row.end(dropped: false, began: false);
        await tester.pump();
        expect(log, ['hold', 'menu 20,110']);
        row.end(dropped: false, began: false);
        expect(log, ['hold', 'menu 20,110'], reason: 'once');
      },
    );

    testWidgets(
      'lift seen after Flutter\'s long-press: one menu at release',
      variant: ios,
      (tester) async {
        await pumpRow(tester);
        final gesture = await tester.startGesture(touch);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        final row = arming.armed.single;
        row.lift();
        await gesture.up(); // UIKit left the touch to Flutter
        await tester.pump();
        row.end(dropped: false, began: false);
        await tester.pump();
        expect(log, ['hold', 'menu 20,110']);
      },
    );

    testWidgets(
      'a drag never opens the menu and ends Flutter\'s gestures',
      variant: ios,
      (tester) async {
        await pumpRow(tester);
        final gesture = await tester.startGesture(touch);
        await tester.pump(const Duration(milliseconds: 300));
        final row = arming.armed.single;
        row.lift();
        row.begin();
        await tester.pump(); // Flutter cancels the pointer itself
        await tester.pump(kLongPressTimeout);
        await gesture.up();
        await tester.pump();
        row.end(dropped: true, began: true);
        await tester.pump(kDoubleTapTimeout);
        expect(log, ['hold']);
        expect(row.disarmed, isFalse, reason: 'the lifted drag is UIKit\'s');
      },
    );

    testWidgets(
      'the order UIKit uses in the simulator (lift ~330 ms, touch cancelled, '
      'drag, drop): no menu',
      variant: ios,
      (tester) async {
        await pumpRow(tester);
        final gesture = await tester.startGesture(touch);
        await tester.pump(const Duration(milliseconds: 330));
        final row = arming.armed.single;
        row.lift();
        await gesture.cancel();
        await tester.pump(const Duration(milliseconds: 700));
        row.begin();
        await tester.pump(const Duration(milliseconds: 700));
        row.end(dropped: true, began: true);
        await tester.pump(kDoubleTapTimeout);
        expect(log, ['hold']);
        expect(row.disarmed, isFalse);
      },
    );

    testWidgets(
      'released right after the lift (before the long-press): a tap '
      'for Flutter, no menu',
      variant: ios,
      (tester) async {
        await pumpRow(tester);
        final gesture = await tester.startGesture(touch);
        await tester.pump(const Duration(milliseconds: 200));
        final row = arming.armed.single;
        row.lift();
        await gesture.up();
        await tester.pump();
        row.end(dropped: false, began: false);
        await tester.pump(kDoubleTapTimeout);
        expect(log, ['hold', 'tap']);
      },
    );

    testWidgets(
      'rows that cannot leave open the menu at the hold as before',
      variant: ios,
      (tester) async {
        await pumpRow(tester, canLeave: false);
        final gesture = await tester.startGesture(touch);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        expect(log, ['menu 20,110']);
        await gesture.up();
        await tester.pump();
        expect(log, ['menu 20,110']);
        expect(arming.armed, isEmpty);
      },
    );

    testWidgets('a disabled row arms nothing and has no hold', variant: ios, (
      tester,
    ) async {
      await pumpRow(tester, enabled: false);
      final gesture = await tester.startGesture(touch);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await gesture.up();
      await tester.pump();
      expect(arming.armed, isEmpty);
      expect(log, ['tap'], reason: 'no hold and no menu, the tap only');
    });

    testWidgets(
      'not iOS: the hold opens the menu at once, nothing armed',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        await pumpRow(tester);
        expect(arming.holders, 0);
        final gesture = await tester.startGesture(touch);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        expect(log, ['menu 20,110']);
        await gesture.up();
        expect(arming.armed, isEmpty);
      },
    );
  });

  testWidgets(
    'iOS file list: rows arm for drags out, links do not, and a '
    'hold opens the entry menu on release',
    variant: ios,
    (tester) async {
      final files = controller();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(body: RemoteFileWorkspace(controller: files)),
        ),
      );
      await tester.pumpAndSettle();
      expect(arming.holders, greaterThan(0));

      final fileRow = find.byKey(const ValueKey('remote_file_row_a.txt'));
      final linkRow = find.byKey(const ValueKey('remote_file_row_link'));
      final dirRow = find.byKey(const ValueKey('remote_file_row_dir'));

      // Touches that something else takes (a scroll) end in a cancel.
      final linkTouch = await tester.startGesture(tester.getCenter(linkRow));
      await linkTouch.cancel();
      await tester.pump();
      expect(arming.armed, isEmpty, reason: 'links stay in the app');

      final dirTouch = await tester.startGesture(tester.getCenter(dirRow));
      await dirTouch.cancel();
      await tester.pump();
      expect(arming.armed.single.request.items.single.directory, isTrue);
      expect(arming.armed.single.disarmed, isTrue);

      final gesture = await tester.startGesture(tester.getCenter(fileRow));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      expect(find.text('Rename'), findsNothing, reason: 'no menu while held');
      final row = arming.armed.last;
      expect(row.request.items.single.name, 'a.txt');
      expect(
        row.rect.contains(tester.getCenter(fileRow)),
        isTrue,
        reason: 'the armed rect is the row on screen',
      );
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Rename'), findsOneWidget);
      expect(files.selected?.filename, 'a.txt');
      files.dispose();
    },
  );
}
