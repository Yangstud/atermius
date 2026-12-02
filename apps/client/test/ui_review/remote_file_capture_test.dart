// Opt-in screenshot capture of the SFTP/SCP file browser for UI review.
// Skipped unless ATERMIUS_UI_CAPTURE_DIR is set; fonts come from
// ATERMIUS_UI_FONTS_SDK (Roboto + MaterialIcons) and ATERMIUS_UI_FONTS_CJK.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:aterm_client/ssh/file_workspace_controller.dart';
import 'package:aterm_client/ssh/local_profile_sftp_controller.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/remote_file_workspace.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/memory_remote_fs.dart';

final _out = Platform.environment['ATERMIUS_UI_CAPTURE_DIR'];
final _boundary = GlobalKey();

class _Client extends Fake implements SSHClient {}

class _Session extends Fake implements SSHSession {}

class _Transport extends Fake implements LocalProfileSftpTransport {
  _Transport(this.fs);
  final MemoryRemoteFs fs;
  @override
  Future<List<SftpName>> listDirectory(String path) => fs.listDirectory(path);
  @override
  Future<void> close() async {}
}

Future<void> _fonts() async {
  Future<void> load(String family, List<String> paths) async {
    final loader = FontLoader(family);
    for (final p in paths) {
      if (File(p).existsSync()) {
        loader.addFont(
          Future.value(ByteData.sublistView(File(p).readAsBytesSync())),
        );
      }
    }
    await loader.load();
  }

  final sdk = Platform.environment['ATERMIUS_UI_FONTS_SDK']!;
  await load('Roboto', ['$sdk/Roboto-Regular.ttf', '$sdk/Roboto-Medium.ttf']);
  // Rows set their own DefaultTextStyle without a family; the test engine's
  // default family would draw them as boxes.
  await load('FlutterTest', ['$sdk/Roboto-Regular.ttf']);
  await load('MaterialIcons', ['$sdk/MaterialIcons-Regular.otf']);
  await load('NotoSansSC', [Platform.environment['ATERMIUS_UI_FONTS_CJK']!]);
}

ThemeData _theme(Brightness brightness) {
  final base = buildAppTheme(brightness: brightness);
  return base.copyWith(
    textTheme: base.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: const ['NotoSansSC'],
    ),
  );
}

void main() {
  final skip = _out == null;
  setUpAll(() async {
    if (!skip) await _fonts();
  });

  for (final width in [360.0, 700.0, 1400.0]) {
    for (final brightness in Brightness.values) {
      for (final state in ['plain', 'search', 'drop']) {
        testWidgets('capture $width ${brightness.name} $state', (tester) async {
          debugDefaultTargetPlatformOverride = TargetPlatform.windows;
          await tester.binding.setSurfaceSize(Size(width, 420));
          final fs = MemoryRemoteFs()
            ..addDirectory('/srv')
            ..addDirectory('/srv/www')
            ..addDirectory('/srv/backups')
            ..addDirectory('/srv/logs')
            ..addFile('/srv/docker-compose.yml', 'x' * 812)
            ..addFile('/srv/README.md', 'x' * 2200)
            ..addFile('/srv/release-2026-12-01.tar.gz', 'x' * 90000)
            ..addFile('/srv/notes.txt', 'x' * 40);
          final model = FileWorkspaceController(
            connection: SshConnection(client: _Client(), session: _Session()),
            protocol: SshTransferProtocol.sftp,
            initialPath: '/srv',
            transportFactory: (_) async => _Transport(fs),
          );
          try {
            await tester.pumpWidget(
              RepaintBoundary(
                key: _boundary,
                child: MaterialApp(
                  debugShowCheckedModeBanner: false,
                  theme: _theme(brightness),
                  home: Scaffold(body: RemoteFileWorkspace(controller: model)),
                ),
              ),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('README.md'));
            await tester.pumpAndSettle();
            if (state == 'search') {
              await tester.tap(find.byTooltip('Search this folder'));
              await tester.pumpAndSettle();
              await tester.enterText(
                find.byKey(const ValueKey('remote_file_search_input')),
                'r',
              );
              await tester.pumpAndSettle();
            } else if (state == 'drop') {
              final at = tester.getCenter(
                find.byKey(const ValueKey('remote_file_row_backups')),
              );
              await TestDefaultBinaryMessengerBinding
                  .instance
                  .defaultBinaryMessenger
                  .handlePlatformMessage(
                    'desktop_drop',
                    const StandardMethodCodec().encodeMethodCall(
                      MethodCall('entered', [at.dx, at.dy]),
                    ),
                    (_) {},
                  );
              await tester.pump();
            }
            await tester.runAsync(() async {
              final render =
                  _boundary.currentContext!.findRenderObject()!
                      as RenderRepaintBoundary;
              final image = await render.toImage();
              final png = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              File('$_out/files_${width.toInt()}_${brightness.name}_$state.png')
                  .writeAsBytesSync(png!.buffer.asUint8List());
            });
            if (state == 'drop') {
              await TestDefaultBinaryMessengerBinding
                  .instance
                  .defaultBinaryMessenger
                  .handlePlatformMessage(
                    'desktop_drop',
                    const StandardMethodCodec().encodeMethodCall(
                      const MethodCall('exited', null),
                    ),
                    (_) {},
                  );
              await tester.pump();
            }
          } finally {
            await tester.pumpWidget(const SizedBox());
            await model.close();
            debugDefaultTargetPlatformOverride = null;
            await tester.binding.setSurfaceSize(null);
          }
        }, skip: skip);
      }
    }
  }
}
