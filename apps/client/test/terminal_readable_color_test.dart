// What an AI client enters is drawn in rainbow colours made for a dark
// terminal. On a light terminal theme they must still be read: cells carry
// CellColor.adaptive and the terminal view draws each colour dark enough
// for the background it stands on, keeping its hue.
import 'dart:math' as math;

import 'package:aterm_client/domain/vault_preference.dart';
import 'package:aterm_client/mcp/mcp_activity.dart';
import 'package:aterm_client/ui/terminal_color_theme.dart';
import 'package:aterm_client/ui/terminal_palette_presets.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/src/ui/painter.dart';
import 'package:xterm/xterm.dart';

double _contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

double _linear(double c) =>
    c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

/// Chroma and hue (degrees) of [color] in OKLCH.
({double chroma, double hue}) _oklch(Color color) {
  final r = _linear(color.r), g = _linear(color.g), b = _linear(color.b);
  double root(double v) => math.pow(v, 1 / 3).toDouble();
  final l = root(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  final m = root(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  final s = root(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  final a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
  final bb = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
  return (
    chroma: math.sqrt(a * a + bb * bb),
    hue: (math.atan2(bb, a) * 180 / math.pi + 360) % 360,
  );
}

double _hueDistance(double a, double b) {
  final d = (a - b).abs() % 360;
  return d > 180 ? 360 - d : d;
}

Color _rgb(int value) => Color(value | 0xFF000000);

/// Every terminal background the application offers, by name.
Map<String, Color> _backgrounds() => {
  for (final choice in VaultTerminalThemeChoice.values)
    'built-in ${choice.name}': buildTerminalColorTheme(choice).background,
  for (final preset in terminalPalettePresetSpecs)
    preset.id: Color(preset.background),
};

TerminalPainter _painter(TerminalTheme theme) => TerminalPainter(
  theme: theme,
  textStyle: const TerminalStyle(),
  textScaler: TextScaler.noScaling,
);

void main() {
  test('on every terminal theme each rainbow colour reads (4.5:1 or more)', () {
    final backgrounds = _backgrounds();
    expect(backgrounds.length, greaterThan(20));
    expect(
      backgrounds.values.where((c) => c.computeLuminance() > 0.5),
      isNotEmpty,
      reason: 'light themes are offered',
    );
    for (final MapEntry(key: name, value: background) in backgrounds.entries) {
      for (final colour in McpActivity.rainbow) {
        final shown = readableOn(_rgb(colour), background);
        expect(
          _contrast(shown, background),
          greaterThanOrEqualTo(4.5),
          reason: '$name, ${colour.toRadixString(16)}',
        );
        expect(shown.a, 1.0);
      }
    }
  });

  test('on a dark theme the rainbow is drawn exactly as it is stored', () {
    for (final MapEntry(key: name, value: background)
        in _backgrounds().entries) {
      for (final colour in McpActivity.rainbow) {
        if (_contrast(_rgb(colour), background) < 4.5) continue;
        expect(
          readableOn(_rgb(colour), background).toARGB32() & 0xFFFFFF,
          colour,
          reason: name,
        );
      }
    }
    // The application's own dark theme needs no change at all.
    final dark = buildTerminalColorTheme(
      VaultTerminalThemeChoice.atermDark,
    ).background;
    for (final colour in McpActivity.rainbow) {
      expect(readableOn(_rgb(colour), dark).toARGB32() & 0xFFFFFF, colour);
    }
  });

  test('on a light theme it is still a rainbow: same hues, still colourful, '
      '24 different colours, never lighter than needed', () {
    final light = {
      for (final entry in _backgrounds().entries)
        if (entry.value.computeLuminance() > 0.5) entry.key: entry.value,
    };
    for (final MapEntry(key: name, value: background) in light.entries) {
      final shown = [
        for (final colour in McpActivity.rainbow)
          readableOn(_rgb(colour), background),
      ];
      expect(shown.map((c) => c.toARGB32()).toSet(), hasLength(24), reason: name);
      for (final (index, colour) in McpActivity.rainbow.indexed) {
        final before = _oklch(_rgb(colour)), after = _oklch(shown[index]);
        expect(
          _hueDistance(before.hue, after.hue),
          lessThan(6),
          reason: '$name, ${colour.toRadixString(16)}: the hue stays',
        );
        expect(after.chroma, greaterThan(0.06), reason: '$name: not grey');
        // Darkened, and no further than the contrast asks for.
        expect(
          shown[index].computeLuminance(),
          lessThan(_rgb(colour).computeLuminance()),
        );
        expect(_contrast(shown[index], background), lessThan(4.9), reason: name);
      }
    }
  });

  test('a colour that already reads is left alone; black and white ends', () {
    const white = Color(0xFFFFFFFF), black = Color(0xFF000000);
    expect(readableOn(const Color(0xFF1A1A1A), white), const Color(0xFF1A1A1A));
    expect(readableOn(const Color(0xFFEEEEEE), black), const Color(0xFFEEEEEE));
    // A transparent input comes out opaque; the hue of a pastel survives.
    final pastel = readableOn(const Color(0x80FFB0B0), white);
    expect(pastel.a, 1.0);
    expect(_contrast(pastel, white), greaterThanOrEqualTo(4.5));
    expect(pastel.r, greaterThan(pastel.g));
    // A light colour on a dark background that is too close gets lighter.
    final lifted = readableOn(const Color(0xFF30405A), const Color(0xFF202838));
    expect(_contrast(lifted, const Color(0xFF202838)), greaterThanOrEqualTo(4.5));
    expect(lifted.computeLuminance(), greaterThan(0.1));
    // On a mid-grey neither side is far: it still ends readable.
    const grey = Color(0xFF777777);
    for (final colour in McpActivity.rainbow) {
      expect(_contrast(readableOn(_rgb(colour), grey), grey), greaterThanOrEqualTo(4.5));
    }
  });

  test('the terminal view adapts marked cells to its theme and follows a '
      'change of theme; unmarked colours are never touched', () {
    final dark = buildTerminalColorTheme(VaultTerminalThemeChoice.atermDark);
    final light = buildTerminalColorTheme(VaultTerminalThemeChoice.light);
    final painter = _painter(light);
    addTearDown(painter.dispose);
    for (final (index, colour) in McpActivity.rainbow.indexed) {
      final cell = McpActivity.tintCell(index);
      expect(cell & CellColor.adaptive, isNot(0));
      expect(cell & CellColor.valueMask, colour);
      final onLight = painter.resolveForegroundColor(cell);
      expect(onLight, readableOn(_rgb(colour), light.background));
      expect(_contrast(onLight, light.background), greaterThanOrEqualTo(4.5));
      expect(onLight.toARGB32() & 0xFFFFFF, isNot(colour));
      // The same value without the mark is a program's own colour.
      expect(painter.resolveForegroundColor(CellColor.rgb | colour), _rgb(colour));
    }
    painter.theme = dark;
    for (final (index, colour) in McpActivity.rainbow.indexed) {
      expect(painter.resolveForegroundColor(McpActivity.tintCell(index)), _rgb(colour));
    }
    painter.theme = light;
    expect(
      painter.resolveForegroundColor(McpActivity.tintCell(0)),
      readableOn(_rgb(McpActivity.rainbow.first), light.background),
    );
    // Named and default colours go through the theme as before.
    expect(painter.resolveForegroundColor(CellColor.normal), light.foreground);
    expect(painter.resolveForegroundColor(CellColor.named | 1), light.red);
  });

  test('a marked cell on a background of its own reads on that background', () {
    final painter = _painter(
      buildTerminalColorTheme(VaultTerminalThemeChoice.atermDark),
    );
    addTearDown(painter.dispose);
    const paper = Color(0xFFFFFFFF);
    final cell = McpActivity.tintCell(4);
    final shown = painter.resolveForegroundColor(
      cell,
      background: CellColor.rgb | 0xFFFFFF,
    );
    expect(_contrast(shown, paper), greaterThanOrEqualTo(4.5));
    // On the theme's dark background the same cell is as stored.
    expect(painter.resolveForegroundColor(cell), _rgb(McpActivity.rainbow[4]));
  });
}
