// The workspace chrome per platform, native and in a browser: every desktop
// (Windows, macOS, Linux) shares the chrome of the Windows build, every touch
// device the chrome of the Android build.
//
// Runs in the VM, where the platform under test is a native build unless the
// debug flag stands in for a browser, and under `flutter test --platform
// chrome`, where it is a browser on that system.
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/workspace_status_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // The status bar follows the device, so the platform is the default target
  // platform here: in the VM that is a native build, under Chromium a browser
  // on that system.
  group('workspace status bar', () {
    final bar = find.byKey(const ValueKey('workspace_status_bar'));

    Future<void> pump(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: const Scaffold(
            body: Column(
              children: [
                Expanded(child: SizedBox.expand(key: ValueKey('page'))),
                WorkspaceStatusBar(
                  status: 'SSH connected',
                  detail: 'ops@edge.example.test',
                  sessionCount: 1,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'no desktop shows the status bar: the page runs to the bottom edge',
      (tester) async {
        await pump(tester);
        expect(bar, findsNothing);
        expect(find.text('SSH connected'), findsNothing);
        // The widget keeps its slot and takes no space: no empty strip.
        expect(tester.getSize(find.byType(WorkspaceStatusBar)).height, 0);
        expect(tester.getRect(find.byKey(const ValueKey('page'))).bottom, 600);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.linux,
      }),
    );

    testWidgets(
      'touch devices keep the status bar',
      (tester) async {
        await pump(tester);
        expect(tester.getSize(bar).height, 28);
        expect(find.text('SSH connected'), findsOneWidget);
        expect(find.text('1 SSH'), findsOneWidget);
        expect(tester.getRect(bar).bottom, 600);
        expect(tester.getRect(find.byKey(const ValueKey('page'))).bottom, 572);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );
  });
}
