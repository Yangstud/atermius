// The canvas glow is switched off under a whole-window wallpaper. That must
// only empty the glow layer: what is shown above it (the whole workspace
// body) keeps its State when the wallpaper is set, removed or re-laid out.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/storage/wallpaper_store.dart';
import 'package:aterm_client/ui/app_shell.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/settings_scaffold.dart';
import 'package:aterm_client/ui/surfaces.dart';
import 'package:aterm_client/ui/terminal_palette_picker.dart';
import 'package:aterm_client/ui/wallpaper.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support/settings_navigation.dart';

Future<Uint8List> _solidPng(Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder)
      .drawRect(const Rect.fromLTWH(0, 0, 64, 64), Paint()..color = color);
  final picture = recorder.endRecording();
  final image = await picture.toImage(64, 64);
  picture.dispose();
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Future<WallpaperController> _wallpaper(WidgetTester tester) async {
  final controller = (await tester.runAsync(() async {
    final created = WallpaperController();
    await created.load(MemoryWallpaperStore());
    created.setBlur(0);
    return created;
  }))!;
  addTearDown(controller.dispose);
  return controller;
}

// Changes run in the real zone, like the controller's storage chain; a
// stalled step fails fast instead of hanging the driver.
Future<void> _step(WidgetTester tester, Future<void> Function() change) =>
    tester.runAsync(() => change().timeout(const Duration(seconds: 10)));

Future<void> _setImage(WidgetTester tester, WallpaperController wallpaper) =>
    _step(tester, () async {
      expect(
        await wallpaper.setImageBytes(await _solidPng(const Color(0xFF3366CC))),
        isNull,
      );
    });

Future<void> _setMode(
  WidgetTester tester,
  WallpaperController wallpaper,
  WallpaperLayoutMode mode,
) => _step(tester, () async => wallpaper.setMode(mode));

class _Probe extends StatefulWidget {
  const _Probe();
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder glow() => find.descendant(
    of: find.byType(AmbientCanvas),
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is DecoratedBox &&
          widget.decoration is BoxDecoration &&
          (widget.decoration as BoxDecoration).gradient is RadialGradient,
    ),
  );

  testWidgets('the canvas glow comes and goes without re-parenting its child', (
    tester,
  ) async {
    final wallpaper = await _wallpaper(tester);
    var highContrast = false;
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        builder: (context, child) => StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(highContrast: highContrast),
              child: WallpaperWindowHost(controller: wallpaper, child: child!),
            );
          },
        ),
        home: const Scaffold(body: AmbientCanvas(child: _Probe())),
      ),
    );
    final state = tester.state(find.byType(_Probe));
    final size = tester.getSize(find.byType(_Probe));
    expect(size, tester.getSize(find.byType(Scaffold)));
    expect(glow(), findsNWidgets(2));

    Future<void> expectKept({required bool glowing}) async {
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(_Probe)), same(state));
      expect(tester.getSize(find.byType(_Probe)), size);
      expect(glow(), glowing ? findsNWidgets(2) : findsNothing);
    }

    // Choosing an image: the wallpaper takes the place of the glow.
    await _setImage(tester, wallpaper);
    await expectKept(glowing: false);
    // "Follow splits" leaves the window canvas without an image again.
    await _setMode(tester, wallpaper, WallpaperLayoutMode.panes);
    await expectKept(glowing: true);
    await _setMode(tester, wallpaper, WallpaperLayoutMode.window);
    await expectKept(glowing: false);
    await _step(tester, wallpaper.reset);
    await expectKept(glowing: true);

    // High contrast drops the glow as well.
    rebuild(() => highContrast = true);
    await expectKept(glowing: false);
    rebuild(() => highContrast = false);
    await expectKept(glowing: true);
    await _step(tester, () => wallpaper.debugIdle);
  });

  testWidgets('Settings stays on its section while the wallpaper is set, '
      're-laid out and removed', (tester) async {
    final wallpaper = await _wallpaper(tester);
    final sodium = await SodiumSumoInit.init();
    final database = ClientDatabase.forTesting(NativeDatabase.memory());
    final controller =
        AppController(
            sodium: sodium,
            database: database,
            secureStore: ClientSecureStore(),
          )
          ..stage = ClientStage.workspace
          ..page = WorkspacePage.settings;
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          builder: (context, child) =>
              WallpaperWindowHost(controller: wallpaper, child: child!),
          home: AppShell(controller: controller),
        ),
      );
      await tester.pump();
      final appearance = find.byKey(
        const ValueKey('settings_page_$settingsThemeSectionId'),
      );
      expect(appearance, findsNothing);
      await openSettingsCategory(tester, settingsThemeSectionId);
      await tester.pumpAndSettle();
      expect(appearance, findsOneWidget);
      final state = tester.state(find.byType(SettingsScaffold));
      final page = tester.element(appearance);

      Future<void> expectKept() async {
        await tester.pumpAndSettle();
        expect(appearance, findsOneWidget);
        expect(tester.element(appearance), same(page));
        expect(tester.state(find.byType(SettingsScaffold)), same(state));
      }

      await _setImage(tester, wallpaper);
      await expectKept();
      expect(wallpaperWindowActive(page), isTrue);
      await _setMode(tester, wallpaper, WallpaperLayoutMode.panes);
      await expectKept();
      await _setMode(tester, wallpaper, WallpaperLayoutMode.window);
      await expectKept();
      await _step(tester, wallpaper.reset);
      await expectKept();
      expect(wallpaperWindowActive(page), isFalse);
      await _step(tester, () => wallpaper.debugIdle);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      await database.close();
    }
  });
}
