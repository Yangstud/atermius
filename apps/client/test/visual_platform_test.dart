import 'package:aterm_client/ui/visual_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => debugVisualPlatformWeb = null);

  test('a native build looks like its own platform', () {
    for (final platform in TargetPlatform.values) {
      expect(visualPlatformFor(platform, web: false), platform);
    }
  });

  test('a browser follows the reference build of its input class', () {
    const expected = {
      TargetPlatform.windows: TargetPlatform.windows,
      TargetPlatform.macOS: TargetPlatform.windows,
      TargetPlatform.linux: TargetPlatform.windows,
      TargetPlatform.android: TargetPlatform.android,
      TargetPlatform.iOS: TargetPlatform.android,
      TargetPlatform.fuchsia: TargetPlatform.fuchsia,
    };
    for (final platform in TargetPlatform.values) {
      final visual = visualPlatformFor(platform, web: true);
      expect(visual, expected[platform], reason: '$platform');
      // Themes are rebuilt from an already mapped platform.
      expect(visualPlatformFor(visual, web: true), visual);
      // The mapping never moves a platform to the other input class.
      expect(
        isDesktopClassPlatform(visual),
        isDesktopClassPlatform(platform),
        reason: '$platform',
      );
    }
  });

  testWidgets('the debug flag stands in for a browser', (tester) async {
    late TargetPlatform visual;
    late bool desktop;
    Widget app() => MaterialApp(
      theme: ThemeData(platform: TargetPlatform.macOS),
      home: Builder(
        builder: (context) {
          visual = visualPlatformOf(context);
          desktop = isDesktopClassContext(context);
          return const SizedBox.shrink();
        },
      ),
    );

    await tester.pumpWidget(app());
    expect(visual, TargetPlatform.macOS);
    expect(desktop, isTrue);

    debugVisualPlatformWeb = true;
    await tester.pumpWidget(KeyedSubtree(key: UniqueKey(), child: app()));
    expect(isBrowserVisual, isTrue);
    expect(visual, TargetPlatform.windows);
    expect(desktop, isTrue);
  });
}
