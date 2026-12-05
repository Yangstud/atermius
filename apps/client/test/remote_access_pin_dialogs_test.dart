import 'dart:async';

import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/terminal/connect_progress.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/dialog_frames.dart';
import 'package:aterm_client/ui/mcp_ui_scope.dart';
import 'package:aterm_client/ui/password_field.dart';
import 'package:aterm_client/ui/remote_access_pin_dialogs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/remote_access_settings_fake.dart';

final _l10n = lookupAppLocalizations(const Locale('en'));

const _pinRequest = RemotePinRequest(
  kind: RemotePromptKind.pin,
  deviceId: 'target-a',
  deviceName: 'Office PC',
  keyFingerprint: 'SHA256:OfficeKey1234567',
);

const _allowRequest = RemoteAllowRequest(
  deviceId: 'requester-b',
  deviceName: 'Laptop',
  platform: 'linux',
  keyFingerprint: 'SHA256:LaptopKey1234567',
);

/// A workspace with two panes, 'a' and 'b', each a dialog frame.
class _Workspace extends StatefulWidget {
  const _Workspace();

  @override
  State<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<_Workspace>
    with DialogFrameOwner<_Workspace> {
  @override
  late final DialogFrameController dialogFrames = DialogFrameController(
    currentFrame: () => 'a',
  );

  @override
  void dispose() {
    dialogFrames.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DialogFrameLayer(
    controller: dialogFrames,
    child: Row(
      children: [
        Expanded(
          child: DialogFrame(
            id: 'a',
            child: Container(key: const ValueKey('pane-a')),
          ),
        ),
        Expanded(
          child: DialogFrame(
            id: 'b',
            child: Container(key: const ValueKey('pane-b')),
          ),
        ),
      ],
    ),
  );
}

Future<BuildContext> _pumpWorkspace(WidgetTester tester) async {
  await pumpRemoteAccessHost(
    tester,
    const _Workspace(),
    size: const Size(1200, 760),
  );
  await tester.pumpAndSettle();
  return tester.element(find.byType(_Workspace));
}

Future<BuildContext> _pumpPlain(WidgetTester tester) async {
  await pumpRemoteAccessHost(
    tester,
    const SizedBox.expand(key: ValueKey('host')),
    size: const Size(1000, 760),
  );
  return tester.element(find.byKey(const ValueKey('host')));
}

bool _isProtected(WidgetTester tester, Finder finder) =>
    McpUiScope.of(tester.element(finder))
        .any((tag) => tag.kind == McpUiTagKind.protected);

/// Runs a dialog's open or close animation. The waiting prompt spins, so
/// pumpAndSettle would run on into its time limit.
Future<void> _animate(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

String _fieldText(WidgetTester tester, String key) => tester
    .widget<EditableText>(
      find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(EditableText),
      ),
    )
    .controller
    .text;

void main() {
  group('PIN prompt', () {
    testWidgets('returns null on Cancel and is protected from MCP', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final result = showRemotePinPrompt(context, _pinRequest);
      await tester.pumpAndSettle();
      final dialog = find.byKey(const ValueKey('remote_pin_prompt'));
      expect(dialog, findsOneWidget);
      expect(_isProtected(tester, dialog), isTrue);
      expect(
        find.text(_l10n.remotePinPromptTitle('Office PC')),
        findsOneWidget,
      );
      // Not on the Web: no Web warning.
      expect(
        find.byKey(const ValueKey('remote_pin_prompt_web_warning')),
        findsNothing,
      );
      final field = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const ValueKey('remote_pin_prompt_field')),
          matching: find.byType(EditableText),
        ),
      );
      expect(field.obscureText, isTrue);
      expect(field.keyboardType, TextInputType.number);

      await tester.enterText(
        find.byKey(const ValueKey('remote_pin_prompt_field')),
        '482913',
      );
      await tester.tap(find.byKey(const ValueKey('remote_prompt_cancel')));
      await tester.pumpAndSettle();
      expect(await result, isNull);
      expect(dialog, findsNothing);
    });

    testWidgets('returns the PIN typed and starts empty every time', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final submit = find.byKey(const ValueKey('remote_pin_prompt_submit'));
      var result = showRemotePinPrompt(context, _pinRequest);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await tester.enterText(
        find.byKey(const ValueKey('remote_pin_prompt_field')),
        '482913',
      );
      await tester.pump();
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(await result, '482913');

      // A retry after PIN_INVALID: fresh field, attempts left shown.
      result = showRemotePinPrompt(
        context,
        const RemotePinRequest(
          kind: RemotePromptKind.pin,
          deviceId: 'target-a',
          deviceName: 'Office PC',
          keyFingerprint: 'SHA256:OfficeKey1234567',
          lastError: RemoteErrorCode.pinInvalid,
          attemptsLeft: 3,
        ),
      );
      await tester.pumpAndSettle();
      expect(_fieldText(tester, 'remote_pin_prompt_field'), isEmpty);
      expect(
        find.text(_l10n.remoteAccessErrorPinInvalidAttempts(3)),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('remote_pin_prompt_field')),
        '135792',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(await result, '135792');
    });

    testWidgets('a locked PIN cannot be sent until the wait ends', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final result = showRemotePinPrompt(
        context,
        const RemotePinRequest(
          kind: RemotePromptKind.pin,
          deviceId: 'target-a',
          deviceName: 'Office PC',
          keyFingerprint: '',
          lastError: RemoteErrorCode.pinLocked,
          retryAfter: Duration(seconds: 30),
        ),
      );
      await tester.pumpAndSettle();
      final submit = find.byKey(const ValueKey('remote_pin_prompt_submit'));
      await tester.enterText(
        find.byKey(const ValueKey('remote_pin_prompt_field')),
        '482913',
      );
      await tester.pump();
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      expect(
        find.byKey(const ValueKey('remote_pin_prompt_error')),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 31));
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(await result, '482913');
    });

    testWidgets('unverified device: shows the fingerprint, continue or not', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      const request = RemotePinRequest(
        kind: RemotePromptKind.unverifiedDevice,
        deviceId: 'target-a',
        deviceName: 'Office PC',
        keyFingerprint: 'SHA256:OfficeKey1234567',
      );
      var result = showRemotePinPrompt(context, request);
      await tester.pumpAndSettle();
      final dialog = find.byKey(const ValueKey('remote_unverified_prompt'));
      expect(_isProtected(tester, dialog), isTrue);
      expect(
        find.text(
          _l10n.remoteAccessSettingsKeyFingerprint('SHA256:OfficeKey1234567'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('remote_prompt_continue')));
      await tester.pumpAndSettle();
      expect(await result, '');

      result = showRemotePinPrompt(context, request);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('remote_prompt_cancel')));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    });

    testWidgets('PIN turned off on the target asks before continuing', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final result = showRemotePinPrompt(
        context,
        const RemotePinRequest(
          kind: RemotePromptKind.pinTurnedOff,
          deviceId: 'target-a',
          deviceName: 'Office PC',
          keyFingerprint: 'SHA256:OfficeKey1234567',
        ),
      );
      await tester.pumpAndSettle();
      final dialog = find.byKey(const ValueKey('remote_pin_turned_off_prompt'));
      expect(_isProtected(tester, dialog), isTrue);
      expect(
        find.text(_l10n.remotePinTurnedOffBody('Office PC')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('remote_prompt_continue')));
      await tester.pumpAndSettle();
      expect(await result, '');
    });
  });

  group('Allow prompt', () {
    testWidgets('returns null after 60 s without an answer', (tester) async {
      final context = await _pumpPlain(tester);
      bool? answer = true;
      var done = false;
      unawaited(
        showRemoteAllowPrompt(context, _allowRequest).then((value) {
          answer = value;
          done = true;
        }),
      );
      await tester.pumpAndSettle();
      final dialog = find.byKey(const ValueKey('remote_allow_prompt'));
      expect(dialog, findsOneWidget);
      expect(_isProtected(tester, dialog), isTrue);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('remote_allow_body')))
            .data,
        _l10n.remotePinAllowBody('Laptop', 'Linux', 'SHA256:LaptopKey1234567'),
      );
      expect(find.text(_l10n.remotePinAllowCountdown(60)), findsOneWidget);
      expect(
        find.byKey(const ValueKey('remote_allow_web_warning')),
        findsNothing,
      );

      await tester.pump(const Duration(seconds: 30));
      expect(find.text(_l10n.remotePinAllowCountdown(30)), findsOneWidget);
      expect(done, isFalse);
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      expect(done, isTrue);
      expect(answer, isNull);
      expect(dialog, findsNothing);
    });

    testWidgets('Allow is true, Deny is false; a Web requester is flagged', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      var result = showRemoteAllowPrompt(context, _allowRequest);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('remote_allow_allow')));
      await tester.pumpAndSettle();
      expect(await result, isTrue);

      result = showRemoteAllowPrompt(
        context,
        const RemoteAllowRequest(
          deviceId: 'browser',
          deviceName: 'Chrome',
          platform: 'web',
          keyFingerprint: 'SHA256:WebKey0123456789',
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('remote_allow_web_warning')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('remote_allow_deny')));
      await tester.pumpAndSettle();
      expect(await result, isFalse);
      // Nothing is left running after an answer.
      await tester.pump(const Duration(seconds: 61));
    });
  });

  group('prompt host', () {
    testWidgets('a PIN prompt opens in the connecting tab\'s pane', (
      tester,
    ) async {
      final context = await _pumpWorkspace(tester);
      final host = RemoteAccessPromptHost(
        context: () => context,
        paneOf: (tabId) => RemotePromptPane(frameId: tabId),
      );
      addTearDown(host.dispose);
      final result = host.askPin('b', _pinRequest);
      await tester.pumpAndSettle();
      final dialog = find.byKey(const ValueKey('remote_pin_prompt'));
      expect(dialog, findsOneWidget);
      final pane = tester.getRect(find.byKey(const ValueKey('pane-b')));
      final box = tester.getRect(find.byType(AlertDialog));
      expect(pane.contains(box.center), isTrue, reason: '$box in $pane');
      expect(
        tester
            .getRect(find.byKey(const ValueKey('pane-a')))
            .contains(box.center),
        isFalse,
      );
      await tester.tap(find.byKey(const ValueKey('remote_prompt_cancel')));
      await tester.pumpAndSettle();
      expect(await result, isNull);
    });

    testWidgets('waiting for approval ends when the handshake moves on', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final progress = ConnectProgress();
      addTearDown(progress.dispose);
      var attempt = progress.begin();
      final host = RemoteAccessPromptHost(
        context: () => context,
        paneOf: (tabId) => RemotePromptPane(frameId: tabId, progress: progress),
        selfFingerprint: () => 'SHA256:ThisDevice123456',
      );
      addTearDown(host.dispose);
      const waiting = RemotePinRequest(
        kind: RemotePromptKind.awaitingApproval,
        deviceId: 'target-a',
        deviceName: 'Office PC',
        keyFingerprint: 'SHA256:OfficeKey1234567',
      );

      // 1. The next prompt about the same device replaces it.
      var result = host.askPin('tab', waiting);
      await _animate(tester);
      final dialog = find.byKey(const ValueKey('remote_waiting_prompt'));
      expect(dialog, findsOneWidget);
      expect(_isProtected(tester, dialog), isTrue);
      expect(
        find.text(_l10n.remotePinThisDeviceKey('SHA256:ThisDevice123456')),
        findsOneWidget,
      );
      final pin = host.askPin('tab', _pinRequest);
      await tester.pumpAndSettle();
      expect(await result, isNull);
      expect(dialog, findsNothing);
      expect(find.byKey(const ValueKey('remote_pin_prompt')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('remote_prompt_cancel')));
      await tester.pumpAndSettle();
      expect(await pin, isNull);

      // 2. The connection attempt ends.
      result = host.askPin('tab', waiting);
      await _animate(tester);
      expect(dialog, findsOneWidget);
      progress.succeed(attempt);
      await _animate(tester);
      expect(await result, isNull);
      expect(dialog, findsNothing);

      // 3. Nothing happens for too long.
      attempt = progress.begin();
      result = host.askPin('tab', waiting);
      await _animate(tester);
      expect(dialog, findsOneWidget);
      await tester.pump(host.waitingLimit - const Duration(seconds: 1));
      expect(dialog, findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await _animate(tester);
      expect(await result, isNull);
      expect(dialog, findsNothing);
    });

    testWidgets('closing the window closes every prompt with null', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final host = RemoteAccessPromptHost(context: () => context);
      final pin = host.askPin(null, _pinRequest);
      await tester.pumpAndSettle();
      final allow = host.askAllow(_allowRequest);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('remote_allow_prompt')), findsOneWidget);
      host.dispose();
      await tester.pumpAndSettle();
      expect(await pin, isNull);
      expect(await allow, isNull);
      expect(find.byType(AlertDialog), findsNothing);
      // A disposed host answers nothing.
      expect(await host.askPin(null, _pinRequest), isNull);
      expect(await host.askAllow(_allowRequest), isNull);
    });

    testWidgets('the Allow prompt times out after approvalTimeout', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final host = RemoteAccessPromptHost(context: () => context);
      addTearDown(host.dispose);
      expect(host.approvalTimeout, const Duration(seconds: 60));
      var done = false;
      bool? answer = true;
      unawaited(
        host.askAllow(_allowRequest).then((value) {
          answer = value;
          done = true;
        }),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 59));
      expect(done, isFalse);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(done, isTrue);
      expect(answer, isNull);
    });

    testWidgets('no window: the request is refused', (tester) async {
      final host = RemoteAccessPromptHost(context: () => null);
      addTearDown(host.dispose);
      expect(await host.askPin('tab', _pinRequest), isNull);
      expect(await host.askAllow(_allowRequest), isNull);
    });
  });

  group('PIN dialogs', () {
    testWidgets('every PIN dialog is protected from MCP', (tester) async {
      final context = await _pumpPlain(tester);
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      )..currentPin = '246810';
      for (final (open, key) in [
        (() => showRemotePinSetDialog(context, api), 'remote_pin_dialog_set'),
        (
          () => showRemotePinChangeDialog(context, api),
          'remote_pin_dialog_change',
        ),
        (
          () => showRemotePinDisableDialog(context, api),
          'remote_pin_dialog_disable',
        ),
        (
          () => showRemotePinResetDialog(context, api),
          'remote_pin_dialog_reset',
        ),
      ]) {
        final result = open();
        await tester.pumpAndSettle();
        final dialog = find.byKey(ValueKey(key));
        expect(dialog, findsOneWidget, reason: key);
        expect(_isProtected(tester, dialog), isTrue, reason: key);
        await tester.tap(find.byKey(const ValueKey('remote_pin_cancel')));
        await tester.pumpAndSettle();
        expect(await result, isFalse, reason: key);
      }
      expect(api.calls, isEmpty);
    });

    testWidgets('PIN fields have no show button (design §12)', (tester) async {
      final context = await _pumpPlain(tester);
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      );
      for (final (open, fields) in [
        (
          () => showRemotePinSetDialog(context, api),
          ['remote_pin_new', 'remote_pin_repeat'],
        ),
        (
          () => showRemotePinChangeDialog(context, api),
          ['remote_pin_current', 'remote_pin_new', 'remote_pin_repeat'],
        ),
        (
          () => showRemotePinDisableDialog(context, api),
          ['remote_pin_current'],
        ),
      ]) {
        final result = open();
        await tester.pumpAndSettle();
        for (final field in fields) {
          expect(find.byKey(ValueKey(field)), findsOneWidget, reason: field);
          expect(
            find.byKey(passwordRevealKey(field)),
            findsNothing,
            reason: field,
          );
        }
        await tester.tap(find.byKey(const ValueKey('remote_pin_cancel')));
        await tester.pumpAndSettle();
        expect(await result, isFalse);
      }
      final prompt = showRemotePinPrompt(context, _pinRequest);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('remote_pin_prompt_field')),
        findsOneWidget,
      );
      expect(
        find.byKey(passwordRevealKey('remote_pin_prompt_field')),
        findsNothing,
      );
      expect(find.byIcon(Icons.visibility_outlined), findsNothing);
      await tester.tap(find.byKey(const ValueKey('remote_prompt_cancel')));
      await tester.pumpAndSettle();
      expect(await prompt, isNull);
    });

    testWidgets('a hard-locked PIN can only be turned off with the password', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.hardLocked),
      )..currentPin = '246810';
      final result = showRemotePinDisableDialog(context, api);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('remote_pin_password')), findsOneWidget);
      expect(find.byKey(const ValueKey('remote_pin_current')), findsNothing);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const ValueKey('remote_pin_use_password')),
            )
            .onPressed,
        isNull,
      );
      await tester.enterText(
        find.byKey(const ValueKey('remote_pin_password')),
        'account-password',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('remote_pin_submit')));
      await tester.pumpAndSettle();
      expect(await result, isTrue);
      expect(api.calls, ['disablePin(pin: null, password: account-password)']);
    });

    testWidgets('a wrong account password on reset is reported, not kept', (
      tester,
    ) async {
      final context = await _pumpPlain(tester);
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      );
      final result = showRemotePinResetDialog(context, api);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('remote_pin_password')),
        'wrong',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('remote_pin_submit')));
      await tester.pumpAndSettle();
      expect(api.calls, ['resetPin(password: wrong, pin: null)']);
      expect(_fieldText(tester, 'remote_pin_password'), isEmpty);
      expect(find.byKey(const ValueKey('remote_pin_error')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('remote_pin_cancel')));
      await tester.pumpAndSettle();
      expect(await result, isFalse);
      expect(api.pinStatus.enabled, isTrue);
    });

    testWidgets('the dialogs fit a phone-sized pane', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizationSetup.delegates,
          supportedLocales: AppLocalizationSetup.locales,
          theme: buildAppTheme(),
          home: const Scaffold(body: SizedBox.expand(key: ValueKey('host'))),
        ),
      );
      final context = tester.element(find.byKey(const ValueKey('host')));
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      );
      final change = showRemotePinChangeDialog(context, api);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('remote_pin_cancel')));
      await tester.pumpAndSettle();
      expect(await change, isFalse);
      final allow = showRemoteAllowPrompt(
        context,
        const RemoteAllowRequest(
          deviceId: 'browser',
          deviceName: 'A browser with a rather long device name',
          platform: 'web',
          keyFingerprint: 'SHA256:WebKey0123456789',
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('remote_allow_deny')));
      await tester.pumpAndSettle();
      expect(await allow, isFalse);
    });
  });
}
