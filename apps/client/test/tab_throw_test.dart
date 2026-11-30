import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/tab_throw.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A window with one tab in its bar, at the top left like the real one.
Future<BuildContext> _pumpWindow(
  WidgetTester tester, {
  bool disableAnimations = false,
  bool accessibleNavigation = false,
}) async {
  tester.view.physicalSize = const Size(900, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  late BuildContext context;
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: disableAnimations,
          accessibleNavigation: accessibleNavigation,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (inner) {
            context = inner;
            return const Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: EdgeInsets.only(left: 150, top: 4),
                child: TabThrowAnchor(
                  id: 'tab-1',
                  child: SizedBox(
                    key: ValueKey('tab'),
                    width: 180,
                    height: 32,
                    child: ColoredBox(color: Colors.teal),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    ),
  );
  return context;
}

final _copy = find.byKey(const ValueKey('tab_throw_copy'));

/// The frame that inserts the copy, and the one its animation starts on.
Future<void> _begin(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

double _opacityOf(WidgetTester tester, Finder finder) => tester
    .widget<Opacity>(
      find.ancestor(of: finder, matching: find.byType(Opacity)).first,
    )
    .opacity;

double _tabOpacity(WidgetTester tester) => tester
    .widget<AnimatedOpacity>(
      find.ancestor(
        of: find.byKey(const ValueKey('tab')),
        matching: find.byType(AnimatedOpacity),
      ),
    )
    .opacity;

void main() {
  tearDown(() => TabThrow.leaving.value = const {});

  testWidgets(
    'the tab flies from its place over the edge it was dropped beyond, again and again while the other window starts, and is dimmed in the bar',
    (tester) async {
      final context = await _pumpWindow(tester);
      final tab = tester.getRect(find.byKey(const ValueKey('tab')));
      // Dropped to the right of the window, a little below the tab bar.
      final handle = TabThrow.start(
        context,
        tabId: 'tab-1',
        title: 'web-01',
        dropPosition: const Offset(1400, 260),
      );
      expect(TabThrow.leaving.value, {'tab-1'});
      await _begin(tester);
      await tester.pump(const Duration(milliseconds: 180));
      expect(_tabOpacity(tester), .35);
      expect(find.text('web-01'), findsOneWidget);
      final early = tester.getCenter(_copy);
      expect(
        (early - tab.center).distance,
        lessThan(40),
        reason: 'It leaves from where the tab is.',
      );
      // It leaves faster and faster.
      await tester.pump(const Duration(milliseconds: 340));
      final later = tester.getCenter(_copy);
      expect(later.dx, greaterThan(early.dx + 150), reason: 'To the right.');
      expect(later.dy, greaterThan(tab.center.dy), reason: 'Towards the drop.');
      // Over the edge: nothing of the copy is left on screen.
      await tester.pump(const Duration(milliseconds: 110));
      expect(_copy, findsNothing);
      // Still starting: after a moment it is thrown again.
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(_copy, findsOneWidget);
      expect(handle.moved, isNull);
      expect(TabThrow.leaving.value, {'tab-1'});

      // The other window shows the tab.
      handle.finish(moved: true);
      expect(TabThrow.leaving.value, isEmpty);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(_copy, findsNothing);
      expect(find.text('web-01'), findsNothing);
      // Nothing is left ticking.
      await tester.pump(const Duration(seconds: 3));
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets(
    'when the other window did not open the copy comes back and the tab stays dimmed until it landed',
    (tester) async {
      final context = await _pumpWindow(tester);
      final tab = tester.getRect(find.byKey(const ValueKey('tab')));
      final handle = TabThrow.start(
        context,
        tabId: 'tab-1',
        title: 'web-01',
        dropPosition: const Offset(450, 900),
      );
      await _begin(tester);
      await tester.pump(const Duration(milliseconds: 700));
      handle.finish(moved: false);
      expect(TabThrow.leaving.value, {'tab-1'});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final returning = tester.getCenter(_copy);
      expect(returning.dy, greaterThan(tab.center.dy + 40));
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        (tester.getCenter(_copy) - tab.center).distance,
        lessThan((returning - tab.center).distance),
        reason: 'It is on its way back.',
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(_copy, findsNothing);
      expect(TabThrow.leaving.value, isEmpty);
      await tester.pump(const Duration(milliseconds: 200));
      expect(_tabOpacity(tester), 1);
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets('sent from its menu the tab leaves to the right', (tester) async {
    final context = await _pumpWindow(tester);
    final handle = TabThrow.start(context, tabId: 'tab-1', title: 'web-01');
    await _begin(tester);
    await tester.pump(const Duration(milliseconds: 180));
    final early = tester.getCenter(_copy);
    await tester.pump(const Duration(milliseconds: 340));
    expect(tester.getCenter(_copy).dx, greaterThan(early.dx + 150));
    handle.finish(moved: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(_copy, findsNothing);
  });

  testWidgets('with animations off nothing moves: the copy waits at the edge', (
    tester,
  ) async {
    final context = await _pumpWindow(tester, disableAnimations: true);
    final handle = TabThrow.start(
      context,
      tabId: 'tab-1',
      title: 'web-01',
      dropPosition: const Offset(1400, 260),
    );
    await tester.pump();
    await tester.pump();
    final first = tester.getCenter(_copy);
    expect(first.dx, greaterThan(600));
    await tester.pump(const Duration(seconds: 2));
    expect(tester.getCenter(_copy), first);
    expect(tester.hasRunningAnimations, isFalse);
    handle.finish(moved: false);
    await tester.pump();
    expect(_copy, findsNothing);
    expect(TabThrow.leaving.value, isEmpty);
  });

  testWidgets('with a screen reader the copy only fades at the edge', (
    tester,
  ) async {
    final context = await _pumpWindow(tester, accessibleNavigation: true);
    final handle = TabThrow.start(
      context,
      tabId: 'tab-1',
      title: 'web-01',
      dropPosition: const Offset(1400, 260),
    );
    await _begin(tester);
    await tester.pump(const Duration(milliseconds: 310));
    final first = tester.getCenter(_copy);
    final strong = _opacityOf(tester, _copy);
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.getCenter(_copy), first, reason: 'No movement.');
    expect(_opacityOf(tester, _copy), lessThan(strong));
    handle.finish(moved: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(_copy, findsNothing);
  });

  testWidgets('a tab the bar cannot place still leaves, and finishing twice is harmless', (
    tester,
  ) async {
    final context = await _pumpWindow(tester);
    final handle = TabThrow.start(context, tabId: 'elsewhere', title: 'db');
    await _begin(tester);
    await tester.pump(const Duration(milliseconds: 200));
    expect(_copy, findsOneWidget);
    handle.finish(moved: true);
    handle.finish(moved: false);
    expect(handle.moved, isTrue);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(_copy, findsNothing);
    expect(TabThrow.leaving.value, isEmpty);
  });
}
