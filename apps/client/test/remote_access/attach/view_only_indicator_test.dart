// The "View only" pill on a remote terminal pane (design §9): shown only
// while the tab is view-only, Take control asks for the lease, a busy lease
// asks before taking over, and errors go to AppNotices.
import 'package:aterm_client/remote_access/attach/remote_pane_state.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/ui/app_notice.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/session_workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/l10n_fixture.dart';

Future<void> _pump(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(locale: const Locale('en')),
      home: const Scaffold(
        body: RemoteViewOnlyIndicator(
          sessionId: 'tab-1',
          child: SizedBox.expand(child: Text('terminal')),
        ),
      ),
    ),
  );
}

void main() {
  useAppLocaleFixture('en');
  setUp(RemoteTerminalPanes.instance.reset);
  tearDown(RemoteTerminalPanes.instance.reset);

  testWidgets('hidden unless the tab is view-only', (tester) async {
    await _pump(tester);
    expect(find.text('View only'), findsNothing);
    RemoteTerminalPanes.instance.setViewOnly(
      'tab-1',
      RemoteViewOnlyState(takeControl: ({takeover = false}) async {}),
    );
    await tester.pump();
    expect(find.text('View only'), findsOneWidget);
    expect(find.text('terminal'), findsOneWidget);
    RemoteTerminalPanes.instance.setViewOnly('tab-1', null);
    await tester.pump();
    expect(find.text('View only'), findsNothing);
  });

  testWidgets('Take control; a busy lease is taken over only after '
      'confirming', (tester) async {
    final calls = <bool>[];
    RemoteTerminalPanes.instance.setViewOnly(
      'tab-1',
      RemoteViewOnlyState(
        takeControl: ({takeover = false}) async {
          calls.add(takeover);
          if (!takeover) {
            throw const RemoteAccessException(RemoteErrorCode.controlBusy);
          }
        },
      ),
    );
    await _pump(tester);
    await tester.tap(find.text('Take control'));
    await tester.pumpAndSettle();
    expect(calls, [false]);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(calls, [false]);

    await tester.tap(find.text('Take control'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Take over'));
    await tester.pumpAndSettle();
    expect(calls, [false, false, true]);
  });

  testWidgets('other failures become a notice', (tester) async {
    RemoteTerminalPanes.instance.setViewOnly(
      'tab-1',
      RemoteViewOnlyState(
        takeControl: ({takeover = false}) async =>
            throw const RemoteAccessException(RemoteErrorCode.linkClosed),
      ),
    );
    await _pump(tester);
    await tester.tap(find.text('Take control'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(AppNoticeCard), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });
}
