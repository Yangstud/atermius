import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:win32/win32.dart';

import 'login_item.dart';

/// Windows: the value `Atermius` under
/// `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`.
class WindowsLoginItem implements LoginItem {
  WindowsLoginItem({String? executable})
    : executable = executable ?? Platform.resolvedExecutable;

  static const runKey = r'Software\Microsoft\Windows\CurrentVersion\Run';
  static const valueName = 'Atermius';

  final String executable;

  /// The command Windows runs at sign-in. A Windows path cannot contain a
  /// quotation mark, so quoting it whole is always right.
  static String commandLine(String executable) =>
      '"$executable" $backgroundStartArgument';

  @override
  bool get supported => true;

  @override
  Future<bool> enable() async {
    if (executable.isEmpty || executable.contains('"')) return false;
    final command = commandLine(executable);
    try {
      final status = using<int>(
        (arena) => RegSetKeyValue(
          HKEY_CURRENT_USER,
          runKey.toNativeUtf16(allocator: arena),
          valueName.toNativeUtf16(allocator: arena),
          REG_SZ,
          command.toNativeUtf16(allocator: arena),
          // Bytes, including the terminating NUL.
          (command.length + 1) * sizeOf<Uint16>(),
        ),
      );
      return status == ERROR_SUCCESS;
    } on Object {
      return false;
    }
  }

  @override
  Future<bool> disable() async {
    try {
      final status = using<int>(
        (arena) => RegDeleteKeyValue(
          HKEY_CURRENT_USER,
          runKey.toNativeUtf16(allocator: arena),
          valueName.toNativeUtf16(allocator: arena),
        ),
      );
      return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
    } on Object {
      return false;
    }
  }
}

/// Linux: `atermius.desktop` in the XDG autostart directory
/// (`$XDG_CONFIG_HOME/autostart`, by default `~/.config/autostart`).
class LinuxLoginItem implements LoginItem {
  LinuxLoginItem({this.directory, String? executable})
    : executable = executable ?? defaultExecutable(Platform.environment);

  static const fileName = 'atermius.desktop';

  /// The autostart directory; null when the environment names none.
  final Directory? directory;
  final String executable;

  /// `$XDG_CONFIG_HOME/autostart`, or `~/.config/autostart` when it is unset
  /// or not absolute (which the specification says to ignore).
  static Directory? defaultDirectory(Map<String, String> environment) {
    final config = environment['XDG_CONFIG_HOME'];
    if (config != null && config.startsWith('/')) {
      return Directory('$config/autostart');
    }
    final home = environment['HOME'];
    if (home != null && home.startsWith('/')) {
      return Directory('$home/.config/autostart');
    }
    return null;
  }

  /// What to start: the AppImage when Atermius runs from one (its mounted
  /// executable is gone after it exits), else the running executable.
  static String defaultExecutable(Map<String, String> environment) {
    final appImage = environment['APPIMAGE'];
    return appImage != null && appImage.startsWith('/')
        ? appImage
        : Platform.resolvedExecutable;
  }

  /// [argument] as one quoted argument of a desktop entry's `Exec` key.
  ///
  /// Inside the quotes a backslash goes before `"`, `` ` ``, `$` and `\`.
  /// The result is a string value, where a backslash is written twice, and
  /// `%` starts a field code unless doubled.
  static String quoteExecArgument(String argument) {
    final quoted = StringBuffer('"');
    for (final rune in argument.runes) {
      final char = String.fromCharCode(rune);
      if (char == '"' || char == '`' || char == r'$' || char == r'\') {
        quoted.write(r'\');
      }
      quoted.write(char);
    }
    quoted.write('"');
    return quoted.toString().replaceAll(r'\', r'\\').replaceAll('%', '%%');
  }

  /// The autostart entry that starts [executable] in the background.
  static String desktopEntry(String executable) =>
      '[Desktop Entry]\n'
      'Type=Application\n'
      'Name=Atermius\n'
      'Exec=${quoteExecArgument(executable)} $backgroundStartArgument\n'
      'Terminal=false\n'
      'X-GNOME-Autostart-enabled=true\n';

  File? get _file {
    final directory = this.directory;
    return directory == null ? null : File('${directory.path}/$fileName');
  }

  @override
  bool get supported => directory != null;

  @override
  Future<bool> enable() async {
    final file = _file;
    // A line of the entry cannot hold a control character.
    if (file == null ||
        !executable.startsWith('/') ||
        executable.runes.any((rune) => rune < 0x20 || rune == 0x7f)) {
      return false;
    }
    try {
      await file.parent.create(recursive: true);
      final temporary = await file.parent.createTemp('.atermius-autostart-');
      try {
        final candidate = File('${temporary.path}/value');
        await candidate.writeAsString(desktopEntry(executable), flush: true);
        await candidate.rename(file.path);
      } finally {
        try {
          await temporary.delete(recursive: true);
        } on FileSystemException {
          // An empty leftover directory; the entry is already in place.
        }
      }
      return true;
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<bool> disable() async {
    final file = _file;
    if (file == null) return true;
    try {
      if (await file.exists()) await file.delete();
      return true;
    } on FileSystemException {
      return !await file.exists();
    }
  }
}

/// macOS: the runner's `atermius/login_item` channel registers the app with
/// `SMAppService.mainApp` (macOS 13 and later) or writes a per-user
/// LaunchAgent that passes [backgroundStartArgument] (macOS 12).
///
/// Only fixed method names cross the channel; the runner registers its own
/// bundle, never a path from Dart.
class MacosLoginItem implements LoginItem {
  MacosLoginItem({
    this.channel = const MethodChannel(channelName),
    this.timeout = const Duration(seconds: 10),
  });

  static const channelName = 'atermius/login_item';

  final MethodChannel channel;
  final Duration timeout;

  @override
  bool get supported => true;

  Future<bool> _ask(String method) async {
    try {
      return await channel.invokeMethod<bool>(method).timeout(timeout) == true;
    } on Object {
      // No runner bridge, a refusal or no answer: nothing changed for sure.
      return false;
    }
  }

  @override
  Future<bool> enable() => _ask('enable');

  @override
  Future<bool> disable() => _ask('disable');

  /// The runner was started by the system at sign-in (an `SMAppService`
  /// login item gets no arguments, so the runner tells).
  Future<bool> launchedAtLogin() => _ask('launchedAtLogin');
}

LoginItem createLoginItem() {
  // Tests must never register the test runner to start with the system.
  if (Platform.environment.containsKey('FLUTTER_TEST')) {
    return const UnsupportedLoginItem();
  }
  if (Platform.isWindows) return WindowsLoginItem();
  if (Platform.isLinux) {
    return LinuxLoginItem(
      directory: LinuxLoginItem.defaultDirectory(Platform.environment),
    );
  }
  if (Platform.isMacOS) return MacosLoginItem();
  return const UnsupportedLoginItem();
}

Future<bool> launchedAtLogin() async {
  if (!Platform.isMacOS || Platform.environment.containsKey('FLUTTER_TEST')) {
    return false;
  }
  return MacosLoginItem(timeout: const Duration(seconds: 3)).launchedAtLogin();
}
