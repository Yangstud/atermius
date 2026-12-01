import 'dart:ui' as ui;

import 'package:aterm_client/ui/ios_native/ios_session_switcher.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:aterm_client/ui/workspace_tab_preview.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
