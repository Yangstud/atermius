// The browser entry page paints before Flutter can supply ThemeData.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/ui/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

String _css(Color color) =>
    '#${color.toARGB32().toRadixString(16).substring(2)}';

void main() {
  test('browser startup colors match every Windows app palette', () {
    final script = File('web/startup-theme.js').readAsStringSync();
    final table = RegExp(
      r'const palettes = (\{.*?\n  \});',
      dotAll: true,
    ).firstMatch(script)![1]!;
    final expected = {
      for (final brightness in Brightness.values)
        brightness.name: {
          for (final accent in AppAccent.values)
            accent.code: _colorsFor(brightness, accent),
        },
    };
    expect(jsonDecode(table), expected);

    // A record without a scheme, or none at all, starts on the default one.
    final code = defaultAppAccent.code;
    expect(script, contains("colon < 0 ? '$code'"));
    expect(script, contains(': scheme.$code;'));
    final defaults = expected['dark']![code]!;
    final manifest = jsonDecode(File('web/manifest.json').readAsStringSync());
    expect(manifest['background_color'], defaults.first);
    expect(manifest['theme_color'], defaults.first);
    final html = File('web/index.html').readAsStringSync();
    expect(html, contains('name="theme-color" content="${defaults.first}"'));
    for (final (i, role) in [
      'background',
      'text',
      'progress',
      'warning',
    ].indexed) {
      expect(html, contains('--app-$role: ${defaults[i]};'));
    }
  });

  // Browsers tint their own bar above the page with the first theme-color
  // tag. The page shell owns it: it starts on the theme background and moves
  // to what the running app reports along its top edge (a wallpaper under its
  // overlay, the terminal overlay, a covering page), so a theme change can
  // neither lose that color nor leave a stale one behind.
  test('the page shell keeps theme-color on the reported top surface', () {
    final script = File('web/startup-theme.js').readAsStringSync();
    final bridge = File('lib/storage/app_theme_store_web.dart')
        .readAsStringSync();
    expect(bridge, contains("'atermius:top-surface'"));
    expect(script, contains("addEventListener('atermius:top-surface'"));
    // The engine appends its own tag (#flutterweb-theme) to the end of
    // <head>; the shell's must stay the first one in the document.
    final html = File('web/index.html').readAsStringSync();
    expect('name="theme-color"'.allMatches(html), hasLength(1));
    expect(
      html,
      contains('<meta id="atermius-theme-color" name="theme-color"'),
    );

    final ProcessResult node;
    try {
      node = Process.runSync('node', [
        '-e',
        _shellHarness,
        File('web/startup-theme.js').absolute.path,
      ]);
    } on ProcessException {
      markTestSkipped('node is not installed; the script was not run');
      return;
    }
    expect(node.exitCode, 0, reason: '${node.stderr}');
    String background(Brightness brightness, AppAccent accent) =>
        _colorsFor(brightness, accent).first;
    final light = background(Brightness.light, defaultAppAccent);
    final dark = background(Brightness.dark, defaultAppAccent);
    final rose = background(Brightness.dark, AppAccent.rose);
    final result = jsonDecode('${node.stdout}') as Map<String, dynamic>;
    // Safari 26 tints its toolbars from the body's background, not from
    // theme-color: the body takes the same color at every step.
    expect(result['bodyDiffers'], isEmpty);
    expect(
      html,
      contains(
        'body { background: var(--app-top-surface, var(--app-background)); }',
      ),
    );
    expect(result['themeColor'], {
      'startup': light,
      'terminal over a wallpaper': '#101424',
      'theme changed under it': '#101424',
      'back on the canvas': dark,
      'connection panel': '#14181d',
      'not a color': dark,
      'short form': dark,
      'system theme turns light': light,
      'surface with the system theme': '#776697',
      'system theme turns dark under it': '#776697',
      'canvas of another scheme': rose,
    });
  });

  // An iPhone or iPad home-screen app cannot be told at run time which color
  // its status text has. `default` keeps the page below the status bar and
  // lets the system choose text that is readable on the bar; with
  // `black-translucent` the text is always white, over the near-white canvas
  // of the light theme too. The Flutter web engine reports no safe-area
  // insets, so the page cannot draw that strip itself.
  test('the home-screen web app keeps a readable status bar', () {
    final html = File('web/index.html').readAsStringSync();
    expect(
      html,
      contains(
        '<meta name="apple-mobile-web-app-status-bar-style" content="default">',
      ),
    );
    expect(html, isNot(contains('viewport-fit')));
  });
}

/// Runs startup-theme.js (argv[1]) against the few page objects it uses and
/// prints the theme-color after each step, and the steps after which the
/// body's color (--app-top-surface) is not that same color.
const _shellHarness = r"""
const listeners = {};
const media = { matches: true, addEventListener: (_, f) => { media.change = f; } };
const meta = { content: '' };
const properties = {};
globalThis.document = {
  documentElement: {
    style: { setProperty: (name, value) => { properties[name] = value; } },
  },
  getElementById: (id) => (id === 'atermius-theme-color' ? meta : null),
};
globalThis.localStorage = { getItem: () => 'light' };
globalThis.window = {
  matchMedia: () => media,
  addEventListener: (type, f) => { listeners[type] = f; },
};
require(process.argv[1]);
const seen = {};
const bodyDiffers = [];
const step = (name, type, detail) => {
  if (type === 'system') { media.matches = detail; media.change(); }
  else if (type) listeners[type]({ detail });
  seen[name] = meta.content;
  if (properties['--app-top-surface'] !== meta.content) bodyDiffers.push(name);
};
step('startup');
step('terminal over a wallpaper', 'atermius:top-surface', '#101424');
step('theme changed under it', 'atermius:app-theme', 'dark:ocean');
step('back on the canvas', 'atermius:top-surface', null);
step('connection panel', 'atermius:top-surface', '#14181d');
step('not a color', 'atermius:top-surface', 'url(x)');
step('short form', 'atermius:top-surface', '#fff');
listeners['atermius:app-theme']({ detail: 'system' });
step('system theme turns light', 'system', false);
step('surface with the system theme', 'atermius:top-surface', '#776697');
step('system theme turns dark under it', 'system', true);
listeners['atermius:top-surface']({ detail: null });
step('canvas of another scheme', 'atermius:app-theme', 'dark:rose');
process.stdout.write(JSON.stringify({ themeColor: seen, bodyDiffers }));
""";

List<String> _colorsFor(Brightness brightness, AppAccent accent) {
  final theme = buildAppTheme(
    platform: TargetPlatform.windows,
    brightness: brightness,
    accent: accent,
  );
  final palette = theme.extension<AppPalette>()!;
  return [
    palette.background,
    palette.text,
    palette.accentText,
    palette.orange,
  ].map(_css).toList();
}
