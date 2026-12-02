import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _desktopPlatforms = TargetPlatformVariant({
  TargetPlatform.linux,
  TargetPlatform.macOS,
  TargetPlatform.windows,
});

final _more = find.byKey(const ValueKey('workspace-more-tabs-button'));
final _scrollbar = find.byKey(const ValueKey('workspace-tab-scrollbar'));

List<WorkspaceTab> _tabs(int count) => [
  const WorkspaceTab(id: 'home', title: 'Hosts', isHome: true),
  for (var i = 0; i < count; i++)
    WorkspaceTab(id: 'session-$i', title: 'Session $i'),
];

ScrollableState _strip(WidgetTester tester) => tester.state<ScrollableState>(
  find.descendant(
    of: find.byType(WorkspaceTabBar),
    matching: find.byType(Scrollable),
  ),
);

void main() {
  testWidgets(
    'the next close button stays under the mouse until it leaves the bar',
    variant: _desktopPlatforms,
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(940, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final tabs = _tabs(5);
      final closed = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WorkspaceTabBar(
                tabs: tabs,
                selectedId: 'session-4',
                actions: const [Icon(Icons.search)],
                onSelect: (_) {},
                onClose: (id) => setState(() {
                  tabs.removeWhere((tab) => tab.id == id);
                  closed.add(id);
                }),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder chip(int i) => find.byKey(ValueKey('workspace-tab-session-$i'));
      Offset close(int i) => tester.getCenter(
        find.descendant(of: chip(i), matching: find.byType(IconButton)),
      );
      final width = tester.getSize(chip(0)).width;
      final point = close(1);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: point);
      for (final i in [1, 2, 3]) {
        expect(close(i), point);
        await mouse.down(point);
        await mouse.up();
        await tester.pumpAndSettle();
        expect(closed.last, 'session-$i');
      }
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.search)));
      await tester.pumpAndSettle();
      expect(tester.getSize(chip(0)).width, width);
      await mouse.moveTo(const Offset(400, 200));
      await tester.pumpAndSettle();
      expect(tester.getSize(chip(0)).width, greaterThan(width));
      await mouse.removePointer();
    },
  );

  testWidgets(
    'switcher stays available as the tab strip starts and stops overflowing',
    variant: _desktopPlatforms,
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(2400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var tabs = _tabs(10);
      late StateSetter update;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return WorkspaceTabBar(
                  tabs: tabs,
                  selectedId: 'session-0',
                  onSelect: (_) {},
                  onClose: (_) {},
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_more, findsOneWidget);
      expect(_scrollbar, findsNothing);
      expect(_strip(tester).position.maxScrollExtent, 0);

      await tester.binding.setSurfaceSize(const Size(640, 900));
      await tester.pumpAndSettle();
      expect(_more, findsOneWidget);
      expect(_strip(tester).position.maxScrollExtent, greaterThan(0));
      expect(
        find.descendant(of: _more, matching: find.byIcon(Icons.filter_none)),
        findsOneWidget,
      );
      await tester.tap(_more);
      await tester.pumpAndSettle();
      expect(find.byType(PopupMenuItem<String>), findsNWidgets(11));
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Session 0'));
      await tester.pumpAndSettle();

      // Three tabs still overflow at this width; two fit without scrolling.
      await tester.binding.setSurfaceSize(const Size(548, 900));
      update(() => tabs = _tabs(3));
      await tester.pumpAndSettle();
      expect(_more, findsOneWidget);
      expect(_strip(tester).position.maxScrollExtent, greaterThan(0));
      update(() => tabs = _tabs(2));
      await tester.pumpAndSettle();
      expect(_more, findsOneWidget);
      expect(_scrollbar, findsNothing);
      expect(_strip(tester).position.maxScrollExtent, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'menu selection scrolls the original tab into view without reordering',
    variant: _desktopPlatforms,
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(640, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var selected = 'session-0';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WorkspaceTabBar(
                tabs: _tabs(10),
                selectedId: selected,
                onSelect: (id) => setState(() => selected = id),
                onClose: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final last = find.byKey(const ValueKey('workspace-tab-session-9'));
      final first = find.byKey(const ValueKey('workspace-tab-session-0'));
      expect(_more, findsOneWidget);
      expect(
        tester.getRect(last).left,
        greaterThan(tester.getRect(_more).left),
      );
      await tester.tap(_more);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'Session 9'));
      await tester.pumpAndSettle();
      expect(selected, 'session-9');
      expect(_strip(tester).position.pixels, greaterThan(0));
      expect(tester.getRect(last).right, lessThan(tester.getRect(_more).left));
      expect(tester.getRect(first).left, lessThan(tester.getRect(last).left));

      for (final width in [800.0, 160.0, 2400.0]) {
        await tester.binding.setSurfaceSize(Size(width, 900));
        await tester.pumpAndSettle();
        expect(_more, findsOneWidget);
        if (width == 800) {
          expect(
            tester.getRect(last).right,
            lessThan(tester.getRect(_more).left),
          );
        }
        expect(tester.takeException(), isNull);
      }
      expect(_strip(tester).position.maxScrollExtent, 0);
    },
  );

  testWidgets(
    'closing tabs in a scrolled strip keeps the next close button in place',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final tabs = _tabs(8);
      var selected = 'session-7';
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.windows),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WorkspaceTabBar(
                tabs: tabs,
                selectedId: selected,
                onSelect: (_) {},
                onClose: (id) => setState(() {
                  tabs.removeWhere((tab) => tab.id == id);
                  selected = tabs.last.id;
                }),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final position = _strip(tester).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      final offset = position.pixels;
      expect(offset, greaterThan(0));
      Offset close(int i) => tester.getCenter(
        find.descendant(
          of: find.byKey(ValueKey('workspace-tab-session-$i')),
          matching: find.byType(IconButton),
        ),
      );
      final point = close(5);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: point);
      for (final i in [5, 6]) {
        expect(close(i), point);
        await mouse.down(point);
        await mouse.up();
        await tester.pumpAndSettle();
        expect(position.pixels, offset);
        expect(tabs.where((tab) => tab.id == 'session-$i'), isEmpty);
      }
      await mouse.moveTo(const Offset(300, 200));
      await tester.pumpAndSettle();
      expect(position.maxScrollExtent, lessThan(offset));
      await mouse.removePointer();
    },
  );

  testWidgets('Windows scrollbar supports mouse dragging and wheel scrolling', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(640, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.windows),
        home: Scaffold(
          body: WorkspaceTabBar(
            tabs: _tabs(10),
            selectedId: 'session-0',
            onSelect: (_) {},
            onClose: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(_scrollbar, findsOneWidget);
    final position = _strip(tester).position;
    final rect = tester.getRect(_scrollbar);
    final thumb = Offset(rect.left + 18, rect.bottom - 2);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: thumb);
    await tester.pumpAndSettle();
    await mouse.down(thumb);
    await mouse.moveBy(const Offset(100, 0));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0));
    await mouse.removePointer();

    position.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: rect.center,
        scrollDelta: const Offset(0, 100),
      ),
    );
    await tester.pumpAndSettle();
    expect(position.pixels, 100);

    await tester.binding.setSurfaceSize(const Size(2400, 900));
    await tester.pumpAndSettle();
    expect(_scrollbar, findsNothing);
    expect(_more, findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
