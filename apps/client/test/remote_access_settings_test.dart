import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/remote_access_l10n.dart';
import 'package:aterm_client/ui/mcp_ui_scope.dart';
import 'package:aterm_client/ui/remote_access_settings.dart';
import 'package:aterm_client/ui/settings_scaffold.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/remote_access_settings_fake.dart';
import 'support/settings_navigation.dart';

final _l10n = lookupAppLocalizations(const Locale('en'));

Future<void> _pump(
  WidgetTester tester, {
  FakeRemoteAccessSettings? api,
  FakeAppBackground? background,
  bool localProfile = false,
  Size size = const Size(1280, 1400),
  TargetPlatform platform = TargetPlatform.windows,
}) async {
  final view = localProfile
      ? RemoteAccessSettingsView(background: background ?? FakeAppBackground())
      : RemoteAccessSettingsView(
          remoteAccess: api ?? FakeRemoteAccessSettings(),
          background: background ?? FakeAppBackground(),
        );
  await pumpRemoteAccessHost(
    tester,
    SingleChildScrollView(child: view),
    size: size,
    platform: platform,
  );
}

SwitchListTile _switch(WidgetTester tester, String key) =>
    tester.widget<SwitchListTile>(
      find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(SwitchListTile),
        matchRoot: true,
      ),
    );

Future<void> _tap(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _type(WidgetTester tester, String key, String text) async {
  await tester.enterText(find.byKey(ValueKey(key)), text);
  await tester.pump();
}

/// Lets an AppNotices card time out, so no timer is left at the end.
Future<void> _drainNotices(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 6));
  await tester.pumpAndSettle();
}

bool _isProtected(WidgetTester tester, Finder finder) =>
    McpUiScope.of(tester.element(finder))
        .any((tag) => tag.kind == McpUiTagKind.protected);

void main() {
  group('Startup', () {
    testWidgets('Background and Auto Start never change Remote Access', (
      tester,
    ) async {
      final api = FakeRemoteAccessSettings(remoteAccessEnabled: false);
      final background = FakeAppBackground();
      await _pump(tester, api: api, background: background);

      // Auto Start needs Background Service.
      expect(_switch(tester, 'remote_access_auto_start').onChanged, isNull);

      await _tap(tester, 'remote_access_background');
      expect(background.calls, ['setBackground(true)']);
      expect(_switch(tester, 'remote_access_background').value, isTrue);
      expect(_switch(tester, 'remote_access_auto_start').onChanged, isNotNull);

      await _tap(tester, 'remote_access_auto_start');
      expect(background.calls.last, 'setAutoStart(true)');
      expect(_switch(tester, 'remote_access_auto_start').value, isTrue);

      // Background off takes Auto Start with it.
      await _tap(tester, 'remote_access_background');
      expect(background.calls.last, 'setBackground(false)');
      expect(_switch(tester, 'remote_access_auto_start').value, isFalse);
      expect(_switch(tester, 'remote_access_auto_start').onChanged, isNull);

      expect(api.calls, isEmpty);
      expect(api.remoteAccessEnabled, isFalse);
      expect(_switch(tester, 'remote_access_toggle').value, isFalse);
    });

    testWidgets('unsupported Startup switches are off', (tester) async {
      final background = FakeAppBackground(
        backgroundSupported: true,
        autoStartSupported: false,
        background: true,
      );
      await _pump(tester, background: background);
      // Not supported: the switch is off.
      expect(_switch(tester, 'remote_access_auto_start').onChanged, isNull);

      background.backgroundSupported = false;
      background.notifyListeners();
      await tester.pump();
      expect(_switch(tester, 'remote_access_background').onChanged, isNull);
      expect(
        find.byKey(const ValueKey('remote_access_startup_note')),
        findsOneWidget,
      );
      expect(
        find.text(_l10n.remoteAccessSettingsStartupUnavailable),
        findsOneWidget,
      );
    });

    testWidgets('a refused Background change shows an error notice', (
      tester,
    ) async {
      final background = _RefusingBackground();
      await _pump(tester, background: background);
      await _tap(tester, 'remote_access_background');
      expect(background.calls, ['setBackground(true)']);
      expect(
        find.text(_l10n.remoteAccessSettingsBackgroundFailed),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(_switch(tester, 'remote_access_background').value, isFalse);
      await _drainNotices(tester);
    });

    testWidgets('platform notes are one line each', (tester) async {
      for (final (note, text) in [
        ('ios_foreground_only', _l10n.remoteAccessSettingsForegroundOnly),
        ('web_unsupported', _l10n.remoteAccessSettingsBrowserUnsupported),
        (
          'android_notification_required',
          _l10n.remoteAccessSettingsAndroidNotifications,
        ),
      ]) {
        await _pump(
          tester,
          localProfile: true,
          background: FakeAppBackground(platformNote: note),
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('remote_access_startup_note')),
            matching: find.text(text),
          ),
          findsOneWidget,
          reason: note,
        );
      }
    });

    testWidgets('a local profile shows only the Startup card', (tester) async {
      await _pump(tester, localProfile: true);
      expect(
        find.byKey(const ValueKey('remote_access_startup_card')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('remote_access_card')), findsNothing);
      expect(find.byKey(const ValueKey('remote_pin_card')), findsNothing);
      expect(
        find.byKey(const ValueKey('remote_access_sessions')),
        findsNothing,
      );
    });
  });

  group('Remote access card', () {
    testWidgets('Session Sync is disabled while Remote Access is off, and '
        'turning Remote Access off forces it off', (tester) async {
      final api = FakeRemoteAccessSettings(sessionSyncEnabled: true);
      await _pump(tester, api: api);
      expect(_switch(tester, 'remote_access_session_sync').value, isTrue);
      expect(
        _switch(tester, 'remote_access_session_sync').onChanged,
        isNotNull,
      );

      await _tap(tester, 'remote_access_toggle');
      expect(api.calls, ['setRemoteAccessEnabled(false)']);
      expect(_switch(tester, 'remote_access_session_sync').value, isFalse);
      expect(_switch(tester, 'remote_access_session_sync').onChanged, isNull);
      expect(api.sessionSyncEnabled, isFalse);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('remote_access_status')),
          matching: find.text(_l10n.remoteAccessSettingsStatusOff),
          matchRoot: true,
        ),
        findsOneWidget,
      );

      // A tap on the disabled switch reaches nothing.
      await tester.tap(
        find.byKey(const ValueKey('remote_access_session_sync')),
      );
      await tester.pumpAndSettle();
      expect(api.calls, ['setRemoteAccessEnabled(false)']);
    });

    testWidgets('Session Sync follows the switch while Remote Access is on', (
      tester,
    ) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      );
      await _pump(tester, api: api);
      await _tap(tester, 'remote_access_session_sync');
      expect(api.calls, ['setSessionSyncEnabled(true)']);
      expect(_switch(tester, 'remote_access_session_sync').value, isTrue);
    });

    testWidgets('locked: the status says so and Remote Access cannot change', (
      tester,
    ) async {
      final api = FakeRemoteAccessSettings(
        remoteAccessEnabled: false,
        connectionState: RemoteAccessConnectionState.locked,
        requesters: [
          const RemoteRequesterView(
            deviceId: 'b',
            name: 'Laptop',
            platform: 'linux',
            keyFingerprint: 'SHA256:x',
            state: RemoteRequesterState.denied,
          ),
        ],
      );
      await _pump(tester, api: api);
      expect(find.text(_l10n.remoteAccessSettingsStatusLocked), findsOneWidget);
      expect(_switch(tester, 'remote_access_toggle').onChanged, isNull);
      await tester.tap(find.byKey(const ValueKey('remote_access_toggle')));
      await tester.pumpAndSettle();
      expect(api.calls, isEmpty);

      // Locked with Remote Access on: rows stay, actions are off.
      api.update((api) => api.remoteAccessEnabled = true);
      await tester.pumpAndSettle();
      expect(_switch(tester, 'remote_access_toggle').value, isTrue);
      expect(_switch(tester, 'remote_access_toggle').onChanged, isNull);
      expect(_switch(tester, 'remote_access_session_sync').onChanged, isNull);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const ValueKey('remote_device_allow_again_b')),
            )
            .onPressed,
        isNull,
      );
    });

    testWidgets('status lines follow the connection', (tester) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      );
      await _pump(tester, api: api);
      for (final (state, text) in [
        (
          RemoteAccessConnectionState.online,
          _l10n.remoteAccessSettingsStatusOnline,
        ),
        (
          RemoteAccessConnectionState.connecting,
          _l10n.remoteAccessSettingsStatusConnecting,
        ),
        (
          RemoteAccessConnectionState.offline,
          _l10n.remoteAccessSettingsStatusOffline,
        ),
      ]) {
        api.update((api) => api.connectionState = state);
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('remote_access_status')),
            matching: find.text(text),
            matchRoot: true,
          ),
          findsOneWidget,
          reason: '$state',
        );
      }
      api.update((api) => api.foregroundOnly = true);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('remote_access_foreground_only')),
        findsOneWidget,
      );
    });

    testWidgets('unavailable: reason shown, switch off, no PIN or sessions', (
      tester,
    ) async {
      for (final (reason, text) in [
        (RemoteErrorCode.disabled, _l10n.remoteAccessSettingsStatusNoServer),
        (
          RemoteErrorCode.platformUnsupported,
          _l10n.remoteAccessSettingsStatusUnsupported,
        ),
      ]) {
        final api = FakeRemoteAccessSettings(
          available: false,
          unavailableReason: reason,
          connectionState: RemoteAccessConnectionState.unavailable,
        );
        await _pump(tester, api: api);
        expect(find.text(text), findsOneWidget, reason: reason);
        expect(_switch(tester, 'remote_access_toggle').value, isFalse);
        expect(_switch(tester, 'remote_access_toggle').onChanged, isNull);
        expect(find.byKey(const ValueKey('remote_pin_card')), findsNothing);
        expect(
          find.byKey(const ValueKey('remote_access_session_sync')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('remote_access_sessions')),
          findsNothing,
        );
        expect(api.calls, isEmpty);
      }
    });

    testWidgets('turning Remote Access on with the PIN off offers a PIN', (
      tester,
    ) async {
      final api = FakeRemoteAccessSettings(
        remoteAccessEnabled: false,
        connectionState: RemoteAccessConnectionState.off,
      );
      await _pump(tester, api: api);
      expect(
        find.byKey(const ValueKey('remote_access_pin_off_warning')),
        findsNothing,
      );
      await _tap(tester, 'remote_access_toggle');
      expect(api.calls, ['setRemoteAccessEnabled(true)']);
      expect(
        find.byKey(const ValueKey('remote_pin_dialog_set')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('remote_pin_skip')));
      await tester.pumpAndSettle();
      expect(api.calls, ['setRemoteAccessEnabled(true)']);
      expect(api.remoteAccessEnabled, isTrue);
      // On without a PIN: a one-line warning.
      expect(
        find.byKey(const ValueKey('remote_access_pin_off_warning')),
        findsOneWidget,
      );
    });

    testWidgets('device name and key fingerprint', (tester) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      );
      await _pump(tester, api: api);
      expect(
        find.text(_l10n.remoteAccessSettingsKeyFingerprint(api.keyFingerprint)),
        findsOneWidget,
      );
      final save = find.byKey(const ValueKey('remote_access_device_name_save'));
      expect(tester.widget<OutlinedButton>(save).onPressed, isNull);

      await _type(tester, 'remote_access_device_name', '   ');
      expect(tester.widget<OutlinedButton>(save).onPressed, isNull);

      await _type(tester, 'remote_access_device_name', 'Desk  ');
      await _tap(tester, 'remote_access_device_name_save');
      expect(api.calls, ['setDeviceName(Desk)']);
      expect(
        find.text(_l10n.remoteAccessSettingsDeviceNameSaved),
        findsOneWidget,
      );
      await _drainNotices(tester);

      // Control characters never get in.
      await _type(tester, 'remote_access_device_name', 'A\u0007B');
      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey('remote_access_device_name')),
            )
            .controller!
            .text,
        'AB',
      );

      // Locked: no fingerprint.
      api.update((api) => api.keyFingerprint = '');
      await tester.pump();
      expect(
        find.byKey(const ValueKey('remote_access_key_fingerprint')),
        findsNothing,
      );
    });

    testWidgets('a refusal becomes an error notice, never a SnackBar', (
      tester,
    ) async {
      const refusal = RemoteAccessException(RemoteErrorCode.deviceLocked);
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      )..sessionSyncError = refusal;
      await _pump(tester, api: api);
      await _tap(tester, 'remote_access_session_sync');
      expect(api.calls, ['setSessionSyncEnabled(true)']);
      expect(
        find.text(remoteAccessErrorText(refusal, l10n: _l10n)),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(_switch(tester, 'remote_access_session_sync').value, isFalse);
      await _drainNotices(tester);
    });
  });

  group('PIN card', () {
    testWidgets('enabling the PIN requires a matching double entry', (
      tester,
    ) async {
      final api = FakeRemoteAccessSettings();
      await _pump(tester, api: api);
      expect(
        find.byKey(const ValueKey('remote_pin_web_warning')),
        findsNothing,
      );
      // Change and Reset need a PIN.
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('remote_pin_change')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('remote_pin_reset')),
            )
            .onPressed,
        isNull,
      );

      await _tap(tester, 'remote_pin_toggle');
      final dialog = find.byKey(const ValueKey('remote_pin_dialog_set'));
      expect(dialog, findsOneWidget);
      expect(_isProtected(tester, dialog), isTrue);

      final submit = find.byKey(const ValueKey('remote_pin_submit'));
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);

      await _type(tester, 'remote_pin_new', '482913');
      await _type(tester, 'remote_pin_repeat', '482914');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.text(_l10n.remotePinMismatch), findsOneWidget);
      expect(api.calls, isEmpty);

      // The policy is checked before anything is sent.
      await _type(tester, 'remote_pin_new', '777777');
      await _type(tester, 'remote_pin_repeat', '777777');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.text(_l10n.remotePinAllIdentical), findsOneWidget);
      await _type(tester, 'remote_pin_new', '4829');
      await _type(tester, 'remote_pin_repeat', '4829');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.text(_l10n.remotePinTooShort), findsOneWidget);
      expect(api.calls, isEmpty);

      await _type(tester, 'remote_pin_new', '482913');
      await _type(tester, 'remote_pin_repeat', '482913');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(api.calls, ['enablePin(482913)']);
      expect(dialog, findsNothing);
      expect(find.text(_l10n.remotePinSetDone), findsOneWidget);
      expect(_switch(tester, 'remote_pin_toggle').value, isTrue);
      expect(
        find.byKey(const ValueKey('remote_pin_web_warning')),
        findsOneWidget,
      );
      await _drainNotices(tester);
    });

    testWidgets('disabling requires the current PIN or the account password', (
      tester,
    ) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      )..currentPin = '246810';
      await _pump(tester, api: api);

      await _tap(tester, 'remote_pin_toggle');
      expect(
        find.byKey(const ValueKey('remote_pin_dialog_disable')),
        findsOneWidget,
      );
      final submit = find.byKey(const ValueKey('remote_pin_submit'));
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);

      await _type(tester, 'remote_pin_current', '111222');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(api.calls, ['disablePin(pin: 111222, password: null)']);
      expect(
        find.text(_l10n.remoteAccessErrorPinInvalidAttempts(4)),
        findsOneWidget,
      );
      // A failed PIN is cleared, never kept.
      expect(
        tester
            .widget<EditableText>(
              find.descendant(
                of: find.byKey(const ValueKey('remote_pin_current')),
                matching: find.byType(EditableText),
              ),
            )
            .controller
            .text,
        isEmpty,
      );

      // Switch to the account password.
      await _tap(tester, 'remote_pin_use_password');
      expect(find.byKey(const ValueKey('remote_pin_password')), findsOneWidget);
      await _type(tester, 'remote_pin_password', 'wrong');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('remote_pin_error')),
          matching: find.byType(Text),
        ),
        findsOneWidget,
      );
      expect(api.pinStatus.enabled, isTrue);

      await _type(tester, 'remote_pin_password', 'account-password');
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(
        api.calls.last,
        'disablePin(pin: null, password: account-password)',
      );
      expect(api.pinStatus.enabled, isFalse);
      expect(
        find.byKey(const ValueKey('remote_pin_dialog_disable')),
        findsNothing,
      );
      await _drainNotices(tester);
    });

    testWidgets('disabling with the current PIN', (tester) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      )..currentPin = '246810';
      await _pump(tester, api: api);
      await _tap(tester, 'remote_pin_toggle');
      await _type(tester, 'remote_pin_current', '246810');
      await tester.tap(find.byKey(const ValueKey('remote_pin_submit')));
      await tester.pumpAndSettle();
      expect(api.calls, ['disablePin(pin: 246810, password: null)']);
      expect(_switch(tester, 'remote_pin_toggle').value, isFalse);
      await _drainNotices(tester);
    });

    testWidgets('reset calls resetPin with the password and never shows the '
        'PIN', (tester) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.hardLocked),
      )..currentPin = '246810';
      await _pump(tester, api: api);
      expect(
        find.text(_l10n.remoteAccessSettingsPinStatusHardLocked),
        findsOneWidget,
      );
      // A hard-locked PIN cannot be checked: Change is off, Reset is on.
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('remote_pin_change')),
            )
            .onPressed,
        isNull,
      );

      await _tap(tester, 'remote_pin_reset');
      final dialog = find.byKey(const ValueKey('remote_pin_dialog_reset'));
      expect(dialog, findsOneWidget);
      expect(_isProtected(tester, dialog), isTrue);
      // Only the account password is asked; no PIN field at all.
      expect(find.byKey(const ValueKey('remote_pin_current')), findsNothing);
      expect(find.byKey(const ValueKey('remote_pin_new')), findsNothing);

      await _type(tester, 'remote_pin_password', 'nope');
      await tester.tap(find.byKey(const ValueKey('remote_pin_submit')));
      await tester.pumpAndSettle();
      expect(api.calls, ['resetPin(password: nope, pin: null)']);
      expect(api.pinStatus.state, RemotePinState.hardLocked);
      expect(dialog, findsOneWidget);

      await _type(tester, 'remote_pin_password', 'account-password');
      await tester.tap(find.byKey(const ValueKey('remote_pin_submit')));
      await tester.pumpAndSettle();
      expect(api.calls.last, 'resetPin(password: account-password, pin: null)');
      // The old PIN appears nowhere.
      expect(find.textContaining('246810'), findsNothing);

      // Then an optional new PIN, skippable.
      expect(
        find.byKey(const ValueKey('remote_pin_dialog_set')),
        findsOneWidget,
      );
      await _type(tester, 'remote_pin_new', '935172');
      await _type(tester, 'remote_pin_repeat', '935172');
      for (final field in ['remote_pin_new', 'remote_pin_repeat']) {
        final editable = tester.widget<EditableText>(
          find.descendant(
            of: find.byKey(ValueKey(field)),
            matching: find.byType(EditableText),
          ),
        );
        expect(editable.obscureText, isTrue, reason: field);
      }
      await tester.tap(find.byKey(const ValueKey('remote_pin_submit')));
      await tester.pumpAndSettle();
      expect(api.calls.last, 'enablePin(935172)');
      expect(find.textContaining('935172'), findsNothing);
      expect(find.text(_l10n.remotePinResetDone), findsOneWidget);
      await _drainNotices(tester);
    });

    testWidgets('change: wrong PIN counts, a lock shows a countdown, a hard '
        'lock leads to Reset', (tester) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
      )..currentPin = '246810';
      await _pump(tester, api: api);
      await _tap(tester, 'remote_pin_change');
      expect(
        find.byKey(const ValueKey('remote_pin_dialog_change')),
        findsOneWidget,
      );
      await _type(tester, 'remote_pin_current', '000001');
      await _type(tester, 'remote_pin_new', '135792');
      await _type(tester, 'remote_pin_repeat', '135792');
      final submit = find.byKey(const ValueKey('remote_pin_submit'));
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(api.calls, ['changePin(000001, 135792)']);
      expect(
        find.text(_l10n.remoteAccessErrorPinInvalidAttempts(4)),
        findsOneWidget,
      );

      api.nextPinError = const RemoteAccessException(
        RemoteErrorCode.pinLocked,
        retryAfter: Duration(seconds: 30),
      );
      await _type(tester, 'remote_pin_current', '000002');
      await tester.tap(submit);
      await tester.pump();
      expect(find.text(_l10n.remotePinLockedCountdown(30)), findsOneWidget);
      await _type(tester, 'remote_pin_current', '000003');
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await tester.pump(const Duration(seconds: 10));
      expect(find.text(_l10n.remotePinLockedCountdown(20)), findsOneWidget);
      await tester.pump(const Duration(seconds: 21));
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);

      api.nextPinError = const RemoteAccessException(
        RemoteErrorCode.pinHardLocked,
      );
      api.pinStatus = const RemotePinStatus(state: RemotePinState.hardLocked);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(find.text(_l10n.remotePinHardLocked), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('remote_pin_open_reset')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('remote_pin_dialog_reset')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('remote_pin_cancel')));
      await tester.pumpAndSettle();
      expect(api.calls.where((c) => c.startsWith('resetPin')), isEmpty);
    });

    testWidgets('a timed lock shows when it ends', (tester) async {
      final until = DateTime.now().add(const Duration(minutes: 5));
      final api = FakeRemoteAccessSettings(
        pinStatus: RemotePinStatus(
          state: RemotePinState.locked,
          lockedUntil: until,
          consecutiveFailures: 6,
        ),
      );
      await _pump(tester, api: api);
      final status = tester
          .widget<Text>(find.byKey(const ValueKey('remote_pin_status')))
          .data!;
      expect(status, startsWith('Locked until '));
      // The lock ends by time alone.
      await tester.pump(const Duration(minutes: 5, seconds: 1));
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('remote_pin_status')))
            .data,
        _l10n.remoteAccessSettingsPinStatusOn,
      );
    });
  });

  group('Sessions', () {
    FakeRemoteAccessSettings sessions() => FakeRemoteAccessSettings(
      pinStatus: const RemotePinStatus(state: RemotePinState.on),
      inboundLinks: [
        fakeInboundLink(
          linkId: 'l1',
          deviceId: 'mac',
          name: 'MacBook',
          platform: 'macos',
          fingerprint: 'SHA256:MacKey0123456789',
          channels: [
            RemoteInboundChannelView(
              channelId: 1,
              kind: RemoteChannelKind.attachTerminal,
              openedAt: DateTime.now(),
              hostLabel: 'db-1',
              controlling: true,
            ),
          ],
        ),
        fakeInboundLink(
          linkId: 'l2',
          deviceId: 'browser',
          name: 'Chrome',
          platform: 'web',
          fingerprint: 'SHA256:WebKey0123456789',
          serverTerminated: true,
          pinVerified: false,
          tier: RemoteRequesterTier.limited,
          channels: [
            RemoteInboundChannelView(
              channelId: 1,
              kind: RemoteChannelKind.egressTcp,
              openedAt: DateTime.now(),
              protocol: 'rdp',
              hostLabel: '10.0.0.5:3389',
            ),
          ],
        ),
      ],
      requesters: const [
        RemoteRequesterView(
          deviceId: 'mac',
          name: 'MacBook',
          platform: 'macos',
          keyFingerprint: 'SHA256:MacKey0123456789',
          state: RemoteRequesterState.allowed,
        ),
        RemoteRequesterView(
          deviceId: 'old',
          name: 'Old phone',
          platform: 'android',
          keyFingerprint: 'SHA256:OldKey0123456789',
          state: RemoteRequesterState.denied,
        ),
        RemoteRequesterView(
          deviceId: 'browser',
          name: 'Chrome',
          platform: 'web',
          keyFingerprint: 'SHA256:WebKey0123456789',
          state: RemoteRequesterState.known,
        ),
      ],
    );

    testWidgets('Web label, via Server and fingerprints render', (
      tester,
    ) async {
      await _pump(tester, api: sessions());
      expect(find.byKey(const ValueKey('remote_link_web_l2')), findsOneWidget);
      expect(find.byKey(const ValueKey('remote_link_web_l1')), findsNothing);
      expect(
        find.byKey(const ValueKey('remote_link_via_server_l2')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('remote_device_web_browser')),
        findsOneWidget,
      );
      for (final (key, fingerprint) in [
        ('remote_link_details_l1', 'SHA256:MacKey0123456789'),
        ('remote_link_details_l2', 'SHA256:WebKey0123456789'),
        ('remote_device_details_mac', 'SHA256:MacKey0123456789'),
        ('remote_device_details_old', 'SHA256:OldKey0123456789'),
      ]) {
        expect(
          tester.widget<Text>(find.byKey(ValueKey(key))).data,
          contains(fingerprint),
          reason: key,
        );
      }
      expect(
        find.text('${_l10n.remoteAccessSettingsChannelTerminalControl} · db-1'),
        findsOneWidget,
      );
      expect(
        find.text(
          _l10n.remoteAccessSettingsChannelEgress('RDP', '10.0.0.5:3389'),
        ),
        findsOneWidget,
      );
      expect(find.text(_l10n.remoteAccessSettingsLimited), findsOneWidget);
    });

    testWidgets('Disconnect and Revoke act on one link', (tester) async {
      final api = sessions();
      await _pump(tester, api: api);
      await _tap(tester, 'remote_link_disconnect_l1');
      expect(api.calls, ['disconnectLink(l1)']);
      expect(find.byKey(const ValueKey('remote_link_l1')), findsNothing);
      await _tap(tester, 'remote_link_revoke_l2');
      expect(api.calls.last, 'revokeDevice(browser)');
      expect(
        find.byKey(const ValueKey('remote_sessions_empty')),
        findsOneWidget,
      );
    });

    testWidgets('Allow again calls allowDevice; Allow and Deny on the rest', (
      tester,
    ) async {
      final api = sessions();
      await _pump(tester, api: api);
      await _tap(tester, 'remote_device_allow_again_old');
      expect(api.calls, ['allowDevice(old)']);
      expect(
        find.byKey(const ValueKey('remote_device_deny_old')),
        findsOneWidget,
      );

      await _tap(tester, 'remote_device_allow_browser');
      expect(api.calls.last, 'allowDevice(browser)');

      await _tap(tester, 'remote_device_deny_mac');
      expect(api.calls.last, 'revokeDevice(mac)');
      expect(
        find.byKey(const ValueKey('remote_device_allow_again_mac')),
        findsOneWidget,
      );
    });

    testWidgets('Revoke remote access asks first, then calls revokeAll', (
      tester,
    ) async {
      final api = sessions();
      await _pump(tester, api: api);
      await _tap(tester, 'remote_access_revoke_all');
      final dialog = find.byKey(
        const ValueKey('remote_access_revoke_all_dialog'),
      );
      expect(dialog, findsOneWidget);
      expect(_isProtected(tester, dialog), isTrue);
      expect(
        find.text(_l10n.remoteAccessSettingsRevokeAllBody),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('remote_access_revoke_all_cancel')),
      );
      await tester.pumpAndSettle();
      expect(api.calls, isEmpty);

      await _tap(tester, 'remote_access_revoke_all');
      await tester.tap(
        find.byKey(const ValueKey('remote_access_revoke_all_confirm')),
      );
      await tester.pumpAndSettle();
      expect(api.calls, ['revokeAll()']);
      expect(
        find.byKey(const ValueKey('remote_sessions_empty')),
        findsOneWidget,
      );
      // Everything is denied now: nothing left to revoke.
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('remote_access_revoke_all')),
            )
            .onPressed,
        isNull,
      );
      await _drainNotices(tester);
    });

    testWidgets('no sessions while Remote Access is off', (tester) async {
      final api = sessions()
        ..remoteAccessEnabled = false
        ..connectionState = RemoteAccessConnectionState.off;
      await _pump(tester, api: api);
      expect(
        find.byKey(const ValueKey('remote_access_sessions')),
        findsNothing,
      );
    });
  });

  group('layout', () {
    testWidgets('the section renders at 1280, 800 and 390 without overflow', (
      tester,
    ) async {
      final api = FakeRemoteAccessSettings(
        pinStatus: const RemotePinStatus(state: RemotePinState.on),
        sessionSyncEnabled: true,
        deviceName: 'A rather long device name for a workstation in the lab',
        inboundLinks: [
          for (var i = 0; i < 3; i++)
            fakeInboundLink(
              linkId: 'link-$i',
              deviceId: 'device-$i',
              name: 'Requester device with a long name number $i',
              platform: i == 1 ? 'web' : 'windows',
              serverTerminated: i == 1,
              channels: [
                RemoteInboundChannelView(
                  channelId: 1,
                  kind: RemoteChannelKind.egressTcp,
                  openedAt: DateTime.now(),
                  protocol: 'ssh',
                  hostLabel: 'very-long-hostname.internal.example.com:22',
                ),
              ],
            ),
        ],
        requesters: [
          for (var i = 0; i < 3; i++)
            RemoteRequesterView(
              deviceId: 'device-$i',
              name: 'Requester device with a long name number $i',
              platform: i == 1 ? 'web' : 'android',
              keyFingerprint: 'SHA256:Key$i${'x' * 12}',
              state: RemoteRequesterState.values[i],
            ),
        ],
      )..foregroundOnly = true;
      final background = FakeAppBackground(
        background: true,
        platformNote: 'android_notification_required',
      );
      for (final width in [1280.0, 800.0, 390.0]) {
        await tester.binding.setSurfaceSize(Size(width, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizationSetup.delegates,
            supportedLocales: AppLocalizationSetup.locales,
            home: Scaffold(
              body: SettingsScaffold(
                sections: [
                  SettingsSection(
                    id: remoteAccessSettingsSectionId,
                    title: _l10n.remoteAccessSettingsTitle,
                    icon: Icons.settings_remote_outlined,
                    builder: (_) => RemoteAccessSettingsView(
                      remoteAccess: api,
                      background: background,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await openSettingsCategory(tester, remoteAccessSettingsSectionId);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('remote_access_settings')),
          findsOneWidget,
          reason: 'width $width',
        );
        expect(tester.takeException(), isNull, reason: 'width $width');
        // Scroll through the whole page: every card lays out.
        final scrollable = find
            .ancestor(
              of: find.byKey(const ValueKey('remote_access_settings')),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('remote_access_startup_card')),
          300,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'width $width');
      }
    });
  });
}

/// The platform refuses (a login item that needs approval, for instance).
class _RefusingBackground extends FakeAppBackground {
  @override
  Future<bool> setBackground(bool enabled) async {
    calls.add('setBackground($enabled)');
    return false;
  }
}
