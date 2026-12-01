import 'dart:async';

import 'package:aterm_client/platform/window_chrome.dart';
import 'package:aterm_client/ui/session_workspace.dart';
import 'package:aterm_client/ui/visual_platform.dart';
import 'package:aterm_client/ui/window_caption.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:aterm_client/ui/app_density.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('atermius/window_chrome');
Map<String, Object?> state({bool maximized = false, bool focused = true}) => {
  'enabled': true,
  'maximized': maximized,
  'minimized': false,
  'focused': focused,
};
Future<void> native(MethodCall call) async {
  final done = Completer<void>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(call),
        (_) => done.complete(),
      );
  await done.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'enable' || call.method == 'getState') {
            return state();
          }
          return null;
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );
  testWidgets(
    'caption controls invoke own-window commands and follow native maximize state',
    (tester) async {
      final controller = WindowChromeController(supported: true);
      await tester.pumpWidget(
        MaterialApp(
          home: WindowsWindowChrome(
            controller: controller,
            child: const Scaffold(body: Text('Workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final command in ['minimize', 'maximize', 'close']) {
        await tester.tap(find.byKey(ValueKey('window_caption_$command')));
        await tester.pump();
      }
      expect(calls.map((c) => c.method), [
        'enable',
        'minimize',
        'toggleMaximize',
        'close',
      ]);
      expect(calls.every((c) => c.arguments == null), isTrue);
      await native(MethodCall('stateChanged', state(maximized: true)));
      await tester.pump();
      expect(find.byTooltip('Restore'), findsOneWidget);
      expect(find.byTooltip('Maximize'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );
  testWidgets('native window focus changes only the outline', (tester) async {
    final controller = WindowChromeController(supported: true);
    final theme = buildAppTheme();
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (context, child) => WindowsWindowChrome(
          controller: controller,
          title: 'Workspace',
          child: child!,
        ),
        home: const Scaffold(body: TextField()),
      ),
    );
    await tester.pumpAndSettle();

    final outline = find.byKey(const ValueKey('window_focus_outline'));
    final title = find.text('Workspace');
    final input = find.byType(TextField);
    final minimize = find.byKey(const ValueKey('window_caption_minimize'));
    final glyph = find.descendant(
      of: minimize,
      matching: find.byType(CustomPaint),
    );
    final inputRect = tester.getRect(input);
    final titleStyle = tester.widget<Text>(title).style;
    expect(
      tester.getRect(outline),
      tester.getRect(find.byType(WindowsWindowChrome)),
    );
    final outlineDecoration = tester.widget<DecoratedBox>(outline).decoration;
    expect(
      (outlineDecoration as BoxDecoration).border,
      Border.all(color: theme.colorScheme.primary, width: 2),
    );
    expect(tester.renderObject(glyph), paints..line(color: Colors.white));
    await tester.enterText(input, 'retained');

    await native(MethodCall('stateChanged', state(focused: false)));
    await tester.pump();
    expect(outline, findsNothing);
    expect(tester.getRect(input), inputRect);
    expect(find.text('retained'), findsOneWidget);
    expect(tester.widget<Text>(title).style, titleStyle);
    expect(tester.renderObject(glyph), paints..line(color: Colors.white));

    await native(MethodCall('stateChanged', {...state(), 'minimized': true}));
    await tester.pump();
    expect(outline, findsNothing);

    await native(
      MethodCall('stateChanged', {...state(), 'customFrame': false}),
    );
    await tester.pump();
    expect(outline, findsOneWidget);
    expect(minimize, findsNothing);
    expect(find.text('retained'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });
  testWidgets('Windows split panes show a focus border without a dimmer', (
    tester,
  ) async {
    final chrome = WindowChromeController(supported: true);
    final workspace = SessionWorkspaceController()..activate('a');
    workspace.split('b', 'a', SessionSplitEdge.right);
    addTearDown(chrome.dispose);
    addTearDown(workspace.dispose);
    final theme = buildAppTheme(platform: TargetPlatform.windows);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        builder: (_, child) =>
            WindowsWindowChrome(controller: chrome, child: child!),
        home: Scaffold(
          body: SessionWorkspaceView(
            controller: workspace,
            terminalBuilder: (_, id) =>
                Center(child: TextField(key: ValueKey('input-$id'))),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final focusBorder = Border.all(color: theme.colorScheme.primary, width: 2);
    void expectPane(String id, {required bool focused}) {
      final foreground = find.descendant(
        of: find.byKey(ValueKey('session-pane-$id')),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is DecoratedBox &&
              widget.position == DecorationPosition.foreground,
        ),
      );
      final decoration =
          tester.widget<DecoratedBox>(foreground).decoration as BoxDecoration;
      expect(decoration.color, isNull);
      expect(decoration.border, focused ? focusBorder : isNull);
    }

    expectPane('a', focused: false);
    expectPane('b', focused: true);
    final input = find.byKey(const ValueKey('input-a'));
    final bounds = tester.getRect(input);
    await tester.tap(input);
    await tester.enterText(input, 'Draft');
    await tester.pump();
    expectPane('a', focused: true);
    expectPane('b', focused: false);

    await native(MethodCall('stateChanged', state(focused: false)));
    await tester.pump();
    expectPane('a', focused: false);
    expectPane('b', focused: false);
    expect(find.byKey(const ValueKey('window_focus_outline')), findsNothing);
    expect(tester.getRect(input), bounds);
    expect(find.text('Draft'), findsOneWidget);

    await native(MethodCall('stateChanged', state()));
    await tester.pump();
    expectPane('a', focused: true);
    expectPane('b', focused: false);
    expect(find.byKey(const ValueKey('window_focus_outline')), findsOneWidget);

    workspace.remove('b');
    await tester.pump();
    expectPane('a', focused: false);
    expect(find.text('Draft'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  // Every desktop marks the selected pane of a split like the Windows build,
  // native or in a browser. Touch devices dim the unselected panes instead.
  group('split pane selection', () {
    tearDown(() => debugVisualPlatformWeb = null);

    Future<SessionWorkspaceController> pumpSplit(
      WidgetTester tester,
      ThemeData theme,
      WindowChromeController chrome,
    ) async {
      final workspace = SessionWorkspaceController()..activate('a');
      workspace.split('b', 'a', SessionSplitEdge.right);
      addTearDown(chrome.dispose);
      addTearDown(workspace.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          builder: (_, child) =>
              WindowsWindowChrome(controller: chrome, child: child!),
          home: Scaffold(
            body: SessionWorkspaceView(
              controller: workspace,
              terminalBuilder: (_, id) =>
                  Center(child: TextField(key: ValueKey('input-$id'))),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return workspace;
    }

    BoxDecoration foregroundOf(WidgetTester tester, String id) =>
        tester
                .widget<DecoratedBox>(
                  find.descendant(
                    of: find.byKey(ValueKey('session-pane-$id')),
                    matching: find.byWidgetPredicate(
                      (widget) =>
                          widget is DecoratedBox &&
                          widget.position == DecorationPosition.foreground,
                    ),
                  ),
                )
                .decoration
            as BoxDecoration;

    for (final platform in [TargetPlatform.macOS, TargetPlatform.linux]) {
      testWidgets(
        'native ${platform.name} split panes show the Windows focus border '
        'without a dimmer',
        (tester) async {
          debugVisualPlatformWeb = false;
          final theme = buildAppTheme(platform: platform);
          final border = Border.all(color: theme.colorScheme.primary, width: 2);
          await pumpSplit(tester, theme, WindowChromeController(supported: true));
          // These runners keep the system title bar.
          final systemFrame = {...state(), 'customFrame': false};
          await native(MethodCall('stateChanged', systemFrame));
          await tester.pump();
          void expectPane(String id, {required bool focused}) {
            final decoration = foregroundOf(tester, id);
            expect(decoration.color, isNull);
            expect(decoration.border, focused ? border : isNull);
          }

          expectPane('a', focused: false);
          expectPane('b', focused: true);
          await tester.tap(find.byKey(const ValueKey('input-a')));
          await tester.pump();
          expectPane('a', focused: true);
          expectPane('b', focused: false);

          await native(
            MethodCall('stateChanged', {...systemFrame, 'focused': false}),
          );
          await tester.pump();
          expectPane('a', focused: false);
          expectPane('b', focused: false);
          await native(MethodCall('stateChanged', systemFrame));
          await tester.pump();
          expectPane('a', focused: true);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    for (final platform in [
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    ]) {
      testWidgets(
        'a browser on ${platform.name} shows the focus border without a '
        'dimmer',
        (tester) async {
          debugVisualPlatformWeb = true;
          final theme = buildAppTheme(
            platform: platform,
            brightness: Brightness.light,
          );
          final border = Border.all(color: theme.colorScheme.primary, width: 2);
          // A page has no window chrome: nothing reports focus, and the
          // selected pane keeps its border.
          final workspace = await pumpSplit(
            tester,
            theme,
            WindowChromeController(supported: false),
          );
          void expectPane(String id, {required bool focused}) {
            final decoration = foregroundOf(tester, id);
            expect(decoration.color, isNull);
            expect(decoration.border, focused ? border : isNull);
          }

          expectPane('a', focused: false);
          expectPane('b', focused: true);
          await tester.tap(find.byKey(const ValueKey('input-a')));
          await tester.pump();
          expectPane('a', focused: true);
          expectPane('b', focused: false);
          expect(
            find.byKey(const ValueKey('windows_window_caption')),
            findsNothing,
          );
          expect(calls, isEmpty);

          workspace.remove('b');
          await tester.pump();
          expectPane('a', focused: false);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      for (final web in [false, true]) {
        testWidgets(
          '${web ? 'a browser on' : 'native'} ${platform.name} dims the '
          'unselected panes and draws no border',
          (tester) async {
            debugVisualPlatformWeb = web;
            for (final brightness in Brightness.values) {
              final theme = buildAppTheme(
                platform: platform,
                brightness: brightness,
              );
              final veil = theme.extension<AppPalette>()!.background
                  .withValues(alpha: brightness == Brightness.dark ? .3 : .26);
              await pumpSplit(
                tester,
                theme,
                WindowChromeController(supported: false),
              );
              void expectPane(String id, {required bool selected}) {
                final decoration = foregroundOf(tester, id);
                expect(decoration.border, isNull);
                expect(
                  decoration.color,
                  selected ? veil.withValues(alpha: 0) : veil,
                );
              }

              expectPane('a', selected: false);
              expectPane('b', selected: true);
              await tester.tap(find.byKey(const ValueKey('input-a')));
              await tester.pumpAndSettle();
              expectPane('a', selected: true);
              expectPane('b', selected: false);
              await tester.pumpWidget(const SizedBox.shrink());
            }
          },
        );
      }
    }
  });
  testWidgets(
    'Linux window outline follows window activation',
    (tester) async {
      final binding = tester.binding;
      final controller = WindowChromeController(supported: false);
      addTearDown(controller.dispose);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) =>
              WindowsWindowChrome(controller: controller, child: child!),
          home: const Scaffold(),
        ),
      );
      final outline = find.byKey(const ValueKey('window_focus_outline'));
      expect(outline, findsOneWidget);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(outline, findsNothing);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(outline, findsOneWidget);
      expect(calls, isEmpty);
    },
    variant: const TargetPlatformVariant({TargetPlatform.linux}),
    // The GTK window's outline: a page in a browser on Linux has none.
    skip: kIsWeb,
  );
  testWidgets('caption above Navigator supports drag and rounded window menu', (
    tester,
  ) async {
    final controller = WindowChromeController(supported: true);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        builder: (context, child) =>
            WindowsWindowChrome(controller: controller, child: child!),
        home: const Scaffold(),
      ),
    );
    await tester.pumpAndSettle();
    final area = find.byKey(const ValueKey('window_caption_drag_area'));
    await tester.drag(area, const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'beginDrag'), hasLength(1));
    final point = tester.getCenter(area);
    await tester.tapAt(point);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(point);
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'toggleMaximize'), hasLength(1));
    await tester.tapAt(point, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('Minimize'), findsOneWidget);
    final menuMaterial = tester
        .widgetList<Material>(find.byType(Material))
        .where((m) => m.shape is RoundedRectangleBorder)
        .last;
    // A menu is a block: the density's block radius, no outline.
    expect(
      (menuMaterial.shape! as RoundedRectangleBorder).borderRadius,
      BorderRadius.circular(
        AppDensity.of(tester.element(find.text('Minimize'))).radiusLg,
      ),
    );
    expect(
      (menuMaterial.shape! as RoundedRectangleBorder).side,
      BorderSide.none,
    );
    await tester.tap(find.text('Minimize'));
    await tester.pumpAndSettle();
    expect(calls.where((c) => c.method == 'minimize'), hasLength(1));
    expect(calls.where((c) => c.method == 'showSystemMenu'), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });
  testWidgets(
    'navigation owns the sole controls and preserves content across frame changes',
    (tester) async {
      final controller = WindowChromeController(supported: true);
      final embedded = ValueNotifier<bool>(true);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          builder: (context, child) => WindowsWindowChrome(
            controller: controller,
            navigationState: embedded,
            navigationEmbedded: () => embedded.value,
            child: child!,
          ),
          home: Scaffold(
            body: Column(
              children: [
                ValueListenableBuilder<bool>(
                  valueListenable: embedded,
                  builder: (_, enabled, _) => enabled
                      ? WorkspaceTabBar(
                          tabs: const [
                            WorkspaceTab(id: 'home', title: 'Hosts', isHome: true),
                          ],
                          selectedId: 'home',
                          onSelect: (_) {},
                          onClose: (_) {},
                          actions: [
                            IconButton(
                              onPressed: () {},
                              icon: const Icon(Icons.more_horiz),
                            ),
                          ],
                        )
                      : const SizedBox.shrink(),
                ),
                const TextField(key: ValueKey('retained_input')),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final nav = find.byKey(const ValueKey('workspace_navigation_bar'));
      final minimize = find.byKey(const ValueKey('window_caption_minimize'));
      expect(
        find.byKey(const ValueKey('windows_window_caption')),
        findsNothing,
      );
      expect(minimize, findsOneWidget);
      expect(tester.getCenter(minimize).dy, tester.getCenter(nav).dy);
      // Runner without a metric: the documented fallback, not the old 48.
      expect(
        tester.getSize(nav).height,
        WindowBarMetrics.fallbackCaptionHeight,
      );
      expect(find.text('Atermius'), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('retained_input')),
        'keep typed value',
      );
      embedded.value = false;
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('windows_window_caption')),
        findsOneWidget,
      );
      expect(minimize, findsOneWidget);
      expect(find.text('keep typed value'), findsOneWidget);
      embedded.value = true;
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('windows_window_caption')),
        findsNothing,
      );
      expect(find.text('keep typed value'), findsOneWidget);
      await tester.binding.setSurfaceSize(const Size(360, 480));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getRect(minimize).right, lessThanOrEqualTo(360));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.binding.setSurfaceSize(null);
      embedded.dispose();
      controller.dispose();
    },
  );
  // A desktop browser draws the dense bar of the Windows window, without the
  // parts that belong to a window; a touch browser keeps the Android bar.
  group('bar metrics', () {
    tearDown(() => debugVisualPlatformWeb = null);

    Future<void> pumpBar(
      WidgetTester tester,
      TargetPlatform platform,
      WindowChromeController chrome,
    ) async {
      addTearDown(chrome.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(platform: platform),
          builder: (context, child) =>
              WindowsWindowChrome(controller: chrome, child: child!),
          home: Scaffold(
            body: Column(
              children: [
                WorkspaceTabBar(
                  tabs: const [
                    WorkspaceTab(id: 'home', title: 'Hosts', isHome: true),
                    WorkspaceTab(id: 'a', title: 'Alpha', isConnected: true),
                  ],
                  selectedId: 'a',
                  onSelect: (_) {},
                  onClose: (_) {},
                  onSearch: () {},
                  actions: [
                    IconButton(
                      key: const ValueKey('bar_action'),
                      onPressed: () {},
                      icon: const Icon(Icons.more_horiz),
                    ),
                  ],
                ),
                const Expanded(child: SizedBox.expand()),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    final nav = find.byKey(const ValueKey('workspace_navigation_bar'));
    final tab = find.byKey(const ValueKey('workspace-tab-a'));
    final action = find.byKey(const ValueKey('bar_action'));
    final search = find.byKey(const ValueKey('workspace_host_search_button'));

    void expectNoWindowParts() {
      expect(
        find.byKey(const ValueKey('windows_window_caption')),
        findsNothing,
      );
      for (final id in ['minimize', 'maximize', 'close']) {
        expect(find.byKey(ValueKey('window_caption_$id')), findsNothing);
      }
      expect(
        find.byKey(const ValueKey('window_caption_drag_area')),
        findsNothing,
      );
    }

    for (final platform in [
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    ]) {
      testWidgets(
        'a browser on ${platform.name} draws the dense Windows bar without '
        'window buttons',
        (tester) async {
          debugVisualPlatformWeb = true;
          await pumpBar(
            tester,
            platform,
            WindowChromeController(supported: false),
          );
          const height = WindowBarMetrics.fallbackCaptionHeight;
          expect(tester.getSize(nav).height, height);
          // The bar is the first row of the page: no strip above it.
          expect(tester.getRect(nav).top, 0);
          expect(tester.getSize(tab).height, height - 8);
          // Square buttons as tall as the bar, the last one on the edge.
          expect(tester.getSize(action), const Size(42, height));
          expect(tester.getSize(search), const Size(42, height));
          expect(tester.getRect(search).right, tester.getRect(nav).right);
          expectNoWindowParts();
          expect(calls, isEmpty);

          // Large text grows the bar instead of clipping the label.
          tester.platformDispatcher.textScaleFactorTestValue = 2;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tester.pumpAndSettle();
          expect(tester.getSize(nav).height, greaterThan(height));
          expect(tester.takeException(), isNull);
        },
      );
    }

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets(
        'a browser on ${platform.name} keeps the 48 px touch bar',
        (tester) async {
          debugVisualPlatformWeb = true;
          await pumpBar(
            tester,
            platform,
            WindowChromeController(supported: false),
          );
          expect(tester.getSize(nav).height, 48);
          expect(tester.getSize(tab).height, 32);
          expectNoWindowParts();
        },
      );
    }

    testWidgets('native windows keep their own bar metrics', (tester) async {
      debugVisualPlatformWeb = false;
      // macOS: the unified title bar. Linux, and Windows with the system
      // frame: the title bar is the system's, the bar below is touch-sized.
      for (final (platform, height) in [
        (TargetPlatform.macOS, WindowBarMetrics.macosCaptionHeight),
        (TargetPlatform.linux, 48.0),
        (TargetPlatform.windows, 48.0),
        (TargetPlatform.android, 48.0),
        (TargetPlatform.iOS, 48.0),
      ]) {
        await pumpBar(
          tester,
          platform,
          WindowChromeController(supported: false),
        );
        expect(tester.getSize(nav).height, height, reason: platform.name);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  });
  test('close guard handshakes, deduplicates requests and preserves a hidden engine', () async {
    final controller = WindowChromeController(supported: true);
    final entered = Completer<void>();
    final leave = Completer<void>();
    var requests = 0;
    await controller.setCloseGuard(() async {
      requests++;
      entered.complete();
      await leave.future;
      await controller.hide();
    });
    expect(calls.last.method, 'enableCloseGuard');
    expect(calls.last.arguments, {'enabled': true});
    final first = native(const MethodCall('closeRequested'));
    await entered.future;
    await native(const MethodCall('closeRequested'));
    expect(requests, 1);
    leave.complete();
    await first;
    expect(calls.last.method, 'hide');
    await controller.show();
    await controller.closeNow();
    expect(
      calls.map((c) => c.method),
      containsAllInOrder(['hide', 'show', 'closeNow']),
    );
    await controller.setCloseGuard(null);
    expect(calls.last.arguments, {'enabled': false});
    controller.dispose();
  });
  testWidgets(
    'unsupported and missing native runners retain their original child',
    (tester) async {
      final unsupported = WindowChromeController(supported: false);
      await tester.pumpWidget(
        MaterialApp(
          home: WindowsWindowChrome(
            controller: unsupported,
            child: const Text('Original'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Original'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('windows_window_caption')),
        findsNothing,
      );
      expect(calls, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      unsupported.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (_) async => throw MissingPluginException(),
          );
      final missing = WindowChromeController(supported: true);
      await tester.pumpWidget(
        MaterialApp(
          home: WindowsWindowChrome(
            controller: missing,
            child: const Text('Fallback'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Fallback'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('windows_window_caption')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      missing.dispose();
    },
  );
  test('malformed native state cannot change window state', () async {
    final controller = WindowChromeController(supported: true);
    await controller.start();
    var changes = 0;
    controller.addListener(() => changes++);
    await native(MethodCall('stateChanged', state()));
    expect(changes, 0);
    await native(
      const MethodCall('stateChanged', {
        'enabled': true,
        'maximized': 'invalid',
      }),
    );
    expect(controller.state.enabled, isTrue);
    expect(controller.state.maximized, isFalse);
    controller.dispose();
  });
  test(
    'failed close guard preserves engine and dispose disables delegation',
    () async {
      final controller = WindowChromeController(supported: true);
      await controller.setCloseGuard(
        () async => throw StateError('cleanup failed'),
      );
      await native(const MethodCall('closeRequested'));
      expect(calls.any((c) => c.method == 'closeNow'), isFalse);
      controller.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(calls.last.method, 'enableCloseGuard');
      expect(calls.last.arguments, {'enabled': false});
    },
  );
}
