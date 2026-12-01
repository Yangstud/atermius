// A browser tints its own bar above the page (the toolbar of Safari and of
// Chrome on Android, the title bar of an installed web app) with the page's
// theme color. The page reports the flat color of what it shows along its
// top edge, the surface native Android continues behind the status bar.
//
// Runs on the VM (the browser decision pinned through debugVisualPlatformWeb)
// and in Chromium (`flutter test --platform chrome`), where the same colors
// must come out of the real web renderer.
import 'dart:ui' as ui;

import 'package:aterm_client/platform/window_chrome.dart';
import 'package:aterm_client/storage/wallpaper_store.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/visual_platform.dart';
import 'package:aterm_client/ui/wallpaper.dart';
import 'package:aterm_client/ui/window_caption.dart';
import 'package:aterm_client/ui/workspace_chrome_surface.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

const _imageColor = Color(0xFF3366CC);
const _terminalBackground = Color(0xFF0F1425);
const _barHeight = 48.0;

Future<Uint8List> _png(
  int width,
  int height,
  void Function(Canvas) draw,
) async {
  final recorder = ui.PictureRecorder();
  draw(Canvas(recorder));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Future<Uint8List> _solidPng(Color color) => _png(
  64,
  64,
  (canvas) => canvas.drawRect(
    const Rect.fromLTWH(0, 0, 64, 64),
    Paint()..color = color,
  ),
);

/// A 64x64 image of 16-pixel blocks, [colors] row by row.
Future<Uint8List> _blocksPng(List<List<Color>> colors) =>
    _png(64, 64, (canvas) {
      for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
          canvas.drawRect(
            Rect.fromLTWH(x * 16, y * 16, 16, 16),
            Paint()..color = colors[y][x],
          );
        }
      }
    });

// Changes run in the real zone, like the controller's storage chain; a
// stalled step fails fast instead of hanging the driver.
Future<void> _step(WidgetTester tester, Future<void> Function() change) =>
    tester.runAsync(() => change().timeout(const Duration(seconds: 10)));

Future<WallpaperController> _wallpaper(
  WidgetTester tester, {
  WallpaperLayoutMode? mode,
  Uint8List? image,
}) async {
  final controller = (await tester.runAsync(() async {
    final created = WallpaperController();
    await created.load(MemoryWallpaperStore());
    created.setBlur(0);
    if (mode != null) {
      created.setMode(mode);
      expect(
        await created.setImageBytes(image ?? await _solidPng(_imageColor)),
        isNull,
      );
    }
    return created;
  }))!;
  addTearDown(controller.dispose);
  return controller;
}

final _boundary = GlobalKey();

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

int _channel(double v) => (v * 255).round();

/// Within the rounding of the blends between the two.
Matcher _near(Color expected, {int tolerance = 2}) => predicate<Color?>(
  (actual) =>
      actual != null &&
      actual.a == 1 &&
      (_channel(actual.r) - _channel(expected.r)).abs() <= tolerance &&
      (_channel(actual.g) - _channel(expected.g)).abs() <= tolerance &&
      (_channel(actual.b) - _channel(expected.b)).abs() <= tolerance,
  'within $tolerance/255 of $expected',
);

enum _Page { home, terminal, connecting }

class _TerminalPage extends StatelessWidget {
  const _TerminalPage();

  @override
  Widget build(BuildContext context) => WallpaperTerminalBackdrop(
    child: ColoredBox(
      color: _terminalBackground.withValues(
        alpha: wallpaperTerminalBackgroundOpacity(context),
      ),
      child: const SizedBox.expand(),
    ),
  );
}

/// The app as main.dart and the workspace shells build it: the wallpaper
/// host and the window's reporter around every page, the shell's reporter
/// and status-bar strip around a bar without a fill of its own.
Widget _window({
  required WallpaperController wallpaper,
  required Brightness brightness,
  required _Page? page,
  TargetPlatform? platform,
}) => RepaintBoundary(
  key: _boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildAppTheme(brightness: brightness).copyWith(platform: platform),
    builder: (context, child) => WallpaperWindowHost(
      controller: wallpaper,
      child: WallpaperTopSurface(child: child!),
    ),
    home: page == null
        // A page without a workspace bar, such as the lock page.
        ? const Scaffold(body: SizedBox.expand())
        : Builder(
            builder: (context) {
              final surface = WorkspaceChromeSurface.forPanes(
                context,
                selectedId: 'ssh',
                panes: {
                  'ssh': switch (page) {
                    _Page.home => WorkspacePaneSurface.page,
                    _Page.terminal => WorkspacePaneSurface.terminal,
                    _Page.connecting => WorkspacePaneSurface.connection,
                  },
                },
                terminalBackground: _terminalBackground,
              );
              return WallpaperTopSurface(
                backgroundColor: surface.backgroundColor,
                terminalBackground: surface.terminalBackground,
                child: Scaffold(
                  body: WallpaperStatusBar(
                    backgroundColor: surface.backgroundColor,
                    terminalBackground: surface.terminalBackground,
                    child: SafeArea(
                      child: Column(
                        children: [
                          WallpaperTerminalBar(
                            backgroundColor: surface.backgroundColor,
                            terminalBackground: surface.terminalBackground,
                            child: const SizedBox(
                              height: _barHeight,
                              width: double.infinity,
                            ),
                          ),
                          Expanded(
                            child: switch (page) {
                              _Page.home => const SizedBox.expand(),
                              _Page.terminal => const _TerminalPage(),
                              _Page.connecting => ColoredBox(
                                color: surface.backgroundColor!,
                                child: const SizedBox.expand(),
                              ),
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
  ),
);

/// The real workspace tab bar under the shell's reporter, in the window
/// chrome main.dart puts around every page. The reporter restates the bar's
/// tint rule, so the colors it reports are checked against this bar's own
/// pixels: a change to when or how the tab bar is tinted shows up here.
Widget _tabBarWindow({
  required WallpaperController wallpaper,
  required WindowChromeController chrome,
  required Brightness brightness,
  required _Page page,
}) => RepaintBoundary(
  key: _boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildAppTheme(brightness: brightness),
    builder: (context, child) => WallpaperWindowHost(
      controller: wallpaper,
      child: WindowsWindowChrome(
        controller: chrome,
        navigationEmbedded: () => true,
        child: WallpaperTopSurface(child: child!),
      ),
    ),
    home: Builder(
      builder: (context) {
        final surface = WorkspaceChromeSurface.forPanes(
          context,
          selectedId: 'ssh',
          panes: {
            'ssh': switch (page) {
              _Page.home => WorkspacePaneSurface.page,
              _Page.terminal => WorkspacePaneSurface.terminal,
              _Page.connecting => WorkspacePaneSurface.connection,
            },
          },
          terminalBackground: _terminalBackground,
        );
        return WallpaperTopSurface(
          backgroundColor: surface.backgroundColor,
          terminalBackground: surface.terminalBackground,
          child: Scaffold(
            body: WallpaperStatusBar(
              backgroundColor: surface.backgroundColor,
              terminalBackground: surface.terminalBackground,
              child: SafeArea(
                child: Column(
                  children: [
                    WorkspaceTabBar(
                      backgroundColor: surface.backgroundColor,
                      terminalBackground: surface.terminalBackground,
                      tabs: const [
                        WorkspaceTab(id: 'hosts', title: 'Home', isHome: true),
                        WorkspaceTab(
                          id: 'ssh',
                          title: 'prod',
                          isConnected: true,
                        ),
                      ],
                      selectedId: 'ssh',
                      onSelect: (_) {},
                      onClose: (_) {},
                      onSearch: () {},
                    ),
                    Expanded(
                      child: switch (page) {
                        _Page.home => const SizedBox.expand(),
                        _Page.terminal => const _TerminalPage(),
                        _Page.connecting => ColoredBox(
                          color: surface.backgroundColor!,
                          child: const SizedBox.expand(),
                        ),
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<Color?> reported;
  setUp(() {
    reported = [];
    debugVisualPlatformWeb = true;
    WallpaperTopSurface.debugSink = reported.add;
  });
  tearDown(() {
    debugVisualPlatformWeb = null;
    WallpaperTopSurface.debugSink = null;
  });

  void view(WidgetTester tester, [Size size = const Size(1000, 400)]) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  for (final brightness in Brightness.values) {
    testWidgets('the reported color is the bar\'s surface over a whole-window '
        'wallpaper (${brightness.name})', (tester) async {
      view(tester);
      final wallpaper = await _wallpaper(
        tester,
        mode: WallpaperLayoutMode.window,
      );
      Widget window(_Page? page) =>
          _window(wallpaper: wallpaper, brightness: brightness, page: page);
      const inBar = Offset(800, _barHeight / 2);

      await tester.pumpWidget(window(_Page.home));
      await tester.pumpAndSettle();
      final shell = tester.element(find.byType(WallpaperStatusBar));
      final home = reported.last;
      final seen = <_Page, Color>{};
      for (final overlay in [null, .3, 0.0, 1.0]) {
        await _step(
          tester,
          () async => wallpaper.setOverlay(overlay, persist: false),
        );
        for (final page in _Page.values) {
          await tester.pumpWidget(window(page));
          await tester.pumpAndSettle();
          final at = await _raster(tester);
          final bar = at(inBar);
          expect(reported.last, _near(bar), reason: '$page, $overlay');
          // Bar and page are one surface, so the browser's bar above
          // them continues it.
          expect(at(const Offset(800, 200)), bar, reason: '$page, $overlay');
          if (overlay == null) seen[page] = reported.last!;
          if (page == _Page.connecting) {
            expect(
              reported.last,
              connectionSurfaceColor(tester.element(find.byType(Scaffold))),
            );
          }
          expect(tester.element(find.byType(WallpaperStatusBar)), same(shell));
        }
      }
      // Three different surfaces: the page under the window's overlay,
      // the terminal's dark one in both themes, the connection panel.
      expect(seen.values.toSet(), hasLength(3));
      expect(seen[_Page.home], home);
      expect(seen[_Page.terminal]!.computeLuminance(), lessThan(.05));

      // A page without a workspace bar: the window's own surface.
      await _step(
        tester,
        () async => wallpaper.setOverlay(null, persist: false),
      );
      await tester.pumpWidget(window(_Page.terminal));
      await tester.pumpAndSettle();
      expect(reported.last, seen[_Page.terminal]);
      await tester.pumpWidget(window(null));
      await tester.pumpAndSettle();
      expect(reported.last, home);
      expect(reported.last, _near((await _raster(tester))(inBar)));
      await _step(tester, () => wallpaper.debugIdle);
    }, variant: TargetPlatformVariant.all(excluding: {TargetPlatform.fuchsia}));
  }

  for (final brightness in Brightness.values) {
    testWidgets('the reported color is the color of the real tab bar '
        '(${brightness.name})', (tester) async {
      view(tester);
      final chrome = WindowChromeController(supported: false);
      addTearDown(chrome.dispose);
      for (final mode in [null, WallpaperLayoutMode.window]) {
        final wallpaper = await _wallpaper(tester, mode: mode);
        for (final overlay in mode == null ? [null] : [null, .3, 0.0]) {
          await _step(
            tester,
            () async => wallpaper.setOverlay(overlay, persist: false),
          );
          for (final page in _Page.values) {
            await tester.pumpWidget(
              _tabBarWindow(
                wallpaper: wallpaper,
                chrome: chrome,
                brightness: brightness,
                page: page,
              ),
            );
            await tester.pumpAndSettle();
            final bar = tester.getRect(
              find.byKey(const ValueKey('workspace_navigation_bar')),
            );
            expect(bar.top, 0);
            // Clear of the tabs and of the actions at the end of the bar.
            final tabs = tester.getRect(
              find.byKey(const ValueKey('workspace-tab-ssh')),
            );
            final gap = Offset(tabs.right + 120, bar.top + 2);
            expect(gap.dx, lessThan(bar.width - 200));
            final pixel = (await _raster(tester))(gap);
            final palette = AppPalette.of(
              tester.element(find.byType(Scaffold)),
            );
            final reason = '$mode $overlay $page';
            if (reported.last == null) {
              // The page shell keeps the theme background it started with.
              expect(pixel, palette.background, reason: reason);
            } else {
              expect(reported.last, _near(pixel), reason: reason);
            }
            expect(
              reported.last == null,
              mode == null && page != _Page.connecting,
              reason: reason,
            );
          }
        }
        await _step(tester, () => wallpaper.debugIdle);
      }
    }, variant: TargetPlatformVariant.all(excluding: {TargetPlatform.fuchsia}));
  }

  testWidgets('without a whole-window wallpaper the theme color is the plain '
      'canvas, except under a covering page', (tester) async {
    view(tester);
    for (final brightness in Brightness.values) {
      for (final mode in [null, WallpaperLayoutMode.panes]) {
        final wallpaper = await _wallpaper(tester, mode: mode);
        Widget window(_Page? page) =>
            _window(wallpaper: wallpaper, brightness: brightness, page: page);
        reported.clear();
        WallpaperTopSurface.debugSink = reported.add;
        await tester.pumpWidget(window(_Page.terminal));
        await tester.pumpAndSettle();
        // Null: the page shell keeps the theme background it started with.
        expect(reported, [null], reason: '$brightness $mode');
        final palette = AppPalette.of(tester.element(find.byType(Scaffold)));
        expect(
          (await _raster(tester))(const Offset(800, _barHeight / 2)),
          palette.background,
        );
        for (final page in [_Page.home, null]) {
          await tester.pumpWidget(window(page));
          await tester.pumpAndSettle();
          expect(reported, [null], reason: '$brightness $mode $page');
        }
        await tester.pumpWidget(window(_Page.connecting));
        await tester.pumpAndSettle();
        expect(reported, [null, palette.surface]);
        expect(
          (await _raster(tester))(const Offset(800, _barHeight / 2)),
          palette.surface,
        );
        await tester.pumpWidget(window(_Page.home));
        await tester.pumpAndSettle();
        expect(reported, [null, palette.surface, null]);
        await _step(tester, () => wallpaper.debugIdle);
      }
    }
  });

  testWidgets('setting, re-laying out and removing the wallpaper is reported '
      'and keeps the page', (tester) async {
    view(tester);
    final wallpaper = await _wallpaper(tester);
    await tester.pumpWidget(
      _window(
        wallpaper: wallpaper,
        brightness: Brightness.dark,
        page: _Page.terminal,
      ),
    );
    await tester.pumpAndSettle();
    final page = tester.element(find.byType(_TerminalPage));
    expect(reported, [null]);

    final png = (await tester.runAsync(() => _solidPng(_imageColor)))!;
    await _step(tester, () async {
      expect(await wallpaper.setImageBytes(png), isNull);
    });
    await tester.pumpAndSettle();
    expect(reported, hasLength(2));
    final tinted = reported.last!;
    expect(
      tinted,
      _near((await _raster(tester))(const Offset(800, _barHeight / 2))),
    );
    await _step(
      tester,
      () async => wallpaper.setMode(WallpaperLayoutMode.panes),
    );
    await tester.pumpAndSettle();
    expect(reported, [null, tinted, null]);
    await _step(
      tester,
      () async => wallpaper.setMode(WallpaperLayoutMode.window),
    );
    await tester.pumpAndSettle();
    expect(reported, [null, tinted, null, tinted]);
    await _step(tester, wallpaper.reset);
    await tester.pumpAndSettle();
    expect(reported, [null, tinted, null, tinted, null]);
    expect(tester.element(find.byType(_TerminalPage)), same(page));
    await _step(tester, () => wallpaper.debugIdle);
  });

  testWidgets('the wallpaper counts with the strip the window shows along '
      'its top edge', (tester) async {
    const a = Color(0xFFCC2222), b = Color(0xFF22AA44);
    const c = Color(0xFF2244CC), d = Color(0xFFCCAA22);
    final rows = (await tester.runAsync(
      () => _blocksPng([
        for (final color in [a, b, c, d]) [color, color, color, color],
      ]),
    ))!;
    final columns = (await tester.runAsync(
      () => _blocksPng([
        for (var y = 0; y < 4; y++) [a, b, c, d],
      ]),
    ))!;

    // A wide window crops a square image above and below: its top edge is
    // inside the second band, not at the image's first row.
    view(tester);
    var wallpaper = await _wallpaper(
      tester,
      mode: WallpaperLayoutMode.window,
      image: rows,
    );
    await _step(tester, () async => wallpaper.setOverlay(0, persist: false));
    await tester.pumpWidget(
      _window(
        wallpaper: wallpaper,
        brightness: Brightness.dark,
        page: _Page.home,
      ),
    );
    await tester.pumpAndSettle();
    var at = await _raster(tester);
    expect(at(const Offset(500, 4)), _near(b));
    expect(at(const Offset(500, _barHeight - 4)), _near(b));
    expect(reported.last, _near(b));
    await _step(tester, () => wallpaper.debugIdle);

    // A tall window crops it left and right: the strip is the first band,
    // and of side-by-side colors only the two in the middle, as one color.
    view(tester, const Size(400, 800));
    wallpaper = await _wallpaper(
      tester,
      mode: WallpaperLayoutMode.window,
      image: columns,
    );
    await _step(tester, () async => wallpaper.setOverlay(0, persist: false));
    await tester.pumpWidget(
      _window(
        wallpaper: wallpaper,
        brightness: Brightness.dark,
        page: _Page.home,
      ),
    );
    await tester.pumpAndSettle();
    at = await _raster(tester);
    expect(at(const Offset(100, 24)), _near(b));
    expect(at(const Offset(300, 24)), _near(c));
    expect(
      reported.last,
      _near(
        Color.fromARGB(
          255,
          (_channel(b.r) + _channel(c.r)) ~/ 2,
          (_channel(b.g) + _channel(c.g)) ~/ 2,
          (_channel(b.b) + _channel(c.b)) ~/ 2,
        ),
        tolerance: 3,
      ),
    );
    // Resizing the window moves the strip.
    view(tester, const Size(800, 800));
    await tester.pumpAndSettle();
    expect(
      reported.last,
      _near(
        Color.fromARGB(
          255,
          (_channel(a.r) + _channel(b.r) + _channel(c.r) + _channel(d.r)) ~/ 4,
          (_channel(a.g) + _channel(b.g) + _channel(c.g) + _channel(d.g)) ~/ 4,
          (_channel(a.b) + _channel(b.b) + _channel(c.b) + _channel(d.b)) ~/ 4,
        ),
        tolerance: 3,
      ),
    );
    await _step(tester, () => wallpaper.debugIdle);
  });

  testWidgets('a native build reports nothing', (tester) async {
    debugVisualPlatformWeb = null;
    view(tester);
    final wallpaper = await _wallpaper(
      tester,
      mode: WallpaperLayoutMode.window,
    );
    for (final page in [_Page.home, _Page.terminal, _Page.connecting, null]) {
      await tester.pumpWidget(
        _window(wallpaper: wallpaper, brightness: Brightness.light, page: page),
      );
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(reported, kIsWeb ? isNotEmpty : isEmpty);
    await _step(tester, () => wallpaper.debugIdle);
  }, variant: TargetPlatformVariant.all(excluding: {TargetPlatform.fuchsia}));
}
