import 'package:aterm_client/ui/app_density.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/visual_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() {
    debugVisualPlatformWeb = null;
    debugTouchFirstBrowser = null;
  });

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

  test('a touch-first browser is drawn as Android whatever it reports', () {
    // Chrome on a large Android tablet asks for the desktop site by default
    // and then reports Linux; a Chromebook in tablet mode does the same.
    debugVisualPlatformWeb = true;
    debugTouchFirstBrowser = true;
    for (final platform in const [
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
      TargetPlatform.android,
      TargetPlatform.iOS,
    ]) {
      expect(visualPlatformFor(platform), TargetPlatform.android);
      expect(isDesktopClassPlatform(platform), isFalse, reason: '$platform');
    }

    // A native build never asks the browser.
    debugVisualPlatformWeb = false;
    expect(isTouchFirstBrowser, isFalse);
    expect(visualPlatformFor(TargetPlatform.linux), TargetPlatform.linux);
    expect(isDesktopClassPlatform(TargetPlatform.linux), isTrue);

    // A desktop browser with a mouse keeps the Windows look.
    debugVisualPlatformWeb = true;
    debugTouchFirstBrowser = false;
    expect(visualPlatformFor(TargetPlatform.linux), TargetPlatform.windows);
    expect(isDesktopClassPlatform(TargetPlatform.macOS), isTrue);
  });

  test('a touch-first browser takes the touch proportions', () {
    AppDensityProfile profile(ThemeData theme) =>
        theme.extension<AppDensity>()!.profile;

    // Native builds and desktop browsers: as before.
    debugVisualPlatformWeb = false;
    expect(
      profile(buildAppTheme(platform: TargetPlatform.windows)),
      AppDensityProfile.windows,
    );
    expect(
      profile(buildAppTheme(platform: TargetPlatform.linux)),
      AppDensityProfile.compact,
    );
    expect(
      profile(buildAppTheme(platform: TargetPlatform.android)),
      AppDensityProfile.touch,
    );
    debugVisualPlatformWeb = true;
    debugTouchFirstBrowser = false;
    for (final platform in const [
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    ]) {
      expect(
        profile(buildAppTheme(platform: platform)),
        AppDensityProfile.compact,
        reason: '$platform',
      );
    }
    expect(
      profile(buildAppTheme(platform: TargetPlatform.iOS)),
      AppDensityProfile.touch,
    );

    // A tablet that asks for the desktop site reports Linux.
    debugTouchFirstBrowser = true;
    final tablet = buildAppTheme(platform: TargetPlatform.linux);
    expect(profile(tablet), AppDensityProfile.touch);
    expect(tablet.visualDensity, VisualDensity.standard);
    // The real platform is kept for behavior.
    expect(tablet.platform, TargetPlatform.linux);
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

    // Explicit, so the test reads the same in the VM and in a real browser.
    debugVisualPlatformWeb = false;
    await tester.pumpWidget(app());
    expect(visual, TargetPlatform.macOS);
    expect(desktop, isTrue);

    debugVisualPlatformWeb = true;
    debugTouchFirstBrowser = false;
    await tester.pumpWidget(KeyedSubtree(key: UniqueKey(), child: app()));
    expect(isBrowserVisual, isTrue);
    expect(visual, TargetPlatform.windows);
    expect(desktop, isTrue);
  });
}
