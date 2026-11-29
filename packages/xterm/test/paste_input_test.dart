import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

// Pasted text reaches the program with its line breaks as the Enter key's
// CR and, while the program asked for it (mode 2004), bracketed, so that a
// shell does not run it line by line and an editor does not indent every
// line again. A phone keyboard's clipboard commits pasted text like typing;
// such a commit is pasted too.

const _block = 'def f(x):\n    return 1\ny = 5';
const _sentBlock = 'def f(x):\r    return 1\ry = 5';

void main() {
  group('Terminal.paste', () {
    test('sends LF and CR LF line ends as CR', () {
      final terminal = Terminal();
      final sent = <String>[];
      terminal.onOutput = sent.add;
      terminal.paste('a\nb\r\nc\rd');
      expect(sent, ['a\rb\rc\rd']);
    });

    test('brackets the normalized text while mode 2004 is on', () {
      final terminal = Terminal();
      final sent = <String>[];
      terminal.onOutput = sent.add;
      terminal.write('\x1b[?2004h');
      terminal.paste('line one\r\nline two\r\n');
      expect(sent, ['\x1b[200~line one\rline two\r\x1b[201~']);
    });
  });

  group('keyboard commits', () {
    Future<(Terminal, List<String>, List<String>)> pump(
      WidgetTester tester, {
      Future<String?> Function(BuildContext, String)? onBeforePaste,
    }) async {
      final terminal = Terminal();
      final sent = <String>[];
      final reviewed = <String>[];
      terminal.onOutput = sent.add;
      terminal.write('\x1b[?2004h');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalView(
              terminal,
              autofocus: true,
              padding: EdgeInsets.zero,
              onBeforePaste: (context, text) async {
                reviewed.add(text);
                if (onBeforePaste == null) return text;
                return onBeforePaste(context, text);
              },
            ),
          ),
        ),
      );
      await tester.pump();
      return (terminal, sent, reviewed);
    }

    void commit(WidgetTester tester, String text) {
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        ),
      );
    }

    testWidgets('a commit with line breaks is pasted and reviewed',
        (tester) async {
      final (_, sent, reviewed) = await pump(tester);
      commit(tester, _block);
      await tester.pumpAndSettle();
      expect(reviewed, [_block]);
      expect(sent, ['\x1b[200~$_sentBlock\x1b[201~']);
    });

    testWidgets('a declined paste sends nothing', (tester) async {
      final (_, sent, reviewed) = await pump(
        tester,
        onBeforePaste: (_, __) async => null,
      );
      commit(tester, 'rm -rf /tmp/x\n');
      await tester.pumpAndSettle();
      expect(reviewed, ['rm -rf /tmp/x\n']);
      expect(sent, isEmpty);
    });

    testWidgets('typed text and a lone line break stay typing', (tester) async {
      final (_, sent, reviewed) = await pump(tester);
      commit(tester, 'ls -la');
      await tester.pump();
      commit(tester, '\n');
      await tester.pump();
      expect(reviewed, isEmpty);
      expect(sent, ['ls -la', '\n']);
    });

    testWidgets('the paste shortcut normalizes a Windows clipboard',
        (tester) async {
      final (_, sent, reviewed) = await pump(tester);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData'
            ? <String, dynamic>{'text': 'one\r\ntwo\r\n'}
            : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(reviewed, ['one\r\ntwo\r\n']);
      expect(sent, ['\x1b[200~one\rtwo\r\x1b[201~']);
    });
  });
}
