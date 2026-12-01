import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';

/// Stands in for [kIsWeb] in [visualPlatformFor] and [isBrowserVisual] while
/// set, so VM tests can pin what a browser shows. Reset to null in tearDown.
@visibleForTesting
bool? debugVisualPlatformWeb;

/// Whether the look is decided as for a browser: [kIsWeb], unless a test set
/// [debugVisualPlatformWeb].
bool get isBrowserVisual => debugVisualPlatformWeb ?? kIsWeb;

/// The platform whose LOOK the UI follows for [platform].
///
/// The native Windows build is the reference for every desktop and the native
/// Android build for every touch device. A native build looks like itself; a
/// browser has no look of its own, and `ThemeData.platform` there is the
/// browser's operating system, so a browser on a Mac or on Linux is drawn as
/// Windows and a browser on an iPhone or iPad as Android.
///
/// Use it for appearance only: fills, shapes, ink, bars, which variant of a
/// control is drawn. Shortcut labels and modifier keys, text editing, haptics,
/// scroll physics and capability checks keep reading the real platform.
///
/// Idempotent: mapping a result again returns it unchanged.
TargetPlatform visualPlatformFor(TargetPlatform platform, {bool? web}) {
  if (!(web ?? isBrowserVisual)) return platform;
  return switch (platform) {
    TargetPlatform.iOS => TargetPlatform.android,
    TargetPlatform.macOS || TargetPlatform.linux => TargetPlatform.windows,
    _ => platform,
  };
}

/// [visualPlatformFor] the ambient theme's platform.
TargetPlatform visualPlatformOf(BuildContext context) =>
    visualPlatformFor(Theme.of(context).platform);

/// Whether [platform] is a desktop (Windows, macOS, Linux), in a browser or
/// native. Desktops share the Windows workspace chrome; see
/// [visualPlatformFor]. The mapping never changes the class of a platform, so
/// the real and the visual platform give the same answer.
bool isDesktopClassPlatform(TargetPlatform platform) => switch (platform) {
  TargetPlatform.windows ||
  TargetPlatform.macOS ||
  TargetPlatform.linux => true,
  _ => false,
};

/// [isDesktopClassPlatform] for the ambient theme's platform.
bool isDesktopClassContext(BuildContext context) =>
    isDesktopClassPlatform(Theme.of(context).platform);
