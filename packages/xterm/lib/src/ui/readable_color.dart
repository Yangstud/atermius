import 'dart:math' as math;
import 'dart:ui';

/// The contrast ratio text needs against its background to be read without
/// effort (WCAG 2 level AA for normal text).
const readableContrast = 4.5;

/// [color] as it reads on [background]: unchanged when it already has
/// [contrast] against it; otherwise the same hue and, as far as the screen
/// can show it, the same colourfulness, with the lightness moved just far
/// enough — darker on a light background, lighter on a dark one.
///
/// A colour chosen for a dark terminal (a pastel orange, a light blue)
/// keeps its meaning on a light one instead of fading into it. The result
/// is opaque; [background]'s own opacity is ignored.
Color readableOn(
  Color color,
  Color background, {
  double contrast = readableContrast,
}) {
  final against = background.computeLuminance();
  if (_ratio(color.computeLuminance(), against) >= contrast) {
    return color.withValues(alpha: 1);
  }
  final (lightness, chroma, hue) = _toOklch(color);
  // Where neither black nor white would do (a mid-grey background), the
  // side that can get further wins.
  final darker = _ratio(0, against) >= _ratio(1, against);
  // The lightness closest to the colour's own that is enough.
  var enough = darker ? 0.0 : 1.0;
  var tooLittle = lightness;
  for (var i = 0; i < 16; i++) {
    final middle = (enough + tooLittle) / 2;
    final candidate = _fromOklch(middle, chroma, hue);
    if (_ratio(candidate.computeLuminance(), against) >= contrast) {
      enough = middle;
    } else {
      tooLittle = middle;
    }
  }
  return _fromOklch(enough, chroma, hue);
}

double _ratio(double a, double b) =>
    (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05);

double _linear(double channel) => channel <= 0.04045
    ? channel / 12.92
    : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();

double _encoded(double linear) => linear <= 0.0031308
    ? linear * 12.92
    : 1.055 * math.pow(linear, 1 / 2.4) - 0.055;

double _cbrt(double value) =>
    value < 0 ? -math.pow(-value, 1 / 3).toDouble() : math.pow(value, 1 / 3).toDouble();

/// Lightness (0..1), chroma and hue (radians) of [color] in OKLCH, the
/// space in which equal steps look equal.
(double, double, double) _toOklch(Color color) {
  final r = _linear(color.r), g = _linear(color.g), b = _linear(color.b);
  final l = _cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  final m = _cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  final s = _cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  final lightness = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
  final a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
  final bb = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
  return (lightness, math.sqrt(a * a + bb * bb), math.atan2(bb, a));
}

/// Linear sRGB of an OKLCH colour; outside 0..1 when the screen cannot
/// show it.
(double, double, double) _linearRgb(double lightness, double chroma, double hue) {
  final a = chroma * math.cos(hue), b = chroma * math.sin(hue);
  final l = lightness + 0.3963377774 * a + 0.2158037573 * b;
  final m = lightness - 0.1055613458 * a - 0.0638541728 * b;
  final s = lightness - 0.0894841775 * a - 1.2914855480 * b;
  final l3 = l * l * l, m3 = m * m * m, s3 = s * s * s;
  return (
    4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3,
    -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3,
    -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3,
  );
}

bool _shown((double, double, double) rgb) {
  const slack = 0.0005;
  return rgb.$1 >= -slack &&
      rgb.$1 <= 1 + slack &&
      rgb.$2 >= -slack &&
      rgb.$2 <= 1 + slack &&
      rgb.$3 >= -slack &&
      rgb.$3 <= 1 + slack;
}

/// The colour of this lightness and hue with [chroma], or with as much of
/// it as the screen can show: colourfulness gives way, never the hue.
Color _fromOklch(double lightness, double chroma, double hue) {
  var rgb = _linearRgb(lightness, chroma, hue);
  if (!_shown(rgb)) {
    var shown = 0.0, beyond = chroma;
    for (var i = 0; i < 16; i++) {
      final middle = (shown + beyond) / 2;
      if (_shown(_linearRgb(lightness, middle, hue))) {
        shown = middle;
      } else {
        beyond = middle;
      }
    }
    rgb = _linearRgb(lightness, shown, hue);
  }
  // As the screen will show it (8 bits a channel), so that a contrast
  // measured on the result is the contrast that is seen.
  int channel(double linear) =>
      (_encoded(linear.clamp(0.0, 1.0)).clamp(0.0, 1.0) * 255).round();
  return Color.fromARGB(
    255,
    channel(rgb.$1),
    channel(rgb.$2),
    channel(rgb.$3),
  );
}
