import 'login_item_stub.dart'
    if (dart.library.io) 'login_item_io.dart'
    as platform;

/// The argument a start with the system passes: the main window starts
/// hidden behind the notification-area icon (see `McpBackgroundHost`).
const backgroundStartArgument = '--background';

/// Starts Atermius, in the background, when the user signs in to this
/// computer. Per OS user; needs no administrator rights.
abstract interface class LoginItem {
  /// Whether this platform can start Atermius at sign-in at all.
  bool get supported;

  /// Registers the running executable with [backgroundStartArgument]. Also
  /// repairs an existing registration: the installed path changes between
  /// releases. False when it could not be registered.
  Future<bool> enable();

  /// Removes the registration. True when none is left afterwards.
  Future<bool> disable();
}

/// Platforms without a start with the system (mobile, macOS, the browser).
class UnsupportedLoginItem implements LoginItem {
  const UnsupportedLoginItem();

  @override
  bool get supported => false;

  @override
  Future<bool> enable() async => false;

  @override
  Future<bool> disable() async => true;
}

/// The login item of this platform: the per-user `Run` registry key on
/// Windows, an XDG autostart entry on Linux.
LoginItem createLoginItem() => platform.createLoginItem();
