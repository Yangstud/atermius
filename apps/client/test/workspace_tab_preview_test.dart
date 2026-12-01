import 'dart:ui' as ui;

import 'package:aterm_client/ui/ios_native/ios_session_switcher.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:aterm_client/ui/workspace_tab_preview.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

const tabs = [
  WorkspaceTab(id: 'home', title: 'Home', isHome: true),
  WorkspaceTab(id: 'a', title: 'Alpha'),
  WorkspaceTab(id: 'b', title: 'Beta'),
];
final preview = find.byKey(const ValueKey('workspace-tab-window-preview'));

void main() {
  testWidgets(
    'hover shows the outgoing window and only a click switches tabs',
    variant: TargetPlatformVariant.all(),
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var selected = 'b';
      final selections = <String>[];
      final viewport = GlobalKey<WorkspacePreviewViewportState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => Column(
                children: [
                  WorkspaceTabBar(
                    tabs: tabs,
                    selectedId: selected,
                    previewBuilder: (_, id) =>
                        viewport.currentState!.preview(id, () => null),
                    onSelect: (id) => update(() {
                      selected = id;
                      selections.add(id);
                    }),
                    onClose: (_) {},
                  ),
                  Expanded(
                    child: WorkspacePreviewViewport(
                      key: viewport,
                      scope: 'profile',
                      selectedId: selected,
                      tabIds: const {'home', 'a', 'b'},
                      groups: const [],
                      child: ColoredBox(
                        color: selected == 'b' ? Colors.red : Colors.blue,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('workspace-tab-a')));
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('workspace-more-tabs-button'));
      await tester.tap(button);
      await tester.pumpAndSettle();
      final item = find.byKey(const ValueKey('workspace-tab-preview-target-b'));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getCenter(item));
      await tester.pump(const Duration(milliseconds: 100));
      expect(preview, findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(preview, findsOneWidget);
      expect(selections, ['a']);
      final image = tester
          .widget<RawImage>(
            find.descendant(of: preview, matching: find.byType(RawImage)),
          )
          .image!;
      final bytes = await tester.runAsync(
        () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
      );
      expect(bytes!.getUint8(0), (Colors.red.toARGB32() >> 16) & 0xff);
      expect(bytes.getUint8(2), Colors.red.toARGB32() & 0xff);

      await mouse.moveTo(const Offset(2, 690));
      await tester.pump();
      expect(preview, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(selections, ['a']);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await mouse.moveTo(tester.getCenter(item));
      await tester.pump(const Duration(milliseconds: 300));
      await mouse.down(tester.getCenter(item));
      await mouse.up();
      await tester.pumpAndSettle();
      expect(selections, ['a', 'b']);
      expect(preview, findsNothing);
      await mouse.removePointer();
    },
  );

  testWidgets(
    'an open preview clears when its tab closes or its workspace locks',
    (tester) async {
      final viewport = GlobalKey<WorkspacePreviewViewportState>();
      late StateSetter update;
      String? scope = 'profile';
      var open = true;
      var selected = 'b';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return Column(
                  children: [
                    WorkspaceTabPreviewTarget(
                      title: 'Beta',
                      preview: (_) =>
                          viewport.currentState!.preview('b', () => null)!,
                      child: const Text('Hover here'),
                    ),
                    Expanded(
                      child: WorkspacePreviewViewport(
                        key: viewport,
                        scope: scope,
                        selectedId: selected,
                        tabIds: {'a', if (open) 'b'},
                        groups: const [],
                        child: const ColoredBox(
                          color: Colors.red,
                          child: SizedBox.expand(),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(4, 400));
      for (final closeTab in [true, false]) {
        update(() {
          scope = 'profile';
          open = true;
          selected = 'b';
        });
        await tester.pump();
        update(() => selected = 'a');
        await tester.pump();
        await mouse.moveTo(tester.getCenter(find.text('Hover here')));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(RawImage), findsOneWidget);
        update(() {
          if (closeTab) {
            open = false;
          } else {
            scope = null;
          }
        });
        await tester.pumpAndSettle();
        expect(find.byType(RawImage), findsNothing);
        await mouse.moveTo(const Offset(4, 400));
        await tester.pump();
      }
      await mouse.removePointer();
    },
  );

  for (final nativeSheet in [false, true]) {
    testWidgets(
      'holding a ${nativeSheet ? "native iOS" : "compact"} row previews until release',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(360, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final selections = <String>[];
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              platform: nativeSheet
                  ? TargetPlatform.iOS
                  : TargetPlatform.android,
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  Widget content(BuildContext context, String id) =>
                      Text('Window $id');
                  return nativeSheet
                      ? TextButton(
                          onPressed: () => showIosSessionSwitcher(
                            context,
                            sessions: tabs,
                            selectedId: 'a',
                            onSelect: selections.add,
                            onClose: (_) {},
                            previewBuilder: content,
                          ),
                          child: const Text('Open'),
                        )
                      : WorkspaceTabBar(
                          tabs: tabs,
                          selectedId: 'a',
                          onSelect: selections.add,
                          onClose: (_) {},
                          previewBuilder: content,
                        );
                },
              ),
            ),
          ),
        );
        await tester.tap(
          nativeSheet
              ? find.text('Open')
              : find.byKey(const ValueKey('workspace-tab-list-button')),
        );
        await tester.pumpAndSettle();
        final item = find.byKey(
          ValueKey(nativeSheet ? 'ios_switcher_item_b' : 'workspace-tab-b'),
        );
        final finger = await tester.startGesture(tester.getCenter(item));
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
        expect(find.text('Window b'), findsOneWidget);
        expect(selections, isEmpty);
        await finger.up();
        await tester.pumpAndSettle();
        expect(preview, findsNothing);
        expect(selections, isEmpty);
        await tester.tap(item);
        await tester.pumpAndSettle();
        expect(selections, ['b']);
      },
    );
  }

  testWidgets(
    'Home alone has no tab switcher; the first session tab brings it',
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }),
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1100, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final switcher = find.byKey(const ValueKey('workspace-more-tabs-button'));
      Widget bar(List<WorkspaceTab> tabs) => MaterialApp(
        home: Scaffold(
          body: WorkspaceTabBar(
            tabs: tabs,
            selectedId: 'home',
            onSelect: (_) {},
            onClose: (_) {},
          ),
        ),
      );
      await tester.pumpWidget(bar([tabs.first]));
      expect(switcher, findsNothing);
      await tester.pumpWidget(bar(tabs.take(2).toList()));
      expect(switcher, findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('keys typed during a preview reach no session, and the selected '
      'one has the focus again once the switcher closes', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1100, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final viewport = GlobalKey<WorkspacePreviewViewportState>();
    final session = FocusNode(debugLabel: 'selected session');
    addTearDown(session.dispose);
    final typed = <LogicalKeyboardKey>[];
    final selections = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        home: Scaffold(
          body: Column(
            children: [
              WorkspaceTabBar(
                tabs: tabs,
                selectedId: 'a',
                previewBuilder: (_, id) => viewport.currentState!.preview(
                  id,
                  () => Text('Window $id'),
                ),
                onSelect: selections.add,
                onClose: (_) {},
              ),
              Expanded(
                child: WorkspacePreviewViewport(
                  key: viewport,
                  scope: 'profile',
                  selectedId: 'a',
                  tabIds: const {'home', 'a', 'b'},
                  groups: const [],
                  child: Focus(
                    focusNode: session,
                    autofocus: true,
                    onKeyEvent: (_, event) {
                      if (event is KeyDownEvent) typed.add(event.logicalKey);
                      return KeyEventResult.handled;
                    },
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(session.hasPrimaryFocus, isTrue);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(500, 500));
    final switcher = tester.getCenter(
      find.byKey(const ValueKey('workspace-more-tabs-button')),
    );
    await mouse.moveTo(switcher);
    await mouse.down(switcher);
    await mouse.up();
    await tester.pumpAndSettle();
    await mouse.moveTo(
      tester.getCenter(
        find.byKey(const ValueKey('workspace-tab-preview-target-b')),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Window b'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(typed, isEmpty);
    expect(session.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Window b'), findsNothing);
    expect(selections, isEmpty);
    expect(session.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
    expect(typed, [LogicalKeyboardKey.keyQ]);
    await mouse.removePointer();
  });

  testWidgets('previews never rebuild the page; hovering across the rows '
      'shows only where the pointer rests', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1100, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final viewport = GlobalKey<WorkspacePreviewViewportState>();
    final many = [
      tabs.first,
      for (var i = 0; i < 8; i++) WorkspaceTab(id: 's$i', title: 'Session $i'),
    ];
    var built = 0;
    var selected = 's0';
    late StateSetter update;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Column(
                children: [
                  WorkspaceTabBar(
                    tabs: many,
                    selectedId: selected,
                    previewBuilder: (_, id) =>
                        viewport.currentState!.preview(id, () => null),
                    onSelect: (id) => setState(() => selected = id),
                    onClose: (_) {},
                  ),
                  Expanded(
                    child: WorkspacePreviewViewport(
                      key: viewport,
                      scope: 'profile',
                      selectedId: selected,
                      tabIds: {for (final tab in many) tab.id},
                      groups: const [],
                      child: _Session(onInit: () => built++),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    final state = tester.state(find.byType(_Session));
    for (final id in ['s1', 's2', 's0']) {
      update(() => selected = id);
      await tester.pump();
    }
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(500, 600));
    final switcher = tester.getCenter(
      find.byKey(const ValueKey('workspace-more-tabs-button')),
    );
    await mouse.moveTo(switcher);
    await mouse.down(switcher);
    await mouse.up();
    await tester.pumpAndSettle();
    // Sweeping over every row faster than the dwell shows nothing.
    for (final tab in many) {
      await mouse.moveTo(
        tester.getCenter(
          find.byKey(ValueKey('workspace-tab-preview-target-${tab.id}')),
        ),
      );
      await tester.pump(const Duration(milliseconds: 60));
      expect(preview, findsNothing);
    }
    // Resting shows the row under the pointer, the selected one included.
    for (final id in ['s1', 's0', 's2']) {
      await mouse.moveTo(
        tester.getCenter(
          find.byKey(ValueKey('workspace-tab-preview-target-$id')),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(preview, findsOneWidget, reason: id);
      expect(find.byType(RawImage), findsOneWidget, reason: id);
    }
    await mouse.moveTo(const Offset(500, 600));
    await tester.pump();
    expect(preview, findsNothing);
    expect(tester.state(find.byType(_Session)), same(state));
    expect(built, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await mouse.removePointer();
  });

  testWidgets(
    'a background terminal that changed since it was left previews its '
    'screen as it is now',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final viewport = GlobalKey<WorkspacePreviewViewportState>();
      final terminals = {
        'a': Terminal()..write('alpha'),
        'b': Terminal()..write('first'),
      };
      var selected = 'b';
      late StateSetter update;
      Widget? live(String id) => unpaintedTabPreview(
        terminal: terminals[id],
        theme: TerminalThemes.defaultTheme,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return Column(
                  children: [
                    WorkspaceTabPreviewTarget(
                      title: 'Beta',
                      preview: (_) =>
                          viewport.currentState!.preview('b', () => live('b'))!,
                      child: const Text('Hover here'),
                    ),
                    Expanded(
                      child: WorkspacePreviewViewport(
                        key: viewport,
                        scope: 'profile',
                        selectedId: selected,
                        tabIds: const {'a', 'b'},
                        groups: const [],
                        contentState: (id) =>
                            workspaceTabPreviewState(terminal: terminals[id]),
                        child: ColoredBox(
                          color: selected == 'b' ? Colors.red : Colors.blue,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      update(() => selected = 'a');
      await tester.pump();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, 500));
      Future<void> hover() async {
        await mouse.moveTo(tester.getCenter(find.text('Hover here')));
        await tester.pump(const Duration(milliseconds: 300));
        expect(preview, findsOneWidget);
      }

      Future<void> leave() async {
        await mouse.moveTo(const Offset(400, 500));
        await tester.pump();
        expect(preview, findsNothing);
      }

      // Unchanged: the picture taken when it was left.
      await hover();
      expect(find.byType(RawImage), findsOneWidget);
      await leave();
      // Output arrived in the background: what the terminal shows now.
      terminals['b']!.write('\r\nsecond');
      await hover();
      expect(find.byType(RawImage), findsNothing);
      expect(find.textContaining('second'), findsOneWidget);
      await leave();
      await mouse.removePointer();
    },
  );

  testWidgets('a picture on screen is never disposed under it, also when the '
      'selection moves on while it shows', (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final viewport = GlobalKey<WorkspacePreviewViewportState>();
    var selected = 'a';
    late StateSetter update;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Column(
                children: [
                  WorkspaceTabPreviewTarget(
                    title: 'Alpha',
                    preview: (_) =>
                        viewport.currentState!.preview('a', () => null)!,
                    child: const Text('Hover here'),
                  ),
                  Expanded(
                    child: WorkspacePreviewViewport(
                      key: viewport,
                      scope: 'profile',
                      selectedId: selected,
                      tabIds: const {'a', 'b'},
                      groups: const [],
                      child: ColoredBox(
                        color: selected == 'a' ? Colors.red : Colors.blue,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(400, 500));
    // The selected tab previews a picture taken right now.
    await mouse.moveTo(tester.getCenter(find.text('Hover here')));
    await tester.pump(const Duration(milliseconds: 300));
    final shown = tester.widget<RawImage>(find.byType(RawImage)).image!;
    // Another tab is selected while it shows: a newer picture replaces it.
    update(() => selected = 'b');
    await tester.pump();
    expect(shown.debugDisposed, isFalse);
    tester.renderObject(find.byType(RawImage)).markNeedsPaint();
    await tester.pump();
    expect(tester.takeException(), isNull);
    // The preview lets go of it, then it is disposed.
    await tester.pump();
    await tester.pump();
    expect(find.byType(RawImage), findsNothing);
    expect(shown.debugDisposed, isTrue);
    await mouse.moveTo(const Offset(400, 500));
    await tester.pump();
    await mouse.removePointer();
  });

  testWidgets('a long press that the system cancels ends the preview', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final selections = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(
          body: WorkspaceTabBar(
            tabs: tabs,
            selectedId: 'a',
            onSelect: selections.add,
            onClose: (_) {},
            previewBuilder: (_, id) => Text('Window $id'),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('workspace-tab-list-button')));
    await tester.pumpAndSettle();
    final finger = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('workspace-tab-b'))),
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 80));
    expect(find.text('Window b'), findsOneWidget);
    await finger.cancel();
    await tester.pumpAndSettle();
    expect(find.text('Window b'), findsNothing);
    expect(selections, isEmpty);
    // The list is still open and a long press no longer opens the tab menu.
    expect(find.byKey(const ValueKey('workspace-tab-list')), findsOneWidget);
    expect(find.byType(PopupMenuItem<Object>), findsNothing);
  });
}

class _Session extends StatefulWidget {
  const _Session({required this.onInit});
  final VoidCallback onInit;
  @override
  State<_Session> createState() => _SessionState();
}

class _SessionState extends State<_Session> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) =>
      const ColoredBox(color: Colors.teal, child: SizedBox.expand());
}
