// What a real browser builds on each operating system: nothing is
// Apple-styled, and a Mac or iPhone browser gets the theme of the Windows or
// Android one, while ThemeData.platform stays the real platform.
//
// Needs the real kIsWeb, so it runs in a browser only:
//   flutter test --platform chrome test/web_apple_style_test.dart
// test/apple_style_browser_test.dart pins the same rules in the VM through
// debugVisualPlatformWeb, next to what the native Apple builds keep.
@TestOn('browser')
library;

import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/ui/app_density.dart';
import 'package:aterm_client/ui/app_motion.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/apple_hig.dart';
import 'package:aterm_client/ui/host_search_field.dart';
import 'package:aterm_client/ui/settings_scaffold.dart';
import 'package:aterm_client/ui/surfaces.dart';
import 'package:aterm_client/ui/visual_platform.dart';
import 'package:flutter/cupertino.dart' show CupertinoPageTransition;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _platforms = [
  TargetPlatform.windows,
  TargetPlatform.macOS,
  TargetPlatform.linux,
  TargetPlatform.android,
  TargetPlatform.iOS,
];

final _sections = [
  SettingsSection(
    id: 'one',
    title: 'One',
    icon: Icons.dashboard,
    description: 'First',
    builder: (_) => const Text('first page'),
  ),
];

/// What the probe page of one browser shows; equal for two browsers that are
/// drawn alike.
typedef _Look = ({
  bool apple,
  Type blockShape,
  IconData more,
  double titleLeft,
  double switchTrackHeight,
  int switchTrackColor,
  Type settingsLeading,
  bool searchWell,
  int cupertinoPageTransitions,
});

Future<_Look> _look(WidgetTester tester, ThemeData theme) async {
  final navigator = GlobalKey<NavigatorState>();
  final controller = TextEditingController();
  addTearDown(controller.dispose);
  late BuildContext inner;
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      navigatorKey: navigator,
      localizationsDelegates: AppLocalizationSetup.delegates,
      supportedLocales: AppLocalizationSetup.locales,
      theme: theme,
      scrollBehavior: const AppleScrollBehavior(),
      home: Scaffold(
        appBar: AppBar(title: const Text('Title')),
        body: Builder(
          builder: (context) {
            inner = context;
            return Column(
              children: [
                appSwitchListTile(
                  context,
                  value: true,
                  onChanged: (_) {},
                  title: const Text('switch'),
                ),
                HostSearchField(
                  fieldKey: const ValueKey('search'),
                  controller: controller,
                  onChanged: (_) {},
                  onConnect: (_) {},
                ),
                Expanded(child: SettingsScaffold(sections: _sections)),
              ],
            );
          },
        ),
      ),
    ),
  );
  await tester.pump();

  double? trackHeight;
  int? trackColor;
  expect(
    find.byType(Switch),
    paints..something((method, arguments) {
      if (method != #drawRRect) return false;
      trackHeight = (arguments[0] as RRect).height;
      trackColor = (arguments[1] as Paint).color.toARGB32();
      return true;
    }),
  );
  final look = (
    apple: isAppleContext(inner),
    blockShape: appBlockShape(inner, 16).runtimeType,
    more: appMoreIcon(inner),
    titleLeft: tester.getTopLeft(find.text('Title')).dx,
    switchTrackHeight: trackHeight!,
    switchTrackColor: trackColor!,
    settingsLeading: tester
        .widget<ListTile>(find.byKey(const ValueKey('settings_category_one')))
        .leading
        .runtimeType,
    searchWell: find
        .descendant(
          of: find.byType(HostSearchField),
          matching: find.byType(AnimatedContainer),
        )
        .evaluate()
        .isNotEmpty,
    cupertinoPageTransitions: await () async {
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('second')),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final count = find.byType(CupertinoPageTransition).evaluate().length;
      await tester.pumpAndSettle();
      return count;
    }(),
  );
  await tester.pumpWidget(const SizedBox.shrink());
  return look;
}

void main() {
  test('this run is a real browser', () {
    expect(kIsWeb, isTrue);
    expect(debugVisualPlatformWeb, isNull);
    expect(isBrowserVisual, isTrue);
  });

  test('a browser theme differs from that of its reference system only in '
      'ThemeData.platform', () {
    for (final platform in _platforms) {
      final visual = visualPlatformFor(platform);
      for (final brightness in Brightness.values) {
        expect(
          buildAppTheme(
            platform: platform,
            brightness: brightness,
          ).copyWith(platform: visual),
          buildAppTheme(platform: visual, brightness: brightness),
          reason: '$platform $brightness',
        );
      }
    }
  });

  for (final platform in _platforms) {
    testWidgets('a browser on ${platform.name} is not Apple-styled', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        final visual = visualPlatformFor(platform);
        expect(isApplePlatform(visual), isFalse);
        expect(isAppleStyled(platform), isFalse);

        final theme = buildAppTheme();
        // Behavior keeps reading the real platform.
        expect(theme.platform, platform);
        expect(theme.splashFactory, isNot(same(NoSplash.splashFactory)));
        expect(theme.cardTheme.shape, isA<RoundedRectangleBorder>());
        expect(theme.dialogTheme.shape, isA<RoundedRectangleBorder>());
        expect(theme.popupMenuTheme.shape, isA<RoundedRectangleBorder>());
        expect(
          theme.filledButtonTheme.style?.shape?.resolve(const {}),
          isA<RoundedRectangleBorder>(),
        );
        expect(theme.elevatedButtonTheme.style?.shape, isNull);
        expect(theme.switchTheme.splashRadius, isNull);
        expect(theme.switchTheme.overlayColor, isNull);
        expect(theme.appBarTheme.centerTitle, isFalse);
        expect(
          theme.pageTransitionsTheme.builders[platform],
          isA<AppPageTransitionsBuilder>(),
        );

        final look = await _look(tester, theme);
        expect(look.apple, isFalse);
        expect(look.blockShape, RoundedRectangleBorder);
        expect(look.more, Icons.more_vert);
        expect(look.settingsLeading, Icon);
        expect(look.searchWell, isFalse);
        expect(look.cupertinoPageTransitions, 0);
        // The Material switch shape (the Cupertino one is 31 high), in the
        // app accent.
        expect(look.switchTrackHeight, 32);
        expect(
          look.switchTrackColor,
          theme.extension<AppPalette>()!.accent.toARGB32(),
        );

        // The browser of the reference system builds the same page.
        debugDefaultTargetPlatformOverride = visual;
        final reference = await _look(tester, buildAppTheme());
        expect(look, reference);
        expect(
          theme.extension<AppDensity>(),
          buildAppTheme().extension<AppDensity>(),
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('scrolling stays that of the real system', (tester) async {
    for (final platform in _platforms) {
      debugDefaultTargetPlatformOverride = platform;
      try {
        late ScrollPhysics physics;
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(platform),
            theme: buildAppTheme(),
            scrollBehavior: const AppleScrollBehavior(),
            home: Builder(
              builder: (context) {
                physics = ScrollConfiguration.of(context)
                    .getScrollPhysics(context);
                return const SizedBox.shrink();
              },
            ),
          ),
        );
        expect(
          physics is BouncingScrollPhysics,
          isApplePlatform(platform),
          reason: '$platform',
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });
}
