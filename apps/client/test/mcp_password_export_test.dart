import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/import/termius_export_file.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:aterm_client/ui/mcp_password_export.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _SavePicker extends FilePicker {
  _SavePicker(this.path);

  final String? path;
  int picks = 0;
  Uint8List? receivedBytes;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    picks++;
    receivedBytes = bytes;
    return path;
  }
}

void main() {
  setUpAll(FilePickerIO.registerWith);

  testWidgets(
    'MCP cannot approve its own export dialog and cancelling reads no password',
    (tester) async {
      if (!supportsProtectedExport) return;
      final previous = FilePicker.platform;
      final picker = _SavePicker(null);
      FilePicker.platform = picker;
      addTearDown(() => FilePicker.platform = previous);
      addTearDown(McpUiGuard.reset);
      const host = HostRecord(
        id: 'a',
        name: 'Fixture',
        address: 'example.test',
      );
      var credentialReads = 0;
      late BuildContext window;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizationSetup.delegates,
          supportedLocales: AppLocalizationSetup.locales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                window = context;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      final export = mcpPasswordExport(
        () => window,
        currentHost: (_) => host,
        credentialFor: (_) {
          credentialReads++;
          return null;
        },
      )!;
      final pending = export(host, McpCallContext(() {}));
      await tester.pumpAndSettle();
      final accept = find.byKey(
        const ValueKey('mcp_password_export_request_accept'),
      );
      McpUiGuard.run(tester.widget<FilledButton>(accept).onPressed!);
      await tester.pumpAndSettle();
      expect(accept, findsOneWidget);
      expect(picker.picks, 0);
      expect(credentialReads, 0);

      McpUiGuard.reset();
      await tester.tap(accept);
      await tester.pumpAndSettle();
      expect(await pending, isFalse);
      expect(picker.picks, 1);
      expect(picker.receivedBytes, isNull);
      expect(credentialReads, 0);
    },
  );

  testWidgets(
    'an approved export that ends without a file says so in the window',
    (tester) async {
      if (!supportsProtectedExport) return;
      final root = Directory.systemTemp.createTempSync('mcp-password-export-');
      addTearDown(() => root.deleteSync(recursive: true));
      final destination = File('${root.path}/password.json');
      final previous = FilePicker.platform;
      final picker = _SavePicker(destination.path);
      FilePicker.platform = picker;
      addTearDown(() => FilePicker.platform = previous);
      const host = HostRecord(
        id: 'a',
        name: 'Fixture',
        address: 'example.test',
      );
      late BuildContext window;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizationSetup.delegates,
          supportedLocales: AppLocalizationSetup.locales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                window = context;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      // The host has no saved password: found out after the file was chosen.
      final export = mcpPasswordExport(
        () => window,
        currentHost: (_) => host,
        credentialFor: (_) => null,
      )!;
      Object? error;
      final pending = export(
        host,
        McpCallContext(() {}),
      ).then<void>((_) {}, onError: (Object e) => error = e);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('mcp_password_export_request_accept')),
      );
      await tester.pumpAndSettle();
      await pending;
      expect(
        error,
        isA<McpToolException>().having(
          (e) => e.code,
          'code',
          'password_unavailable',
        ),
      );
      expect(picker.picks, 1);
      expect(destination.existsSync(), isFalse);
      expect(root.listSync(), isEmpty);
      expect(
        find.text('The password was not exported. No file was saved.'),
        findsOneWidget,
      );

      // A later request is not blocked by this one.
      final again = export(host, McpCallContext(() {}));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await again, isFalse);
    },
  );

  test(
    'local export checks authorization before committing the file',
    () async {
      if (!supportsProtectedExport) return;
      final root = await Directory.systemTemp.createTemp(
        'mcp-password-export-',
      );
      addTearDown(() => root.delete(recursive: true));
      final destination = File('${root.path}/password.json');
      final previous = FilePicker.platform;
      final picker = _SavePicker(destination.path);
      FilePicker.platform = picker;
      addTearDown(() => FilePicker.platform = previous);

      var checks = 0;
      Future<bool> save({required bool revoke}) => saveProtectedExport(
        fileName: 'password.json',
        check: () {
          if (revoke && ++checks == 4) throw StateError('revoked');
        },
        loadBytes: () async {
          expect(picker.picks, greaterThan(0));
          return Uint8List.fromList(utf8.encode('local test data'));
        },
      );
      await expectLater(save(revoke: true), throwsStateError);
      expect(await root.list().toList(), isEmpty);
      expect(await save(revoke: false), isTrue);
      expect(await destination.readAsString(), 'local test data');
      if (!Platform.isWindows) {
        expect((await destination.stat()).mode & 0x1ff, 0x180);
      }
    },
  );
}
