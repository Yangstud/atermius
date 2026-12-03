import 'dart:async';
import 'dart:io';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:aterm_client/platform/file_drop_region.dart';
import 'package:aterm_client/sftp/external_edit_policy.dart';
import 'package:aterm_client/sftp/remote_file_operations.dart';
import 'package:aterm_client/sftp/sftp_text_editor_service.dart';
import 'package:aterm_client/ssh/file_workspace_controller.dart';
import 'package:aterm_client/ssh/local_profile_sftp_controller.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/ui/app_notice.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/remote_file_workspace.dart';
import 'package:aterm_client/ui/sftp_text_editor_dialog.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/external_edit_fakes.dart';
import 'support/memory_remote_fs.dart';

class _Client extends Fake implements SSHClient {}

class _Session extends Fake implements SSHSession {}

class _Transport extends Fake
    implements LocalProfileSftpTransport, RemoteFileSystemOperations {
  _Transport(this.fs, this.bytes);
  final MemoryRemoteFs fs;
  final MemorySftpBytesFs bytes;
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
  Future<SftpTextEditorService> textEditor({required String sessionId}) async =>
      SftpTextEditorService(filesystem: bytes, sessionId: sessionId);
  @override
  Future<void> close() async {}
}

void main() {
  late MemoryRemoteFs fs;
  late MemorySftpBytesFs bytes;
  late List<String> uploads;

  setUp(() {
    uploads = [];
    fs = MemoryRemoteFs()
      ..addDirectory('/srv')
      ..addDirectory('/srv/dir')
      ..addDirectory('/srv/logs')
      ..addFile('/srv/a.txt', 'A')
      ..addFile('/srv/Readme.MD', 'R')
      ..addFile('/srv/c.bin', 'C');
    bytes = MemorySftpBytesFs()
      ..files['/srv/a.txt'] = Uint8List.fromList('A'.codeUnits);
  });

  FileWorkspaceController controller({
    ExternalEditPlatformKind kind = ExternalEditPlatformKind.linux,
    MemoryExternalEditPlatform? platform,
  }) => FileWorkspaceController(
    connection: SshConnection(client: _Client(), session: _Session()),
    protocol: SshTransferProtocol.sftp,
    initialPath: '/srv',
    transportFactory: (_) async => _Transport(fs, bytes),
    externalEditPlatform: platform ?? MemoryExternalEditPlatform(kind: kind),
    externalEditFileSystem: () async => bytes,
    uploader:
        ({
          required remotePath,
          required source,
          required size,
          required cancellation,
          required onProgress,
        }) async {
          await source.drain<void>();
          uploads.add(remotePath);
          fs.addFile(remotePath, 'uploaded');
        },
  );

  Future<void> pumpWorkspace(
    WidgetTester tester,
    FileWorkspaceController model, {
    Size size = const Size(1200, 700),
  }) async {
    await tester.binding.setSurfaceSize(size);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(body: RemoteFileWorkspace(controller: model)),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tearDownWorkspace(
    WidgetTester tester,
    FileWorkspaceController model,
  ) async {
    await tester.pumpWidget(const SizedBox());
    await model.close();
    debugDefaultTargetPlatformOverride = null;
    await tester.binding.setSurfaceSize(null);
  }

  Finder row(String name) => find.byKey(ValueKey('remote_file_row_$name'));

  List<String> shownRows(WidgetTester tester) => [
    for (final name in ['dir', 'logs', 'a.txt', 'Readme.MD', 'c.bin'])
      if (row(name).evaluate().isNotEmpty) name,
  ];

  Color? rowColor(WidgetTester tester, String name) => tester
      .widget<Material>(
        find.descendant(of: row(name), matching: find.byType(Material)).first,
      )
      .color;

  Finder searchInput() =>
      find.byKey(const ValueKey('remote_file_search_input'));

  group('search', () {
    testWidgets('filters the folder by name as you type and closes on Escape', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final model = controller();
      try {
        await pumpWorkspace(tester, model);
        expect(searchInput(), findsNothing);
        await tester.tap(find.byTooltip('Search this folder'));
        await tester.pumpAndSettle();
        expect(searchInput(), findsOneWidget);
        expect(
          tester.widget<TextField>(searchInput()).focusNode!.hasFocus,
          isTrue,
        );
        // Case-insensitive substring of the name.
        await tester.enterText(searchInput(), 'READ');
        await tester.pump();
        expect(shownRows(tester), ['Readme.MD']);
        await tester.enterText(searchInput(), 'i');
        await tester.pump();
        expect(shownRows(tester), ['dir', 'c.bin']);
        expect(find.text('No matching items'), findsNothing);

        // Down continues in the filtered listing; keyboard selection only
        // walks the rows that are shown.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(model.selected?.filename, 'dir');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(model.selected?.filename, 'c.bin');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(model.selected?.filename, 'c.bin');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(model.selected?.filename, 'dir');

        // A hidden row never stays selected.
        await tester.tap(searchInput());
        await tester.enterText(searchInput(), 'zzz');
        await tester.pump();
        expect(shownRows(tester), isEmpty);
        expect(find.text('No matching items'), findsOneWidget);
        expect(model.selected, isNull);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(searchInput(), findsNothing);
        expect(find.text('No matching items'), findsNothing);
        expect(shownRows(tester), [
          'dir',
          'logs',
          'a.txt',
          'Readme.MD',
          'c.bin',
        ]);
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });

    testWidgets('Ctrl+F opens it, the close button clears it, and another '
        'folder starts unfiltered', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final model = controller();
      try {
        await pumpWorkspace(tester, model);
        await tester.tap(row('a.txt'));
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(searchInput(), findsOneWidget);
        await tester.enterText(searchInput(), 'txt');
        await tester.pump();
        expect(shownRows(tester), ['a.txt']);
        await tester.tap(find.byTooltip('Close search'));
        await tester.pumpAndSettle();
        expect(searchInput(), findsNothing);
        expect(shownRows(tester), hasLength(5));

        // Filter, then open a folder it let through: the new folder is
        // shown whole and the field is gone.
        await tester.tap(find.byTooltip('Search this folder'));
        await tester.pumpAndSettle();
        await tester.enterText(searchInput(), 'di');
        await tester.pump();
        expect(shownRows(tester), ['dir']);
        fs.addFile('/srv/dir/inner.txt', 'I');
        await tester.tap(row('dir'));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(row('dir'));
        await tester.pumpAndSettle();
        expect(model.path, '/srv/dir');
        expect(searchInput(), findsNothing);
        expect(row('inner.txt'), findsOneWidget);
        await tester.tap(find.byTooltip('Search this folder'));
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(searchInput()).controller!.text, '');
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });

    for (final width in [360.0, 700.0, 1400.0]) {
      testWidgets('the open field shares the toolbar at $width px', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final model = controller();
        try {
          await pumpWorkspace(tester, model, size: Size(width, 600));
          await tester.tap(find.byTooltip('Search this folder'));
          await tester.pumpAndSettle();
          final field = tester.getRect(searchInput());
          final more = tester.getRect(find.byTooltip('File actions'));
          final up = tester.getRect(find.byTooltip('Parent folder'));
          expect(field.height, 36);
          expect(more.right, width - 2);
          expect(field.right, lessThanOrEqualTo(more.left));
          final path = find.byKey(const ValueKey('remote_file_path_control'));
          if (width < 560) {
            // Narrow: the field takes the path's place.
            expect(path, findsNothing);
            expect(field.left, up.right + 4);
          } else {
            expect(path, findsOneWidget);
            expect(field.width, 260);
            expect(tester.getRect(path).right + 4, field.left);
          }
          expect(tester.takeException(), isNull);
        } finally {
          await tearDownWorkspace(tester, model);
        }
      });
    }
  });

  group('click and tap', () {
    for (final (platform, kind, editKind) in const [
      (
        TargetPlatform.windows,
        PointerDeviceKind.mouse,
        ExternalEditPlatformKind.windows,
      ),
      (
        TargetPlatform.linux,
        PointerDeviceKind.mouse,
        ExternalEditPlatformKind.linux,
      ),
      (
        TargetPlatform.macOS,
        PointerDeviceKind.mouse,
        ExternalEditPlatformKind.macos,
      ),
      (
        TargetPlatform.android,
        PointerDeviceKind.touch,
        ExternalEditPlatformKind.android,
      ),
      (
        TargetPlatform.iOS,
        PointerDeviceKind.touch,
        ExternalEditPlatformKind.ios,
      ),
    ]) {
      testWidgets('$platform ${kind.name}: one selects at once, two open', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = platform;
        final edits = MemoryExternalEditPlatform(kind: editKind);
        final model = controller(platform: edits);
        try {
          await pumpWorkspace(tester, model, size: const Size(800, 600));
          final dir = tester.getCenter(row('dir'));
          // Selected in the same frame, without waiting for a double tap.
          await tester.tapAt(dir, kind: kind);
          await tester.pump();
          expect(model.selected?.filename, 'dir');
          expect(
            rowColor(tester, 'dir'),
            buildAppTheme().colorScheme.primary.withValues(alpha: .10),
          );
          await tester.pump(const Duration(milliseconds: 500));
          expect(model.path, '/srv', reason: 'a single tap never opens');

          // Two taps further apart than the double-tap timeout stay a
          // selection.
          await tester.tapAt(dir, kind: kind);
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tapAt(dir, kind: kind);
          await tester.pumpAndSettle();
          expect(model.path, '/srv');

          await tester.pump(const Duration(milliseconds: 400));
          await tester.tapAt(dir, kind: kind);
          await tester.pump(const Duration(milliseconds: 120));
          await tester.tapAt(dir, kind: kind);
          await tester.pumpAndSettle();
          expect(model.path, '/srv/dir');

          await model.navigate('/srv');
          await tester.pumpAndSettle();
          final file = tester.getCenter(row('a.txt'));
          await tester.tapAt(file, kind: kind);
          await tester.pump(const Duration(milliseconds: 500));
          expect(model.selected?.filename, 'a.txt');
          expect(edits.launches, isEmpty);
          await tester.tapAt(file, kind: kind);
          await tester.pump(const Duration(milliseconds: 80));
          await tester.tapAt(file, kind: kind);
          await tester.pumpAndSettle();
          expect(edits.launches, hasLength(1));
          expect(model.path, '/srv');
          expect(tester.takeException(), isNull);
        } finally {
          await tearDownWorkspace(tester, model);
        }
      });
    }

    testWidgets('without an external app (the browser) text opens in the '
        'editor and other files are offered for download', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final model = controller(kind: ExternalEditPlatformKind.unsupported);
      try {
        await pumpWorkspace(tester, model);
        Future<void> doubleClick(String name) async {
          final at = tester.getCenter(row(name));
          await tester.tapAt(at, kind: PointerDeviceKind.mouse);
          await tester.pump(const Duration(milliseconds: 60));
          await tester.tapAt(at, kind: PointerDeviceKind.mouse);
          await tester.pumpAndSettle();
        }

        await doubleClick('a.txt');
        expect(find.byType(SftpTextEditorDialog), findsOneWidget);
        await tester.tap(
          find.descendant(
            of: find.byType(SftpTextEditorDialog),
            matching: find.byType(TextButton),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SftpTextEditorDialog), findsNothing);

        await doubleClick('c.bin');
        expect(find.byType(SftpTextEditorDialog), findsNothing);
        expect(
          find.byType(SegmentedButton<SshTransferProtocol>),
          findsOneWidget,
          reason: 'the download dialog',
        );
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is TextField &&
                  widget.controller?.text == '/srv/c.bin',
            ),
          ),
          findsOneWidget,
        );
        await tester.tap(find.widgetWithText(TextButton, 'Close'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });

    for (final (platform, editKind) in const [
      (TargetPlatform.windows, ExternalEditPlatformKind.windows),
      (TargetPlatform.android, ExternalEditPlatformKind.android),
      (TargetPlatform.iOS, ExternalEditPlatformKind.ios),
    ]) {
      testWidgets('$platform: a screen reader opens a row by activating it', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = platform;
        final semantics = tester.ensureSemantics();
        final edits = MemoryExternalEditPlatform(kind: editKind);
        final model = controller(platform: edits);
        try {
          await pumpWorkspace(tester, model, size: const Size(800, 600));
          SemanticsFinder rowNode(String name) => find.semantics.byPredicate(
            (node) =>
                node.tooltip == name &&
                node.getSemanticsData().hasAction(SemanticsAction.tap),
          );
          expect(rowNode('a.txt'), findsOne);
          await tester.tapAt(
            tester.getCenter(row('a.txt')),
            kind: platform == TargetPlatform.windows
                ? PointerDeviceKind.mouse
                : PointerDeviceKind.touch,
          );
          await tester.pump(const Duration(milliseconds: 500));
          expect(
            rowNode('a.txt').evaluate().single.flagsCollection.isSelected,
            Tristate.isTrue,
          );
          expect(
            rowNode('dir').evaluate().single.flagsCollection.isSelected,
            Tristate.isFalse,
          );

          // Their long-press opens the entry menu, whatever the row's hold
          // does with a finger on this platform.
          tester.semantics.longPress(rowNode('a.txt'));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('file_menu_open')), findsOneWidget);
          await tester.tapAt(const Offset(5, 5));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('file_menu_open')), findsNothing);

          // One activation opens, like a double click: files in their app,
          // folders in place.
          tester.semantics.tap(rowNode('a.txt'));
          await tester.pumpAndSettle();
          expect(edits.launches, hasLength(1));
          tester.semantics.tap(rowNode('dir'));
          await tester.pumpAndSettle();
          expect(model.path, '/srv/dir');
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
          await tearDownWorkspace(tester, model);
        }
      });
    }

    testWidgets('a row reached with Tab is selected, so Enter opens it', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final model = controller();
      try {
        await pumpWorkspace(tester, model);
        await tester.tap(row('a.txt'));
        await tester.pump(const Duration(milliseconds: 500));
        expect(model.selected?.filename, 'a.txt');
        // The row's own focus (not its ⋯ button's) sits in its InkWell.
        bool onLogs() {
          Element? inkWell;
          FocusManager.instance.primaryFocus?.context?.visitAncestorElements((
            element,
          ) {
            if (element.widget is! InkWell) return true;
            inkWell = element;
            return false;
          });
          return inkWell != null &&
              inkWell ==
                  find
                      .descendant(
                        of: row('logs'),
                        matching: find.byType(InkWell),
                      )
                      .evaluate()
                      .first;
        }

        for (var i = 0; i < 12 && !onLogs(); i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
        }
        expect(onLogs(), isTrue, reason: 'Tab reaches the row');
        expect(model.selected?.filename, 'logs');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(model.path, '/srv/logs');
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });

    testWidgets('the entry menu offers Open for files and folders', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final edits = MemoryExternalEditPlatform(
        kind: ExternalEditPlatformKind.android,
      );
      final model = controller(platform: edits);
      try {
        await pumpWorkspace(tester, model, size: const Size(390, 700));
        await tester.longPress(row('a.txt'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('file_menu_open')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('file_menu_openExternal')),
          findsNothing,
          reason: 'Open already opens the external app',
        );
        await tester.tap(find.byKey(const ValueKey('file_menu_open')));
        await tester.pumpAndSettle();
        expect(edits.launches, hasLength(1));

        await tester.longPress(row('dir'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('file_menu_open')));
        await tester.pumpAndSettle();
        expect(model.path, '/srv/dir');
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });
  });

  testWidgets('keyboard: arrows select, Enter opens, Backspace and Alt+Up '
      'go to the parent folder', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final model = controller();
    try {
      await pumpWorkspace(tester, model);
      await tester.tap(row('a.txt'));
      await tester.pump();
      Future<void> key(LogicalKeyboardKey key) async {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
      }

      await key(LogicalKeyboardKey.arrowUp);
      expect(model.selected?.filename, 'logs');
      await key(LogicalKeyboardKey.arrowUp);
      await key(LogicalKeyboardKey.arrowUp);
      expect(model.selected?.filename, 'dir');
      await key(LogicalKeyboardKey.end);
      expect(model.selected?.filename, 'c.bin');
      await key(LogicalKeyboardKey.home);
      expect(model.selected?.filename, 'dir');
      await key(LogicalKeyboardKey.arrowDown);
      expect(model.selected?.filename, 'logs');
      await key(LogicalKeyboardKey.enter);
      expect(model.path, '/srv/logs');
      await key(LogicalKeyboardKey.backspace);
      expect(model.path, '/srv');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pumpAndSettle();
      expect(model.path, '/');
      expect(tester.takeException(), isNull);
    } finally {
      await tearDownWorkspace(tester, model);
    }
  });

  testWidgets('keyboard selection scrolls the selected row into view', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    for (var i = 0; i < 40; i++) {
      fs.addFile('/srv/f${i.toString().padLeft(2, '0')}.txt', '$i');
    }
    final model = controller();
    try {
      await pumpWorkspace(tester, model, size: const Size(900, 400));
      await tester.tap(row('a.txt'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      expect(model.selected?.filename, 'f39.txt');
      expect(row('f39.txt'), findsOneWidget);
      final listing = tester.getRect(
        find.byKey(const ValueKey('remote_file_background')),
      );
      expect(
        tester.getRect(row('f39.txt')).bottom,
        lessThanOrEqualTo(listing.bottom),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(tester.getRect(row('dir')).top, greaterThanOrEqualTo(listing.top));
    } finally {
      await tearDownWorkspace(tester, model);
    }
  });

  group('drag and drop', () {
    /// Delivers a desktop_drop platform event. [real] runs it in the real
    /// async zone, which dropping actual local files needs (their IO runs
    /// outside the fake clock); timers it starts then also run in real time.
    Future<void> send(
      WidgetTester tester,
      String method,
      Object? arguments, {
      bool real = false,
    }) async {
      Future<void> deliver() => TestDefaultBinaryMessengerBinding
          .instance
          .defaultBinaryMessenger
          .handlePlatformMessage(
            'desktop_drop',
            const StandardMethodCodec().encodeMethodCall(
              MethodCall(method, arguments),
            ),
            (_) {},
          );
      if (real) {
        await tester.runAsync(deliver);
      } else {
        await deliver();
      }
    }

    Future<void> hover(
      WidgetTester tester,
      Offset at, {
      bool first = false,
      bool real = false,
    }) async {
      await send(tester, first ? 'entered' : 'updated', [
        at.dx,
        at.dy,
      ], real: real);
      await tester.pump();
    }

    /// The drop handler runs in the real async zone (the platform message
    /// is sent there), so its upload and the refresh after it only progress
    /// while real time passes.
    Future<void> waitForUpload(
      WidgetTester tester,
      FileWorkspaceController model,
      int count,
    ) async {
      for (var i = 0; i < 200; i++) {
        if (uploads.length >= count && !model.busy && !model.loading) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
    }

    Offset background(WidgetTester tester) =>
        tester.getBottomLeft(
          find.byKey(const ValueKey('remote_file_background')),
        ) +
        const Offset(60, -40);

    testWidgets('files from outside go to the folder under the pointer', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final model = controller();
      final directory = await tester.runAsync(
        () => Directory.systemTemp.createTemp('atermius-drop-target-'),
      );
      final one = File('${directory!.path}/one.txt');
      final two = File('${directory.path}/two.txt');
      final three = File('${directory.path}/three.txt');
      await tester.runAsync(() async {
        for (final file in [one, two, three]) {
          await file.writeAsString('local');
        }
      });
      final accent = buildAppTheme().colorScheme.primary.withValues(alpha: .18);
      final regionTint = find.byKey(const ValueKey('file_drop_highlight'));
      try {
        await pumpWorkspace(tester, model);
        // Over a folder row: that row is marked, not the whole listing.
        await hover(
          tester,
          tester.getCenter(row('dir')),
          first: true,
          real: true,
        );
        expect(rowColor(tester, 'dir'), accent);
        expect(regionTint, findsNothing);
        // Over the background: the listing is the target.
        await hover(tester, background(tester), real: true);
        expect(rowColor(tester, 'dir'), isNot(accent));
        expect(regionTint, findsOneWidget);
        // Back over the folder, and drop there.
        await hover(tester, tester.getCenter(row('logs')), real: true);
        expect(rowColor(tester, 'logs'), accent);
        await send(tester, 'performOperation', [one.path], real: true);
        await waitForUpload(tester, model, 1);
        expect(uploads, ['/srv/logs/one.txt']);
        expect(model.path, '/srv');
        expect(rowColor(tester, 'logs'), isNot(accent));
        expect(find.textContaining('Uploaded 1'), findsOneWidget);
        AppNotices.of(tester.element(find.byType(RemoteFileWorkspace))).clear();

        // Dropped on the background: the folder shown.
        await hover(tester, background(tester), first: true, real: true);
        await send(tester, 'performOperation', [two.path], real: true);
        await waitForUpload(tester, model, 2);
        expect(uploads.last, '/srv/two.txt');

        // Dropped on Up: the parent folder.
        await model.navigate('/srv/dir');
        await tester.pumpAndSettle();
        final up = tester.getCenter(find.byTooltip('Parent folder'));
        await hover(tester, up, first: true, real: true);
        final upButton = tester.widget<IconButton>(
          find.byKey(const ValueKey('remote_file_up')),
        );
        expect(
          upButton.style?.backgroundColor?.resolve({}),
          accent,
          reason: 'Up is marked as the target',
        );
        expect(regionTint, findsNothing);
        await send(tester, 'performOperation', [three.path], real: true);
        await waitForUpload(tester, model, 3);
        expect(uploads.last, '/srv/three.txt');
        expect(model.path, '/srv/dir');
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
        await tester.runAsync(() => directory.delete(recursive: true));
      }
    });

    testWidgets('a drop is not routed into a folder row once the tab moved '
        'on while it was being checked', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final probe = Completer<bool>();
      debugDroppedFileProbe = (_) => probe.future;
      final model = controller();
      try {
        await pumpWorkspace(tester, model);
        await hover(tester, tester.getCenter(row('dir')), first: true);
        await send(tester, 'performOperation', ['/tmp/local.txt']);
        await model.navigate('/srv/logs');
        await tester.pumpAndSettle();
        // Even a rejected item is reported against the captured target.
        probe.complete(false);
        await tester.pump();
        await tester.pump();
        expect(
          find.textContaining('changed folder or connection'),
          findsOneWidget,
        );
        expect(uploads, isEmpty);
      } finally {
        debugDroppedFileProbe = null;
        await tearDownWorkspace(tester, model);
      }
    });

    testWidgets('holding files from outside over a folder opens it', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final model = controller();
      try {
        await pumpWorkspace(tester, model);
        // Passing over a folder does nothing.
        await hover(tester, tester.getCenter(row('logs')), first: true);
        await tester.pump(const Duration(milliseconds: 600));
        await hover(tester, background(tester));
        await tester.pump(const Duration(seconds: 1));
        expect(model.path, '/srv');
        // Holding opens it after about a second.
        await hover(tester, tester.getCenter(row('dir')));
        await tester.pump(const Duration(milliseconds: 600));
        expect(model.path, '/srv');
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        expect(model.path, '/srv/dir');
        await send(tester, 'exited', null);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('file_drop_highlight')), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });

    testWidgets('an entry held over a folder opens it and can be dropped '
        'inside', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final model = controller();
      try {
        await pumpWorkspace(tester, model);
        final from = tester.getCenter(row('a.txt'));
        final to = tester.getCenter(row('dir'));
        final gesture = await tester.startGesture(
          from,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        for (var i = 1; i <= 10; i++) {
          await gesture.moveTo(Offset.lerp(from, to, i / 10)!);
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 1100));
        await tester.pumpAndSettle();
        expect(model.path, '/srv/dir');
        // Drop on the opened folder's background.
        await gesture.moveTo(background(tester));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Move item'), findsOneWidget);
        expect(find.textContaining('into "dir"'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Move'));
        await tester.pumpAndSettle();
        expect(fs.nodes.containsKey('/srv/a.txt'), isFalse);
        expect(fs.text('/srv/dir/a.txt'), 'A');
        expect(row('a.txt'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });

    testWidgets('files held still over a folder that springs open go to '
        'what is under the pointer in it, which is marked', (tester) async {
      // Linux sends no new position while the pointer rests.
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      fs
        ..addDirectory('/srv/dir/deep')
        ..addFile('/srv/logs/x.txt', 'X')
        ..addFile('/srv/logs/y.txt', 'Y');
      final model = controller();
      final directory = await tester.runAsync(
        () => Directory.systemTemp.createTemp('atermius-drop-spring-'),
      );
      final one = File('${directory!.path}/one.txt');
      final two = File('${directory.path}/two.txt');
      await tester.runAsync(() async {
        await one.writeAsString('local');
        await two.writeAsString('local');
      });
      final accent = buildAppTheme().colorScheme.primary.withValues(alpha: .18);
      final regionTint = find.byKey(const ValueKey('file_drop_highlight'));
      try {
        await pumpWorkspace(tester, model);
        final dirRow = tester.getCenter(row('dir'));
        await hover(tester, dirRow, first: true);
        await tester.pump(const Duration(milliseconds: 1100));
        await tester.pump();
        expect(model.path, '/srv/dir');
        expect(
          tester.getCenter(row('deep')),
          dirRow,
          reason: 'the subfolder now lies under the pointer',
        );
        expect(rowColor(tester, 'deep'), accent);
        expect(regionTint, findsNothing);
        await send(tester, 'performOperation', [one.path], real: true);
        await waitForUpload(tester, model, 1);
        expect(uploads, ['/srv/dir/deep/one.txt']);
        AppNotices.of(tester.element(find.byType(RemoteFileWorkspace))).clear();

        // Resting where a file row of the opened folder comes: the folder
        // itself.
        await model.navigate('/srv');
        await tester.pumpAndSettle();
        final logsRow = tester.getCenter(row('logs'));
        await hover(tester, logsRow, first: true);
        await tester.pump(const Duration(milliseconds: 1100));
        await tester.pump();
        expect(model.path, '/srv/logs');
        expect(tester.getCenter(row('y.txt')), logsRow);
        expect(regionTint, findsOneWidget);
        await send(tester, 'performOperation', [two.path], real: true);
        await waitForUpload(tester, model, 2);
        expect(uploads.last, '/srv/logs/two.txt');
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
        await tester.runAsync(() => directory.delete(recursive: true));
      }
    });

    for (final deep in [false, true]) {
      testWidgets('an entry held still until a folder springs open drops '
          '${deep ? 'into the subfolder now under it' : 'into that folder'}', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        if (deep) fs.addDirectory('/srv/dir/deep');
        final model = controller();
        try {
          await pumpWorkspace(tester, model);
          final from = tester.getCenter(row('a.txt'));
          final to = tester.getCenter(row('dir'));
          final gesture = await tester.startGesture(
            from,
            kind: PointerDeviceKind.mouse,
          );
          await tester.pump();
          for (var i = 1; i <= 10; i++) {
            await gesture.moveTo(Offset.lerp(from, to, i / 10)!);
            await tester.pump();
          }
          await tester.pump(const Duration(milliseconds: 1100));
          await tester.pump();
          expect(model.path, '/srv/dir');
          if (deep) {
            expect(
              rowColor(tester, 'deep'),
              buildAppTheme().colorScheme.primary.withValues(alpha: .18),
            );
          }
          // Released without moving.
          await gesture.up();
          await tester.pumpAndSettle();
          expect(find.text('Move item'), findsOneWidget);
          expect(
            find.textContaining('into "${deep ? 'deep' : 'dir'}"'),
            findsOneWidget,
          );
          await tester.tap(find.widgetWithText(FilledButton, 'Move'));
          await tester.pumpAndSettle();
          expect(fs.nodes.containsKey('/srv/a.txt'), isFalse);
          expect(fs.text(deep ? '/srv/dir/deep/a.txt' : '/srv/dir/a.txt'), 'A');
          expect(tester.takeException(), isNull);
        } finally {
          await tearDownWorkspace(tester, model);
        }
      });
    }

    testWidgets('an entry dropped on Up moves to the parent folder', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      fs.addFile('/srv/dir/x.txt', 'X');
      final model = controller();
      try {
        await pumpWorkspace(tester, model);
        await model.navigate('/srv/dir');
        await tester.pumpAndSettle();
        final from = tester.getCenter(row('x.txt'));
        final to = tester.getCenter(find.byTooltip('Parent folder'));
        final gesture = await tester.startGesture(
          from,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump();
        for (var i = 1; i <= 10; i++) {
          await gesture.moveTo(Offset.lerp(from, to, i / 10)!);
          await tester.pump();
        }
        // Up is a target, not a spring: holding it never navigates.
        await tester.pump(const Duration(seconds: 2));
        expect(model.path, '/srv/dir');
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.textContaining('Move "x.txt" into "srv"'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, 'Move'));
        await tester.pumpAndSettle();
        expect(fs.text('/srv/x.txt'), 'X');
        expect(fs.nodes.containsKey('/srv/dir/x.txt'), isFalse);
        expect(tester.takeException(), isNull);
      } finally {
        await tearDownWorkspace(tester, model);
      }
    });
  });
}
