import 'app_theme_store_native.dart'
    if (dart.library.js_interop) 'app_theme_store_web.dart'
    as platform;

/// Device-local UI theme preference: `system`, `dark` or `light`, followed by
/// `:<color scheme>` when the scheme is not the default (`dark:ocean`).
///
/// Like the display language this lives outside the encrypted Vault/profile
/// stores: it must be readable before any secure storage is unlocked and by
/// credential-free terminal/files/remote-desktop child windows, and it never
/// contains secrets. It only affects UI chrome, never terminal palettes.
abstract interface class AppThemeStore {
  Future<String?> read();
  Future<void> write(String code);
}

AppThemeStore createAppThemeStore() => platform.createThemeStore();

/// Tells the page shell (web/startup-theme.js) which color the page shows
/// along its top edge, as `#rrggbb`; null when that is the theme's own
/// background. The shell owns the `theme-color` browsers read and keeps it on
/// this color across theme changes, so the color it starts with and the one
/// a running app reports go through the same place. Does nothing outside a
/// browser.
void publishBrowserTopSurface(String? color) =>
    platform.publishTopSurface(color);

/// Longest accepted stored value; anything larger is ignored.
const appThemeStoreMaxLength = 16;

/// In-memory store for tests and child renderers that must not persist.
class MemoryAppThemeStore implements AppThemeStore {
  MemoryAppThemeStore([this.value]);
  String? value;
  int writes = 0;
  Object? failWith;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String code) async {
    writes++;
    if (failWith case final error?) throw error;
    value = code;
  }
}
