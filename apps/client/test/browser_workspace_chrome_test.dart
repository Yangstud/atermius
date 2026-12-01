// The workspace chrome per platform, native and in a browser: every desktop
// (Windows, macOS, Linux) shares the chrome of the Windows build, every touch
// device the chrome of the Android build.
//
// Runs in the VM, where the platform under test is a native build unless the
// debug flag stands in for a browser, and under `flutter test --platform
// chrome`, where it is a browser on that system.
import 'package:aterm_client/storage/terminal_keybar_store.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/terminal_keybar.dart';
import 'package:aterm_client/ui/workspace_status_bar.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

void main() {
  // The status bar and the keybar follow the device, so the platform is the
  // default target platform in these two groups: in the VM that is a native
  // build, under Chromium a browser on that system.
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

  group('terminal keybar', () {
    late MemoryTerminalKeybarStore store;
    setUp(() {
      store = MemoryTerminalKeybarStore();
      TerminalKeybarPreferences.debugInstance = TerminalKeybarPreferences(
        storeFactory: () => store,
      );
    });
    tearDown(() => TerminalKeybarPreferences.debugInstance = null);

    Widget harness(Terminal terminal, FocusNode focus) => MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            Expanded(
              child: TerminalView(
                terminal,
                key: const ValueKey('terminal'),
                focusNode: focus,
                autofocus: true,
                showKeyboardOnTap: !terminalTouchKeyboardOnDemand,
              ),
            ),
            TerminalKeybar(terminal: terminal, focusNode: focus),
          ],
        ),
      ),
    );

    testWidgets(
      'no desktop shows the keybar: the terminal fills the pane and keeps '
      'its input handler',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(900, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final terminal = Terminal();
        final original = terminal.inputHandler;
        final focus = FocusNode();
        addTearDown(focus.dispose);
        await tester.pumpWidget(harness(terminal, focus));
        await tester.pump();
        expect(find.text('Ctrl'), findsNothing);
        expect(tester.getSize(find.byType(TerminalKeybar)).height, 0);
        expect(
          tester.getRect(find.byKey(const ValueKey('terminal'))).bottom,
          600,
        );
        expect(terminal.inputHandler, same(original));
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.linux,
      }),
    );

    testWidgets(
      'touch devices show the keybar and its Ctrl applies to the next key',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(900, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final output = <String>[];
        final terminal = Terminal()..onOutput = output.add;
        final focus = FocusNode();
        addTearDown(focus.dispose);
        await tester.pumpWidget(harness(terminal, focus));
        await tester.pump();
        expect(find.text('Ctrl'), findsOneWidget);
        expect(
          tester.getSize(find.byType(TerminalKeybar)).height,
          greaterThanOrEqualTo(48),
        );
        // A browser has no on-demand keyboard: tapping the terminal types.
        expect(terminalTouchKeyboardOnDemand, !kIsWeb);
        await tester.tap(find.text('Ctrl'));
        await tester.pump();
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(text: 'c'),
        );
        await tester.pump();
        expect(output, ['\x03']);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );
  });
}
