// The workspace tab bar and the window caption have no surface of their own:
// the window canvas, and a whole-window wallpaper with it, runs on behind
// them up to the top edge of the window.
import 'dart:ui' as ui;

import 'package:aterm_client/platform/fullscreen.dart';
import 'package:aterm_client/platform/window_chrome.dart';
import 'package:aterm_client/storage/wallpaper_store.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/fullscreen_tabs_peek.dart';
import 'package:aterm_client/ui/wallpaper.dart';
import 'package:aterm_client/ui/window_caption.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('atermius/window_chrome');
const _imageColor = Color(0xFF3366CC);

Future<Uint8List> _solidPng(Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    const Rect.fromLTWH(0, 0, 64, 64),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(64, 64);
  picture.dispose();
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Future<WallpaperController> _wallpaper(
  WidgetTester tester, {
  WallpaperLayoutMode? mode,
}) async {
  final controller = (await tester.runAsync(() async {
    final created = WallpaperController();
    await created.load(MemoryWallpaperStore());
    created.setBlur(0);
    if (mode != null) {
      created.setMode(mode);
      expect(await created.setImageBytes(await _solidPng(_imageColor)), isNull);
    }
    return created;
  }))!;
  addTearDown(controller.dispose);
  return controller;
}

final _boundary = GlobalKey();

/// The app root as main.dart builds it: wallpaper host outermost, then the
/// window chrome, then the page.
Widget _window({
  required WallpaperController wallpaper,
  required WindowChromeController chrome,
  required Brightness brightness,
  required bool tabs,
  TargetPlatform? platform,
}) => RepaintBoundary(
  key: _boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildAppTheme(
      brightness: brightness,
    ).copyWith(platform: platform),
    builder: (context, child) => WallpaperWindowHost(
      controller: wallpaper,
      child: WindowsWindowChrome(
        controller: chrome,
        title: 'Atermius',
        navigationEmbedded: () => tabs,
        child: child!,
      ),
    ),
    home: Scaffold(
      body: Column(
        children: [
          if (tabs)
            WorkspaceTabBar(
              tabs: const [
                WorkspaceTab(id: 'hosts', title: 'Home', isHome: true),
                WorkspaceTab(id: 'ssh', title: 'prod', isConnected: true),
              ],
              selectedId: 'ssh',
              onSelect: (_) {},
              onClose: (_) {},
              onSearch: () {},
            ),
          const Expanded(child: SizedBox.expand()),
        ],
      ),
    ),
  ),
);

Future<Color Function(Offset)> _raster(WidgetTester tester) async {
  final (data, width) = (await tester.runAsync(() async {
    final shot =
        await (_boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary)
            .toImage();
    final bytes = await shot.toByteData(format: ui.ImageByteFormat.rawRgba);
    final width = shot.width;
    shot.dispose();
    return (bytes!, width);
  }))!;
  return (p) {
    final i = (p.dy.round() * width + p.dx.round()) * 4;
    return Color.fromARGB(
      255,
      data.getUint8(i),
      data.getUint8(i + 1),
      data.getUint8(i + 2),
    );
  };
}

double _contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  return ((la > lb ? la : lb) + .05) / ((la > lb ? lb : la) + .05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void mockChrome() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'enable' || call.method == 'getState') {
            return {
              'enabled': true,
              'maximized': false,
              'minimized': false,
              'focused': false,
              'captionHeight': 31.0,
            };
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, null),
    );
  }

  void view(WidgetTester tester) {
    tester.view.physicalSize = const Size(1000, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  final navBar = find.byKey(const ValueKey('workspace_navigation_bar'));
  final caption = find.byKey(const ValueKey('windows_window_caption'));

  for (final brightness in Brightness.values) {
    AppPalette paletteOf(WidgetTester tester) =>
        AppPalette.of(tester.element(find.byType(Scaffold)));

    for (final customCaption in [false, true]) {
      testWidgets('the tab bar is clear over the whole-window wallpaper '
          '(${brightness.name}, ${customCaption ? 'merged title bar' : 'touch bar'})', (
        tester,
      ) async {
        view(tester);
        mockChrome();
        final wallpaper = await _wallpaper(
          tester,
          mode: WallpaperLayoutMode.window,
        );
        final chrome = WindowChromeController(supported: customCaption);
        addTearDown(chrome.dispose);
        await tester.pumpWidget(
          _window(
            wallpaper: wallpaper,
            chrome: chrome,
            brightness: brightness,
            tabs: true,
          ),
        );
        await tester.pumpAndSettle();
        final palette = paletteOf(tester);

        // No fill and no blur: nothing of the bar's own is between the
        // wallpaper (with its color overlay) and the tabs.
        expect(
          find.descendant(
            of: find.byType(WorkspaceTabBar),
            matching: find.byType(BackdropFilter),
          ),
          findsNothing,
        );
        final bar = tester.getRect(navBar);
        final tab = tester.getRect(
          find.byKey(const ValueKey('workspace-tab-ssh')),
        );
        final at = await _raster(tester);
        // The empty stretch of the bar right of the last tab, its padding
        // rows above and below the tabs, and the page under the bar.
        final gap = Offset(tab.right + 120, bar.center.dy);
        final page = at(Offset(gap.dx, bar.bottom + 60));
        expect(page, isNot(palette.background));
        expect(at(gap), page);
        expect(at(Offset(tab.center.dx, bar.bottom - 1)), page);
        expect(at(Offset(gap.dx, bar.top + 1)), page);
        // The selected tab is still a solid block on it.
        expect(
          at(Offset(tab.right - 30, tab.top + 3)),
          palette.isDark ? palette.surfaceSoft : palette.surface,
        );
        // Unselected tab titles and bar icons stay readable on the overlay.
        for (final ink in [palette.text, palette.muted]) {
          expect(_contrast(ink, page), greaterThanOrEqualTo(4.5));
        }
        expect(tester.takeException(), isNull);
        await tester.runAsync(
          () => wallpaper.debugIdle.timeout(const Duration(seconds: 10)),
        );
      });
    }

    testWidgets('the tab bar is the plain canvas without a window wallpaper '
        '(${brightness.name})', (tester) async {
      view(tester);
      for (final mode in [null, WallpaperLayoutMode.panes]) {
        final wallpaper = await _wallpaper(tester, mode: mode);
        final chrome = WindowChromeController(supported: false);
        addTearDown(chrome.dispose);
        await tester.pumpWidget(
          _window(
            wallpaper: wallpaper,
            chrome: chrome,
            brightness: brightness,
            tabs: true,
          ),
        );
        await tester.pumpAndSettle();
        final palette = paletteOf(tester);
        final bar = tester.getRect(navBar);
        final tab = tester.getRect(
          find.byKey(const ValueKey('workspace-tab-ssh')),
        );
        final at = await _raster(tester);
        final gap = Offset(tab.right + 120, bar.center.dy);
        expect(at(gap), palette.background, reason: '$mode');
        expect(
          at(Offset(gap.dx, bar.bottom + 60)),
          palette.background,
          reason: '$mode',
        );
        await tester.runAsync(
          () => wallpaper.debugIdle.timeout(const Duration(seconds: 10)),
        );
      }
    });

    testWidgets('the window caption above a page without tabs lets the '
        'wallpaper through and is the canvas otherwise (${brightness.name})', (
      tester,
    ) async {
      view(tester);
      mockChrome();
      for (final mode in [WallpaperLayoutMode.window, null]) {
        final wallpaper = await _wallpaper(tester, mode: mode);
        final chrome = WindowChromeController(supported: true);
        addTearDown(chrome.dispose);
        await tester.pumpWidget(
          _window(
            wallpaper: wallpaper,
            chrome: chrome,
            brightness: brightness,
            tabs: false,
          ),
        );
        await tester.pumpAndSettle();
        expect(caption, findsOneWidget);
        final palette = paletteOf(tester);
        final bar = tester.getRect(caption);
        expect(bar.top, 0);
        final at = await _raster(tester);
        // Right of the title, left of the caption buttons.
        final strip = at(Offset(400, bar.center.dy));
        final page = at(Offset(400, bar.bottom + 80));
        expect(strip, page, reason: '$mode');
        if (mode == null) {
          expect(strip, palette.background);
        } else {
          expect(strip, isNot(palette.background));
        }
        await tester.runAsync(
          () => wallpaper.debugIdle.timeout(const Duration(seconds: 10)),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }

  testWidgets('dropped down over a fullscreen pane the tab bar stays opaque', (
    tester,
  ) async {
    view(tester);
    var native = false;
    final fullscreen = FullscreenController(
      supported: true,
      read: () async => native,
      changes: const Stream.empty(),
      apply: (value) async => native = value,
    );
    FullscreenController.debugInstance = fullscreen;
    final peek = FullscreenTabsPeek();
    FullscreenTabsPeek.debugInstance = peek;
    addTearDown(() {
      peek.hide();
      FullscreenController.debugInstance = null;
      FullscreenTabsPeek.debugInstance = null;
      fullscreen.dispose();
    });
    final wallpaper = await _wallpaper(tester, mode: WallpaperLayoutMode.window);
    final chrome = WindowChromeController(supported: false);
    addTearDown(chrome.dispose);
    await tester.pumpWidget(
      _window(
        wallpaper: wallpaper,
        chrome: chrome,
        brightness: Brightness.dark,
        tabs: true,
        platform: TargetPlatform.android,
      ),
    );
    await tester.pumpAndSettle();
    await fullscreen.toggle();
    await tester.pumpAndSettle();
    expect(navBar, findsNothing);
    peek.show();
    await tester.pumpAndSettle();
    expect(navBar, findsOneWidget);
    final bar = tester.getRect(navBar);
    final at = await _raster(tester);
    expect(
      at(Offset(bar.right - 200, bar.center.dy)),
      AppPalette.of(tester.element(navBar)).background,
    );
    await tester.runAsync(
      () => wallpaper.debugIdle.timeout(const Duration(seconds: 10)),
    );
    peek.hide();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
