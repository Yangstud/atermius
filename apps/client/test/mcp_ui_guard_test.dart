// Secrets are handed out to people only: code that would show or copy one
// declines while it runs because an AI client operated the interface
// through MCP (McpUiGuard).
import 'package:aterm_client/credential_visibility/sensitive_clipboard.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/ui/host_login_copy.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// The system clipboard, as the platform channel sees it.
String? _mockClipboard(WidgetTester tester, {String? initial}) {
  String? text = initial;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      switch (call.method) {
        case 'Clipboard.setData':
          text = (call.arguments as Map)['text'] as String?;
          _clipboard = text;
          return null;
        case 'Clipboard.getData':
          return {'text': text};
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return _clipboard = text;
}

String? _clipboard;

void main() {
  setUp(() {
    McpUiGuard.reset();
    SensitiveClipboard.debugForgetSecrets();
  });

  testWidgets('active inside an AI-driven action and for a moment after', (
    tester,
  ) async {
    expect(McpUiGuard.active, isFalse);
    expect(McpUiGuard.run(() => McpUiGuard.active), isTrue);
    // A handler that continues later in the same zone.
    late Future<bool> later;
    McpUiGuard.run(() {
      later = Future<void>.delayed(
        const Duration(seconds: 5),
      ).then((_) => McpUiGuard.active);
    });
    // What the action set off elsewhere still counts for a moment…
    expect(McpUiGuard.active, isTrue);
    await tester.pump(McpUiGuard.linger);
    // …and then a person's click is a person's click again.
    expect(McpUiGuard.active, isFalse);
    await tester.pump(const Duration(seconds: 5));
    expect(await later, isTrue);
  });

  testWidgets('a secret is not copied for an AI client', (tester) async {
    final writes = <String>[];
    final clipboard = SensitiveClipboard(
      write: (text) async => writes.add(text),
      read: () async => writes.lastOrNull,
      readBack: true,
    );
    addTearDown(clipboard.dispose);
    await McpUiGuard.run(() => clipboard.copy('SENTINEL-PW'));
    expect(writes, isEmpty);
    await tester.pump(McpUiGuard.linger);
    await clipboard.copy('SENTINEL-PW');
    expect(writes, ['SENTINEL-PW']);
    clipboard.dispose();
    await tester.pump(const Duration(minutes: 2));
  });

  testWidgets('a secret an AI-driven click copied is taken back', (
    tester,
  ) async {
    _mockClipboard(tester);
    Future<void> copy(String text) async {
      SensitiveClipboard.markSecret(text);
      await Clipboard.setData(ClipboardData(text: text));
    }

    // A person copies an invitation token: it stays.
    await copy('TOKEN-FOR-A-PERSON');
    await tester.pump(const Duration(seconds: 2));
    expect(_clipboard, 'TOKEN-FOR-A-PERSON');

    // The same button, pressed through MCP.
    await McpUiGuard.run(() => copy('TOKEN-FOR-NOBODY'));
    expect(_clipboard, 'TOKEN-FOR-NOBODY');
    await tester.pump(const Duration(milliseconds: 200));
    expect(_clipboard, '');

    // Something the user copied meanwhile is left alone.
    await McpUiGuard.run(() => copy('TOKEN-FOR-NOBODY'));
    _clipboard = null;
    await Clipboard.setData(const ClipboardData(text: 'the user copied this'));
    await tester.pump(const Duration(seconds: 1));
    expect(_clipboard, 'the user copied this');
  });

  testWidgets('sign-in details are not copied for an AI client', (
    tester,
  ) async {
    _mockClipboard(tester, initial: 'untouched');
    const host = HostRecord(
      id: 'h1',
      name: 'web-1',
      address: 'web1.example',
      username: 'deploy',
    );
    Future<({String message, bool failed})> copy() => copyHostLoginJson(
      l10n: appLocalizationsFor(const Locale('en')),
      host: host,
      credentialFor: (_) => const CredentialRecord(
        id: 'c1',
        name: 'Credential',
        username: 'deploy',
        secret: 'SENTINEL-SECRET',
      ),
      hostById: (_) => null,
    );
    final refused = await McpUiGuard.run(copy);
    expect(refused.failed, isTrue);
    expect(_clipboard, 'untouched');

    await tester.pump(McpUiGuard.linger);
    final copied = await copy();
    expect(copied.failed, isFalse);
    expect(_clipboard, contains('SENTINEL-SECRET'));
  });
}
