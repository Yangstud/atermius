// The workspace tab bar and the window caption have no surface of their own:
// the window canvas, and a whole-window wallpaper with it, runs on behind
// them up to the top edge of the window. Above a terminal page the tab bar
// takes that page's color overlay instead of the window's.
import 'dart:ui' as ui;

import 'package:aterm_client/platform/fullscreen.dart';
import 'package:aterm_client/platform/window_chrome.dart';
import 'package:aterm_client/storage/wallpaper_store.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/fullscreen_tabs_peek.dart';
import 'package:aterm_client/ui/wallpaper.dart';
import 'package:aterm_client/ui/window_caption.dart';
import 'package:aterm_client/ui/workspace_controls.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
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
  Color? terminal,

  /// Adds an unselected tab and the workspace menu button.
  bool extras = false,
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
              terminalBackground: terminal,
              tabs: [
                const WorkspaceTab(id: 'hosts', title: 'Home', isHome: true),
                const WorkspaceTab(id: 'ssh', title: 'prod', isConnected: true),
                if (extras) const WorkspaceTab(id: 'idle', title: 'idle'),
              ],
              selectedId: 'ssh',
              onSelect: (_) {},
              onClose: (_) {},
              onSearch: () {},
              homeMenuActions: [
                if (extras) WorkspaceAction('new', 'New', Icons.add_rounded, () {}),
              ],
            ),
          Expanded(
            child: terminal == null
                ? const SizedBox.expand()
                : _TerminalPage(background: terminal),
          ),
        ],
      ),
    ),
  ),
);

/// What a terminal tab shows under the bar: the wallpaper under the
/// terminal's overlay, then the terminal's background at its opacity.
class _TerminalPage extends StatelessWidget {
  const _TerminalPage({required this.background});
  final Color background;

  @override
  Widget build(BuildContext context) => WallpaperTerminalBackdrop(
    child: ColoredBox(
      color: background.withValues(
        alpha: wallpaperTerminalBackgroundOpacity(context),
      ),
      child: const SizedBox.expand(),
    ),
  );
}

const _terminalBackground = Color(0xFF0F1425);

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

  Color titleColor(WidgetTester tester, String title) =>
      tester.widget<Text>(find.text(title)).style!.color!;

  for (final brightness in Brightness.values) {
    testWidgets('above a terminal the tab bar takes the terminal\'s color '
        'overlay and the dark palette (${brightness.name})', (tester) async {
      view(tester);
      mockChrome();
      final wallpaper = await _wallpaper(
        tester,
        mode: WallpaperLayoutMode.window,
      );
      final chrome = WindowChromeController(supported: true);
      addTearDown(chrome.dispose);
      Widget window(Color? terminal) => _window(
        wallpaper: wallpaper,
        chrome: chrome,
        brightness: brightness,
        tabs: true,
        terminal: terminal,
        extras: true,
      );

      // The window's overlay, as on Home.
      await tester.pumpWidget(window(null));
      await tester.pumpAndSettle();
      final app = AppPalette.of(tester.element(find.byType(Scaffold)));
      final dark = AppPalette.resolve(app.scheme, Brightness.dark);
      final bar = tester.getRect(navBar);
      final tab = tester.getRect(find.byKey(const ValueKey('workspace-tab-idle')));
      final gap = Offset(tab.right + 120, bar.center.dy);
      final windowOverlay = (await _raster(tester))(gap);
      expect(titleColor(tester, 'idle'), app.muted);
      final tabElement = tester.element(
        find.byKey(const ValueKey('workspace-tab-ssh')),
      );

      await tester.pumpWidget(window(_terminalBackground));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(WorkspaceTabBar),
          matching: find.byKey(const ValueKey('wallpaper_terminal_bar')),
        ),
        findsOneWidget,
      );
      final at = await _raster(tester);
      // One surface with the terminal below it, edge to edge.
      final page = at(Offset(gap.dx, bar.bottom + 60));
      expect(page, isNot(windowOverlay));
      expect(at(gap), page);
      expect(at(Offset(gap.dx, bar.top + 1)), page);
      expect(at(Offset(gap.dx, bar.bottom - 1)), page);
      expect(at(Offset(tab.center.dx, bar.bottom - 1)), page);
      // The surface is dark in both themes; labels use the dark palette.
      expect(page.computeLuminance(), lessThan(.05));
      expect(titleColor(tester, 'idle'), dark.muted);
      expect(titleColor(tester, 'prod'), dark.text);
      for (final ink in [dark.text, dark.muted]) {
        expect(_contrast(ink, page), greaterThanOrEqualTo(4.5));
      }
      final selected = tester.getRect(
        find.byKey(const ValueKey('workspace-tab-ssh')),
      );
      expect(
        at(Offset(selected.right - 30, selected.top + 3)),
        dark.surfaceSoft,
      );
      // Buttons too: the search button takes its color from the theme it
      // is drawn in, the menu button from the bar's palette.
      for (final icon in [Icons.search_rounded, Icons.menu_rounded]) {
        final found = find.byIcon(icon);
        final color =
            tester.widget<Icon>(found).color ??
            IconTheme.of(tester.element(found)).color!;
        expect(_contrast(color, page), greaterThanOrEqualTo(4.5), reason: '$icon');
      }
      // The tabs were not rebuilt from scratch for it.
      expect(
        tester.element(find.byKey(const ValueKey('workspace-tab-ssh'))),
        same(tabElement),
      );

      // A menu opened from the bar keeps the app theme.
      await tester.tap(
        find.byKey(const ValueKey('workspace-tab-idle')),
        buttons: kSecondaryButton,
      );
      await tester.pumpAndSettle();
      final item = find.byWidgetPredicate((w) => w is PopupMenuEntry);
      expect(item, findsWidgets);
      expect(Theme.of(tester.element(item.first)).brightness, brightness);
      await tester.tapAt(const Offset(5, 395));
      await tester.pumpAndSettle();

      // Back on a page that is not a terminal: the window's overlay again.
      await tester.pumpWidget(window(null));
      await tester.pumpAndSettle();
      expect((await _raster(tester))(gap), windowOverlay);
      expect(titleColor(tester, 'idle'), app.muted);
      expect(tester.takeException(), isNull);
      await tester.runAsync(
        () => wallpaper.debugIdle.timeout(const Duration(seconds: 10)),
      );
    });

    testWidgets('above a terminal the tab bar stays the plain canvas without '
        'a window wallpaper (${brightness.name})', (tester) async {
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
            terminal: _terminalBackground,
            extras: true,
          ),
        );
        await tester.pumpAndSettle();
        final palette = AppPalette.of(tester.element(find.byType(Scaffold)));
        expect(
          find.byKey(const ValueKey('wallpaper_terminal_bar')),
          findsNothing,
          reason: '$mode',
        );
        final bar = tester.getRect(navBar);
        final tab = tester.getRect(
          find.byKey(const ValueKey('workspace-tab-idle')),
        );
        final at = await _raster(tester);
        expect(
          at(Offset(tab.right + 120, bar.center.dy)),
          palette.background,
          reason: '$mode',
        );
        expect(titleColor(tester, 'idle'), palette.muted, reason: '$mode');
        await tester.runAsync(
          () => wallpaper.debugIdle.timeout(const Duration(seconds: 10)),
        );
      }
    });
  }

  testWidgets('darkAppThemeOf builds the dark theme of the same scheme once', (
    tester,
  ) async {
    late ThemeData first, second, fromDark;
    Widget app(Brightness brightness, void Function(BuildContext) read) =>
        MaterialApp(
          theme: buildAppTheme(brightness: brightness, accent: AppAccent.values.last),
          home: Builder(
            builder: (context) {
              read(context);
              return const SizedBox();
            },
          ),
        );
    await tester.pumpWidget(
      app(Brightness.light, (context) {
        first = darkAppThemeOf(context);
        second = darkAppThemeOf(context);
      }),
    );
    expect(first.brightness, Brightness.dark);
    expect(second, same(first));
    expect(
      first.extension<AppPalette>(),
      AppPalette.resolve(AppAccent.values.last, Brightness.dark),
    );
    await tester.pumpWidget(
      app(Brightness.dark, (context) => fromDark = darkAppThemeOf(context)),
    );
    await tester.pumpAndSettle();
    expect(fromDark.brightness, Brightness.dark);
  });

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
