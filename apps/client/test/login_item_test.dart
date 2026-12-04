import 'dart:async';
import 'dart:io';

import 'package:aterm_client/platform/login_item.dart';
import 'package:aterm_client/platform/login_item_io.dart'
    hide createLoginItem, launchedAtLogin;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Reads an `Exec` value the way a desktop environment does: the string
/// escapes of the value first, then the quoting of each argument, then `%%`.
List<String> _parseExec(String value) {
  final unescaped = StringBuffer();
  for (var i = 0; i < value.length; i++) {
    if (value[i] == r'\' && i + 1 < value.length) {
      final next = value[++i];
      unescaped.write(switch (next) {
        's' => ' ',
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        _ => next,
      });
    } else {
      unescaped.write(value[i]);
    }
  }
  final text = unescaped.toString();
  final arguments = <String>[];
  var current = StringBuffer();
  var quoted = false, any = false;
  for (var i = 0; i < text.length; i++) {
    final char = text[i];
    if (quoted) {
      if (char == r'\' && i + 1 < text.length) {
        current.write(text[++i]);
      } else if (char == '"') {
        quoted = false;
      } else {
        current.write(char);
      }
    } else if (char == '"') {
      quoted = any = true;
    } else if (char == ' ') {
      if (any) arguments.add(current.toString());
      current = StringBuffer();
      any = false;
    } else {
      current.write(char);
      any = true;
    }
  }
  if (any) arguments.add(current.toString());
  return [for (final argument in arguments) argument.replaceAll('%%', '%')];
}

void main() {
  late Directory home;

  setUp(() async {
    home = await Directory.systemTemp.createTemp('login-item-');
  });
  tearDown(() => home.delete(recursive: true));

  Directory autostart() => Directory('${home.path}/.config/autostart');
  File entry() => File('${autostart().path}/atermius.desktop');
  LinuxLoginItem item(String executable) =>
      LinuxLoginItem(directory: autostart(), executable: executable);

  group('Linux autostart entry', () {
    test('is written, renewed and removed', () async {
      final login = item('/opt/atermius/releases/1.0/aterm_client');
      expect(login.supported, isTrue);
      expect(entry().existsSync(), isFalse);
      // Nothing to remove is not a failure.
      expect(await login.disable(), isTrue);

      expect(await login.enable(), isTrue);
      expect(
        entry().readAsStringSync(),
        '[Desktop Entry]\n'
        'Type=Application\n'
        'Name=Atermius\n'
        'Exec="/opt/atermius/releases/1.0/aterm_client" --background\n'
        'Terminal=false\n'
        'X-GNOME-Autostart-enabled=true\n',
      );

      // A new release at a new path replaces the entry.
      expect(
        await item('/opt/atermius/releases/1.1/aterm_client').enable(),
        isTrue,
      );
      expect(
        entry().readAsStringSync(),
        contains(
          'Exec="/opt/atermius/releases/1.1/aterm_client" --background\n',
        ),
      );
      expect(autostart().listSync().map((file) => file.path.split('/').last), [
        'atermius.desktop',
      ], reason: 'no temporary files');

      expect(await login.disable(), isTrue);
      expect(entry().existsSync(), isFalse);
    });

    test('quotes the executable so that it is started as one argument', () {
      for (final path in [
        '/opt/atermius/aterm_client',
        '/home/a user/My Apps/aterm client',
        r'/opt/we"ird/`tick`/$HOME/back\slash/aterm_client',
        '/opt/100%/%f/aterm_client',
        "/opt/it's/a;b&c|d (x) <y> ~z #1 *?/aterm_client",
        '/opt/日本語/Ünïcode/aterm_client',
      ]) {
        final line = LinuxLoginItem.desktopEntry(path)
            .split('\n')
            .singleWhere((line) => line.startsWith('Exec='));
        expect(line, endsWith(' --background'), reason: path);
        expect(_parseExec(line.substring('Exec='.length)), [
          path,
          '--background',
        ], reason: line);
      }
      // The documented cases of the Desktop Entry specification.
      expect(LinuxLoginItem.quoteExecArgument(r'a\b'), r'"a\\\\b"');
      expect(LinuxLoginItem.quoteExecArgument(r'a$b'), r'"a\\$b"');
      expect(LinuxLoginItem.quoteExecArgument('a"b'), r'"a\\"b"');
      expect(LinuxLoginItem.quoteExecArgument('a%b'), '"a%%b"');
    });

    test('refuses what an entry cannot hold', () async {
      expect(await item('/opt/new\nline/aterm_client').enable(), isFalse);
      expect(await item('relative/aterm_client').enable(), isFalse);
      expect(await item('').enable(), isFalse);
      expect(entry().existsSync(), isFalse);
    });

    test('reports a directory that cannot be written', () async {
      // A file where the directory should be.
      File('${home.path}/.config').writeAsStringSync('not a directory');
      final login = item('/opt/atermius/aterm_client');
      expect(await login.enable(), isFalse);
      expect(await login.disable(), isTrue, reason: 'nothing is registered');
    });

    test('follows XDG_CONFIG_HOME, else ~/.config', () {
      expect(
        LinuxLoginItem.defaultDirectory({
          'XDG_CONFIG_HOME': '/cfg',
          'HOME': '/home/u',
        })!.path,
        '/cfg/autostart',
      );
      // Relative values are invalid and ignored.
      expect(
        LinuxLoginItem.defaultDirectory({
          'XDG_CONFIG_HOME': 'cfg',
          'HOME': '/home/u',
        })!.path,
        '/home/u/.config/autostart',
      );
      expect(
        LinuxLoginItem.defaultDirectory({'HOME': '/home/u'})!.path,
        '/home/u/.config/autostart',
      );
      expect(LinuxLoginItem.defaultDirectory(const {}), isNull);
      final none = LinuxLoginItem(executable: '/opt/atermius/aterm_client');
      expect(none.supported, isFalse);
    });

    test('an AppImage is started as the AppImage', () {
      expect(
        LinuxLoginItem.defaultExecutable({
          'APPIMAGE': '/home/u/Atermius.AppImage',
        }),
        '/home/u/Atermius.AppImage',
      );
      expect(
        LinuxLoginItem.defaultExecutable(const {}),
        Platform.resolvedExecutable,
      );
    });
  });

  test('Windows runs the quoted executable with --background', () {
    expect(
      WindowsLoginItem.commandLine(
        r'C:\Program Files\Atermius\releases\1.0\aterm_client.exe',
      ),
      r'"C:\Program Files\Atermius\releases\1.0\aterm_client.exe" --background',
    );
    expect(
      WindowsLoginItem.runKey,
      r'Software\Microsoft\Windows\CurrentVersion\Run',
    );
    expect(WindowsLoginItem.valueName, 'Atermius');
    expect(backgroundStartArgument, '--background');
  });

  test('tests never touch the real login items', () async {
    final login = createLoginItem();
    expect(login.supported, isFalse);
    expect(await login.enable(), isFalse);
    expect(await login.disable(), isTrue);
    expect(await launchedAtLogin(), isFalse);
  });

  group('macOS login item', () {
    const channel = MethodChannel('atermius/login_item_test');
    late List<String> calls;
    Object? Function(String method) answer = (_) => true;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      calls = [];
      answer = (_) => true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            // Only fixed method names: the runner registers its own bundle.
            expect(call.arguments, isNull);
            final reply = answer(call.method);
            if (reply is Exception) throw reply;
            return reply;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('asks the runner to register and unregister the app', () async {
      final login = MacosLoginItem(channel: channel);
      expect(MacosLoginItem.channelName, 'atermius/login_item');
      expect(login.supported, isTrue);
      expect(await login.enable(), isTrue);
      expect(await login.disable(), isTrue);
      expect(await login.launchedAtLogin(), isTrue);
      expect(calls, ['enable', 'disable', 'launchedAtLogin']);
    });

    test('a refusal, an error or no answer changes nothing', () async {
      // E.g. macOS asks for approval in System Settings first.
      answer = (_) => false;
      expect(await MacosLoginItem(channel: channel).enable(), isFalse);
      answer = (_) => PlatformException(code: 'failed');
      expect(await MacosLoginItem(channel: channel).enable(), isFalse);
      answer = (_) => 'yes';
      expect(await MacosLoginItem(channel: channel).enable(), isFalse);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (call) => Completer<Object?>().future,
          );
      final slow = MacosLoginItem(
        channel: channel,
        timeout: const Duration(milliseconds: 50),
      );
      expect(await slow.disable(), isFalse);
      expect(await slow.launchedAtLogin(), isFalse);
      // No runner bridge at all.
      expect(
        await MacosLoginItem(
          channel: const MethodChannel('atermius/login_item_none'),
        ).enable(),
        isFalse,
      );
    });
  });
}
