import 'dart:io';

import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/ui/app_notice.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

const _window = Size(1000, 700);

Future<BuildContext> _pump(
  WidgetTester tester, {
  Size size = _window,
  VoidCallback? onPageTap,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(locale: const Locale('en')),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomLeft,
          child: TextButton(
            key: const ValueKey('page_button'),
            onPressed: onPageTap,
            child: const Text('page'),
          ),
        ),
      ),
    ),
  );
  return tester.element(find.byKey(const ValueKey('page_button')));
}

void main() {
  testWidgets('a notice is a small card at the top right, not a bar across '
      'the foot of the window', (tester) async {
    var taps = 0;
    final context = await _pump(tester, onPageTap: () => taps++);
    AppNotices.of(context).show('Copied to the clipboard');
    await tester.pumpAndSettle();

    final card = tester.getRect(find.byType(AppNoticeCard));
    expect(card.right, closeTo(_window.width - 12, .01));
    expect(card.top, lessThan(80));
    expect(card.top, greaterThanOrEqualTo(40), reason: 'below the tab bar');
    expect(card.width, lessThanOrEqualTo(AppNoticeCard.maxWidth));
    expect(card.height, lessThan(44));
    expect(card.left, greaterThan(_window.width / 2));
    final text = tester.widget<Text>(find.text('Copied to the clipboard'));
    expect(text.style!.fontSize, 12.5);

    // The rest of the window stays in reach while it is up.
    await tester.tap(find.byKey(const ValueKey('page_button')));
    expect(taps, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long message wraps inside the card and a narrow window '
      'keeps it on screen', (tester) async {
    final context = await _pump(tester, size: const Size(300, 600));
    AppNotices.of(context).show(
      'The remote folder could not be listed because the connection was '
      'closed by the server while the transfer was still running.',
    );
    await tester.pumpAndSettle();
    final card = tester.getRect(find.byType(AppNoticeCard));
    expect(card.left, greaterThanOrEqualTo(12));
    expect(card.right, lessThanOrEqualTo(300 - 12 + .01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('it leaves by itself, and at once when clicked', (tester) async {
    final context = await _pump(tester);
    final notices = AppNotices.of(context);
    notices.show('First');
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('First'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.byType(AppNoticeCard), findsNothing);

    notices.show('Second', duration: const Duration(minutes: 1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Second'));
    await tester.pumpAndSettle();
    expect(find.byType(AppNoticeCard), findsNothing);
  });

  testWidgets('a repeated message is one card, keyed notices replace each '
      'other, and at most three are up', (tester) async {
    final context = await _pump(tester);
    final notices = AppNotices.of(context);
    notices
      ..show('Saved')
      ..show('Saved');
    await tester.pumpAndSettle();
    expect(find.text('Saved'), findsOneWidget);

    const key = ValueKey('import');
    notices
      ..show('Imported 1 record', key: key)
      ..show('Imported 2 records', key: key);
    await tester.pumpAndSettle();
    expect(find.text('Imported 1 record'), findsNothing);
    expect(find.byKey(key), findsOneWidget);

    notices
      ..show('Third')
      ..show('Fourth');
    await tester.pumpAndSettle();
    expect(find.byType(AppNoticeCard), findsNWidgets(AppNotices.maxVisible));
    expect(find.text('Saved'), findsNothing, reason: 'the oldest made room');
    // Newer notices are added below the ones already being read.
    expect(
      tester.getTopLeft(find.text('Fourth')).dy,
      greaterThan(tester.getTopLeft(find.text('Third')).dy),
    );

    notices.clear();
    await tester.pump();
    expect(find.byType(AppNoticeCard), findsNothing);
  });

  testWidgets('the action runs once and takes the notice down', (tester) async {
    final context = await _pump(tester);
    var opened = 0;
    AppNotices.of(context).show(
      'Clipboard access was denied',
      tone: AppNoticeTone.error,
      action: AppNoticeAction(label: 'Settings', onPressed: () => opened++),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppNoticeCard>(find.byType(AppNoticeCard)).tone,
      AppNoticeTone.error,
    );
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(find.byType(AppNoticeCard), findsNothing);
  });

  testWidgets('a notice held across an await still shows, above a dialog '
      'opened in between', (tester) async {
    await tester.binding.setSurfaceSize(_window);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    late BuildContext above;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(locale: const Locale('en')),
        // The app's window chrome wraps the Navigator in an overlay the
        // same way.
        builder: (context, child) => Overlay.wrap(
          child: Builder(
            builder: (context) {
              above = context;
              return child!;
            },
          ),
        ),
        home: const Scaffold(body: Text('page')),
      ),
    );
    final notices = AppNotices.maybeOf(above);
    expect(notices, isNotNull);
    final page = tester.element(find.text('page'));
    expect(AppNotices.of(page), same(notices));
    showDialog<void>(
      context: page,
      builder: (_) => const AlertDialog(title: Text('Dialog')),
    );
    await tester.pumpAndSettle();
    notices!.show('Done');
    await tester.pumpAndSettle();
    expect(find.text('Dialog'), findsOneWidget);
    // Hit-testable: the dialog's barrier is not over it.
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('Done'), findsNothing);
    expect(find.text('Dialog'), findsOneWidget);
  });

  testWidgets('without an overlay a notice is dropped, not thrown', (
    tester,
  ) async {
    late BuildContext bare;
    await tester.pumpWidget(
      Builder(
        builder: (context) {
          bare = context;
          return const SizedBox();
        },
      ),
    );
    expect(AppNotices.maybeOf(bare), isNull);
    AppNotices.of(bare)
      ..show('nowhere')
      ..clear();
    expect(tester.takeException(), isNull);
  });

  testWidgets('accessibility (screen readers, UI Automation, the MCP ui_* '
      'tools) gets the message, a dismiss action and the action as a button '
      'of its own; a notice about a tab carries that tab\'s mark', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final context = await _pump(tester);
    var shown = 0;
    AppNotices.of(context).show(
      'Laptop opened Build box here',
      action: AppNoticeAction(label: 'Show', onPressed: () => shown++),
      frame: 'tab-1',
    );
    await tester.pumpAndSettle();

    final message = find.bySemanticsLabel('Laptop opened Build box here');
    expect(message, findsOneWidget);
    expect(
      tester.getSemantics(message),
      isSemantics(
        label: 'Laptop opened Build box here',
        isLiveRegion: true,
        hasDismissAction: true,
        // A click on the card only takes it down: not offered as a button.
        hasTapAction: false,
        isButton: false,
      ),
    );
    final show = find.bySemanticsLabel('Show');
    expect(
      tester.getSemantics(show),
      isSemantics(label: 'Show', isButton: true, hasTapAction: true),
    );
    // For the MCP ui_* tools the notice belongs to tab-1's machine.
    expect(
      find.bySemanticsIdentifier(
        McpUiTag.encode(const [McpUiTag.frame('tab-1')]),
      ),
      findsOneWidget,
    );

    tester.semantics.tap(find.semantics.byLabel('Show'));
    await tester.pumpAndSettle();
    expect(shown, 1);
    expect(find.byType(AppNoticeCard), findsNothing);

    AppNotices.of(context).show('Copied to the clipboard');
    await tester.pumpAndSettle();
    expect(
      find.bySemanticsIdentifier(RegExp(RegExp.escape(McpUiTag.prefix))),
      findsNothing,
      reason: 'a notice about no tab is the application\'s own',
    );
    final dismiss = tester.getSemantics(
      find.bySemanticsLabel('Copied to the clipboard'),
    );
    dismiss.owner!.performAction(dismiss.id, SemanticsAction.dismiss);
    await tester.pumpAndSettle();
    expect(find.byType(AppNoticeCard), findsNothing);
    semantics.dispose();
  });

  testWidgets('a pointer already resting where a notice appears keeps it up; '
      'it leaves shortly after the pointer does', (tester) async {
    final context = await _pump(tester);
    final notices = AppNotices.of(context);
    const message = 'Laptop opened Build box here';
    // Where that notice shows.
    notices.show(message, duration: const Duration(minutes: 1));
    await tester.pumpAndSettle();
    final spot = tester.getCenter(find.byType(AppNoticeCard));
    notices.clear();
    await tester.pumpAndSettle();
    expect(find.byType(AppNoticeCard), findsNothing);

    // The pointer rests there before the notice comes and never moves.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: spot);
    addTearDown(mouse.removePointer);
    await tester.pump();
    notices.show(message, duration: const Duration(seconds: 8));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(find.text(message), findsOneWidget, reason: 'held by the pointer');

    await mouse.moveTo(const Offset(5, 690));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(message), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(AppNoticeCard), findsNothing);
  });

  test('no screen of the client shows a SnackBar any more', () {
    final offenders = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final source = entity.readAsStringSync();
      if (RegExp(r'\bshowSnackBar\(|\bSnackBar\(').hasMatch(source)) {
        offenders.add(entity.path);
      }
    }
    expect(offenders, isEmpty, reason: 'use AppNotices (ui/app_notice.dart)');
  });
}
