import 'dart:io';

/// Only Android has a background agent (a foreground service); desktops keep
/// running through the tray or status item, iOS and browsers cannot.
bool get backgroundAgentSupported => Platform.isAndroid;
