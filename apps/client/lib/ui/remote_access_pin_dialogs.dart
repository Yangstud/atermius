// Remote access dialogs and prompts (design §7.5, §7.10, §7.13, §12, I29):
// the PIN dialogs of Settings (set, change, disable, reset), the requester
// prompts (PIN, unverified device, PIN turned off, waiting for approval) and
// the target's Allow/Deny prompt. Every one opens with showAppDialog in a
// frame (a pane or the Home area) and is wrapped in McpUiProtected, so an AI
// client connected through MCP can neither see nor answer it.
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../remote_access/contracts.dart';
import '../remote_access/core/remote_access_l10n.dart';
import '../remote_access/pin/lockout.dart';
import '../remote_access/pin/pin_policy.dart';
import '../terminal/connect_progress.dart';
import 'app_density.dart';
import 'app_motion.dart';
import 'app_theme.dart';
import 'mcp_ui_protected.dart';
import 'password_field.dart';

/// Display name of a device platform as adverts and `client_hello` carry it.
String remotePlatformLabel(AppLocalizations l10n, String platform) =>
    switch (platform) {
      'windows' => 'Windows',
      'linux' => 'Linux',
      'macos' => 'macOS',
      'android' => 'Android',
      'ios' => 'iOS',
      'web' => l10n.remoteAccessSettingsWeb,
      _ => l10n.remoteAccessSettingsPlatformUnknown,
    };

/// Text for a [RemotePinPolicy] code (I10).
String remotePinPolicyText(AppLocalizations l10n, String code) =>
    switch (code) {
      RemotePinPolicy.tooLong => l10n.remotePinTooLong,
      RemotePinPolicy.allIdentical => l10n.remotePinAllIdentical,
      _ => l10n.remotePinTooShort,
    };

/// PIN fields offer a letters keyboard on phones and tablets; the numeric
/// keypad is the default (I10). Keyboards elsewhere type anything.
bool get _touchKeyboard =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

TextInputType _pinKeyboard(bool letters) =>
    letters ? TextInputType.visiblePassword : TextInputType.number;

/// The raw input limit of a PIN field. The policy counts characters after
/// NFKC normalisation (6-32); this only stops runaway input.
const _pinInputLimit = 64;

Widget _messageLine(
  BuildContext context,
  String text, {
  Color? color,
  Key? key,
  IconData? icon,
}) {
  final tone = color ?? context.palette.red;
  return Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Row(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 16, color: tone),
          const SizedBox(width: 6),
        ],
        Expanded(
          child: Text(text, style: TextStyle(color: tone, height: 1.4)),
        ),
      ],
    ),
  );
}

Widget _keyboardToggle(
  BuildContext context, {
  required bool letters,
  required VoidCallback onPressed,
}) => Align(
  alignment: AlignmentDirectional.centerStart,
  child: TextButton(
    key: const ValueKey('remote_pin_keyboard'),
    onPressed: onPressed,
    child: Text(
      letters
          ? context.l10n.remotePinKeyboardDigits
          : context.l10n.remotePinKeyboardLetters,
    ),
  ),
);

Widget _busyIndicator() => const SizedBox(
  width: 16,
  height: 16,
  child: CircularProgressIndicator(strokeWidth: 2),
);

// ---------------------------------------------------------------------------
// Settings: set, change, disable and reset (design §7.10)

enum _PinOperation { set, change, disable, reset }

enum _PinOutcome { done, reset }

Future<_PinOutcome?> _showPinOperation(
  BuildContext context,
  RemoteAccessSettingsApi api,
  _PinOperation operation, {
  bool skippable = false,
}) {
  if (!context.mounted) return Future.value();
  return showAppDialog<_PinOutcome>(
    context: context,
    barrierDismissible: false,
    builder: (_) => McpUiProtected(
      child: _PinOperationDialog(
        api: api,
        operation: operation,
        skippable: skippable,
      ),
    ),
  );
}

/// "Set PIN": the new PIN twice, then [RemoteAccessSettingsApi.enablePin].
/// [skippable] (after turning Remote Access on, or after a reset) offers
/// Skip instead of Cancel. True when a PIN was set.
Future<bool> showRemotePinSetDialog(
  BuildContext context,
  RemoteAccessSettingsApi api, {
  bool skippable = false,
}) async =>
    await _showPinOperation(
      context,
      api,
      _PinOperation.set,
      skippable: skippable,
    ) ==
    _PinOutcome.done;

/// "Change PIN": the current PIN (checked on this device, counted toward the
/// lockout), then the new PIN twice. A hard-locked PIN offers Reset PIN,
/// which continues with [showRemotePinResetDialog]. True when changed.
Future<bool> showRemotePinChangeDialog(
  BuildContext context,
  RemoteAccessSettingsApi api,
) async {
  final outcome = await _showPinOperation(context, api, _PinOperation.change);
  if (outcome == _PinOutcome.reset && context.mounted) {
    return showRemotePinResetDialog(context, api);
  }
  return outcome == _PinOutcome.done;
}

/// Turning PIN protection off: the current PIN, or the account password
/// (verified locally, I11). True when the PIN was turned off.
Future<bool> showRemotePinDisableDialog(
  BuildContext context,
  RemoteAccessSettingsApi api,
) async =>
    await _showPinOperation(context, api, _PinOperation.disable) ==
    _PinOutcome.done;

/// "Reset PIN" (forgotten PIN or hard lock): the account password, verified
/// locally through [RemoteAccessSettingsApi.resetPin], then an optional new
/// PIN (skipping leaves PIN protection off). True when the PIN was reset.
Future<bool> showRemotePinResetDialog(
  BuildContext context,
  RemoteAccessSettingsApi api,
) async {
  final outcome = await _showPinOperation(context, api, _PinOperation.reset);
  if (outcome != _PinOutcome.done) return false;
  if (context.mounted) {
    await showRemotePinSetDialog(context, api, skippable: true);
  }
  return true;
}

class _PinOperationDialog extends StatefulWidget {
  const _PinOperationDialog({
    required this.api,
    required this.operation,
    required this.skippable,
  });

  final RemoteAccessSettingsApi api;
  final _PinOperation operation;
  final bool skippable;

  @override
  State<_PinOperationDialog> createState() => _PinOperationDialogState();
}

class _PinOperationDialogState extends State<_PinOperationDialog> {
  /// Current PIN, or the account password (disable with password, reset).
  final _secret = TextEditingController();
  final _newPin = TextEditingController();
  final _repeat = TextEditingController();
  late bool _usePassword =
      widget.operation == _PinOperation.reset ||
      (widget.operation == _PinOperation.disable &&
          widget.api.pinStatus.state == RemotePinState.hardLocked);
  bool _letters = false;
  bool _busy = false;
  String? _message;
  DateTime? _lockedUntil;
  bool _hardLocked = false;
  Timer? _ticker;

  _PinOperation get _operation => widget.operation;

  bool get _asksSecret => _operation != _PinOperation.set;

  bool get _asksNewPin =>
      _operation == _PinOperation.set || _operation == _PinOperation.change;

  bool get _locked {
    final until = _lockedUntil;
    return until != null && until.isAfter(clock.now());
  }

  bool get _canSubmit {
    if (_busy) return false;
    if (_asksSecret && _secret.text.isEmpty) return false;
    if (_asksNewPin && (_newPin.text.isEmpty || _repeat.text.isEmpty)) {
      return false;
    }
    // A PIN check cannot run while the PIN is locked; the password can.
    if (!_usePassword && (_locked || _hardLocked)) return false;
    return true;
  }

  @override
  void initState() {
    super.initState();
    for (final controller in [_secret, _newPin, _repeat]) {
      controller.addListener(_onTyped);
    }
    final status = widget.api.pinStatus;
    if (_operation == _PinOperation.change ||
        _operation == _PinOperation.disable) {
      // A hard-locked PIN cannot be checked at all: Change offers Reset,
      // turning it off takes the account password.
      if (status.state == RemotePinState.hardLocked) _hardLocked = true;
      if (status.state == RemotePinState.locked) {
        _startLock(status.lockedUntil);
      }
    }
  }

  void _onTyped() {
    if (_message != null) {
      setState(() => _message = null);
    } else {
      setState(() {});
    }
  }

  void _startLock(DateTime? until) {
    _ticker?.cancel();
    _lockedUntil = until;
    if (until == null || !until.isAfter(clock.now())) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return timer.cancel();
      setState(() {});
      if (!_locked) timer.cancel();
    });
  }

  void _clearSecrets() {
    _secret.clear();
    _newPin.clear();
    _repeat.clear();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    for (final controller in [_secret, _newPin, _repeat]) {
      controller.removeListener(_onTyped);
    }
    _clearSecrets();
    _secret.dispose();
    _newPin.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_canSubmit) return;
    final l10n = context.l10n;
    if (_asksNewPin) {
      final problem = RemotePinPolicy.problem(_newPin.text);
      if (problem != null) {
        setState(() => _message = remotePinPolicyText(l10n, problem));
        return;
      }
      if (RemotePinPolicy.normalize(_newPin.text) !=
          RemotePinPolicy.normalize(_repeat.text)) {
        _repeat.clear();
        setState(() => _message = l10n.remotePinMismatch);
        return;
      }
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    final api = widget.api;
    try {
      switch (_operation) {
        case _PinOperation.set:
          await api.enablePin(_newPin.text);
        case _PinOperation.change:
          await api.changePin(_secret.text, _newPin.text);
        case _PinOperation.disable:
          if (_usePassword) {
            await api.disablePin(accountPassword: _secret.text);
          } else {
            await api.disablePin(currentPin: _secret.text);
          }
        case _PinOperation.reset:
          await api.resetPin(accountPassword: _secret.text);
      }
      _clearSecrets();
      if (mounted) Navigator.of(context).pop(_PinOutcome.done);
    } on Object catch (error) {
      if (!mounted) return;
      // Every attempt is typed again; nothing is kept.
      _secret.clear();
      setState(() {
        _busy = false;
        _showError(error);
      });
    }
  }

  void _showError(Object error) {
    final l10n = context.l10n;
    if (error is FormatException) {
      _message = remotePinPolicyText(l10n, error.message);
      return;
    }
    final code = error is RemoteAccessException ? error.code : null;
    const pinCodes = {
      RemoteErrorCode.pinInvalid,
      RemoteErrorCode.pinLocked,
      RemoteErrorCode.pinHardLocked,
    };
    if (!pinCodes.contains(code)) {
      _message = remoteAccessErrorText(error, l10n: l10n);
      return;
    }
    final exception = error as RemoteAccessException;
    // Read after the failure: a wrong PIN may just have started a lock.
    final status = widget.api.pinStatus;
    if (code == RemoteErrorCode.pinHardLocked ||
        status.state == RemotePinState.hardLocked) {
      _hardLocked = true;
      _lockedUntil = null;
      if (_operation == _PinOperation.disable) _usePassword = true;
      return;
    }
    final now = clock.now();
    final until = exception.retryAfter != null
        ? now.add(exception.retryAfter!)
        : status.state == RemotePinState.locked
        ? status.lockedUntil
        : null;
    if (until != null && until.isAfter(now)) {
      _startLock(until);
      return;
    }
    final left =
        exception.attemptsLeft ??
        (RemotePinLockout.freeAttempts - status.consecutiveFailures);
    _message = left > 0
        ? l10n.remoteAccessErrorPinInvalidAttempts(left)
        : l10n.remoteAccessErrorPinInvalid;
  }

  String _title(AppLocalizations l10n) => switch (_operation) {
    _PinOperation.set => l10n.remotePinSetTitle,
    _PinOperation.change => l10n.remotePinChangeTitle,
    _PinOperation.disable => l10n.remotePinDisableTitle,
    _PinOperation.reset => l10n.remotePinResetTitle,
  };

  String _submitLabel(AppLocalizations l10n) => switch (_operation) {
    _PinOperation.set => l10n.remotePinSetTitle,
    _PinOperation.change => l10n.remotePinChangeTitle,
    _PinOperation.disable => l10n.remotePinTurnOff,
    _PinOperation.reset => l10n.remotePinReset,
  };

  Widget _pinField(
    String key,
    TextEditingController controller,
    String label, {
    bool autofocus = false,
    TextInputAction action = TextInputAction.next,
  }) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: PasswordField(
      fieldKey: ValueKey(key),
      controller: controller,
      enabled: !_busy,
      autofocus: autofocus,
      // PIN fields never show what was typed (design §12).
      canReveal: false,
      keyboardType: _pinKeyboard(_letters),
      textInputAction: action,
      inputFormatters: [LengthLimitingTextInputFormatter(_pinInputLimit)],
      decoration: InputDecoration(labelText: label),
      onSubmitted: action == TextInputAction.done ? (_) => _submit() : null,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = context.palette;
    final secretIsPassword = _usePassword;
    final fields = <Widget>[
      if (_asksSecret)
        secretIsPassword
            ? Padding(
                padding: const EdgeInsets.only(top: 8),
                child: PasswordField(
                  fieldKey: const ValueKey('remote_pin_password'),
                  controller: _secret,
                  enabled: !_busy,
                  autofocus: true,
                  textInputAction: TextInputAction.done,
                  autofillHints: const [AutofillHints.password],
                  decoration: InputDecoration(
                    labelText: l10n.remotePinAccountPassword,
                  ),
                  onSubmitted: (_) => _submit(),
                ),
              )
            : _pinField(
                'remote_pin_current',
                _secret,
                l10n.remotePinCurrent,
                autofocus: true,
                action: _asksNewPin
                    ? TextInputAction.next
                    : TextInputAction.done,
              ),
      if (_asksNewPin) ...[
        _pinField(
          'remote_pin_new',
          _newPin,
          l10n.remotePinNew,
          autofocus: !_asksSecret,
        ),
        _pinField(
          'remote_pin_repeat',
          _repeat,
          l10n.remotePinRepeat,
          action: TextInputAction.done,
        ),
      ],
    ];
    final until = _lockedUntil;
    final now = clock.now();
    return AlertDialog(
      key: ValueKey('remote_pin_dialog_${_operation.name}'),
      title: Text(_title(l10n)),
      content: SizedBox(
        width: appDialogWidth(context, 400),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ...fields,
              if (_touchKeyboard && (_asksNewPin || !secretIsPassword))
                _keyboardToggle(
                  context,
                  letters: _letters,
                  onPressed: () => setState(() => _letters = !_letters),
                ),
              if (_operation == _PinOperation.disable)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    key: const ValueKey('remote_pin_use_password'),
                    onPressed: _busy || _hardLocked
                        ? null
                        : () => setState(() {
                            _secret.clear();
                            _message = null;
                            _usePassword = !_usePassword;
                          }),
                    child: Text(
                      secretIsPassword
                          ? l10n.remotePinUsePin
                          : l10n.remotePinUsePassword,
                    ),
                  ),
                ),
              if (_hardLocked && !secretIsPassword)
                _messageLine(
                  context,
                  l10n.remotePinHardLocked,
                  key: const ValueKey('remote_pin_error'),
                )
              else if (until != null && until.isAfter(now) && !secretIsPassword)
                _messageLine(
                  context,
                  l10n.remotePinLockedCountdown(
                    (until.difference(now).inMilliseconds / 1000).ceil(),
                  ),
                  color: palette.orange,
                  key: const ValueKey('remote_pin_error'),
                )
              else if (_message case final message?)
                _messageLine(
                  context,
                  message,
                  key: const ValueKey('remote_pin_error'),
                ),
            ],
          ),
        ),
      ),
      actions: [
        if (_operation == _PinOperation.change && _hardLocked)
          TextButton(
            key: const ValueKey('remote_pin_open_reset'),
            onPressed: _busy
                ? null
                : () {
                    _clearSecrets();
                    Navigator.of(context).pop(_PinOutcome.reset);
                  },
            child: Text(l10n.remoteAccessSettingsResetPin),
          ),
        TextButton(
          key: ValueKey(
            widget.skippable ? 'remote_pin_skip' : 'remote_pin_cancel',
          ),
          onPressed: _busy
              ? null
              : () {
                  _clearSecrets();
                  Navigator.of(context).pop();
                },
          child: Text(widget.skippable ? l10n.remotePinSkip : l10n.cancel),
        ),
        FilledButton(
          key: const ValueKey('remote_pin_submit'),
          onPressed: _canSubmit ? _submit : null,
          child: _busy ? _busyIndicator() : Text(_submitLabel(l10n)),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Requester prompts (protocol §10.2, §10.3; design §7.5)

/// Answers a requester-side [RemotePinRequest] in a dialog over the frame
/// [frameId] names (the connecting tab's pane), or the current frame.
///
/// - [RemotePromptKind.pin]: a fresh, empty PIN field every time; returns
///   the PIN, or null on Cancel. The PIN is never kept.
/// - [RemotePromptKind.unverifiedDevice], [RemotePromptKind.pinTurnedOff]:
///   returns `''` to continue, null to decline.
/// - [RemotePromptKind.awaitingApproval]: informational; returns null when
///   closed or [dismissed].
///
/// The dialog closes with null as soon as [dismissed] completes.
/// [selfFingerprint] is this device's key, shown while waiting for approval
/// so it can be compared with the target's Allow prompt.
Future<String?> showRemotePinPrompt(
  BuildContext context,
  RemotePinRequest request, {
  String? frameId,
  Future<void>? dismissed,
  String? selfFingerprint,
}) {
  if (!context.mounted) return Future.value();
  return showAppDialog<String>(
    context: context,
    frameId: frameId,
    barrierDismissible: false,
    builder: (_) => McpUiProtected(
      child: _RemotePinPromptDialog(
        request: request,
        dismissed: dismissed,
        selfFingerprint: selfFingerprint,
      ),
    ),
  );
}

/// Closes the dialog [context] is in with [result], once: popped when it is
/// on top, removed otherwise (another dialog may be above it).
void _closeRoute<T>(ModalRoute<T>? route, T? result) {
  if (route == null || !route.isActive) return;
  final navigator = route.navigator;
  if (navigator == null) return;
  if (route.isCurrent) {
    navigator.pop<T>(result);
  } else {
    navigator.removeRoute<T>(route, result);
  }
}

class _RemotePinPromptDialog extends StatefulWidget {
  const _RemotePinPromptDialog({
    required this.request,
    this.dismissed,
    this.selfFingerprint,
  });

  final RemotePinRequest request;
  final Future<void>? dismissed;
  final String? selfFingerprint;

  @override
  State<_RemotePinPromptDialog> createState() => _RemotePinPromptDialogState();
}

class _RemotePinPromptDialogState extends State<_RemotePinPromptDialog> {
  final _pin = TextEditingController();
  ModalRoute<String>? _route;
  bool _letters = false;
  bool _closed = false;
  DateTime? _retryAt;
  Timer? _ticker;

  RemotePinRequest get _request => widget.request;

  @override
  void initState() {
    super.initState();
    _pin.addListener(_onTyped);
    final retry = _request.retryAfter;
    if (_request.kind == RemotePromptKind.pin &&
        retry != null &&
        retry > Duration.zero) {
      _retryAt = clock.now().add(retry);
      _ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted) return timer.cancel();
        setState(() {});
        if (!_waitingForRetry) timer.cancel();
      });
    }
    widget.dismissed?.then((_) {
      if (mounted) _finish(null);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of<String>(context);
  }

  void _onTyped() => setState(() {});

  bool get _waitingForRetry {
    final at = _retryAt;
    return at != null && at.isAfter(clock.now());
  }

  void _finish(String? result) {
    if (_closed) return;
    _closed = true;
    _pin.clear();
    _closeRoute<String>(_route, result);
  }

  void _submit() {
    if (_pin.text.isEmpty || _waitingForRetry) return;
    final pin = _pin.text;
    _finish(pin);
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _pin.removeListener(_onTyped);
    _pin.clear();
    _pin.dispose();
    super.dispose();
  }

  String? _errorText(AppLocalizations l10n) {
    final code = _request.lastError;
    if (code == null) return null;
    final at = _retryAt;
    final now = clock.now();
    return remoteAccessErrorText(
      RemoteAccessException(
        code,
        attemptsLeft: _request.attemptsLeft,
        retryAfter: code == RemoteErrorCode.pinLocked && at != null
            ? (at.isAfter(now) ? at.difference(now) : Duration.zero)
            : _request.retryAfter,
        deviceId: _request.deviceId,
      ),
      deviceName: _request.deviceName,
      l10n: l10n,
    );
  }

  Widget _keyLine(BuildContext context, String fingerprint, {Key? key}) =>
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: SelectableText(
          context.l10n.remoteAccessSettingsKeyFingerprint(fingerprint),
          key: key,
          style: TextStyle(color: context.palette.muted, fontSize: 12.5),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = context.palette;
    final name = _request.deviceName.trim().isEmpty
        ? l10n.remoteAccessErrorUnknownDevice
        : _request.deviceName;
    Widget dialog({
      required String key,
      required String title,
      required List<Widget> body,
      required List<Widget> actions,
    }) => AlertDialog(
      key: ValueKey(key),
      title: Text(title),
      content: SizedBox(
        width: appDialogWidth(context, 400),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: body,
          ),
        ),
      ),
      actions: actions,
    );
    final cancel = TextButton(
      key: const ValueKey('remote_prompt_cancel'),
      onPressed: () => _finish(null),
      child: Text(l10n.cancel),
    );
    switch (_request.kind) {
      case RemotePromptKind.pin:
        final error = _errorText(l10n);
        return dialog(
          key: 'remote_pin_prompt',
          title: l10n.remotePinPromptTitle(name),
          body: [
            if (_request.keyFingerprint.isNotEmpty)
              _keyLine(context, _request.keyFingerprint),
            const SizedBox(height: 8),
            PasswordField(
              fieldKey: const ValueKey('remote_pin_prompt_field'),
              controller: _pin,
              autofocus: true,
              canReveal: false,
              keyboardType: _pinKeyboard(_letters),
              textInputAction: TextInputAction.done,
              inputFormatters: [
                LengthLimitingTextInputFormatter(_pinInputLimit),
              ],
              decoration: InputDecoration(labelText: l10n.remotePinLabel),
              onSubmitted: (_) => _submit(),
            ),
            if (_touchKeyboard)
              _keyboardToggle(
                context,
                letters: _letters,
                onPressed: () => setState(() => _letters = !_letters),
              ),
            if (error != null)
              _messageLine(
                context,
                error,
                key: const ValueKey('remote_pin_prompt_error'),
              ),
            // I5: a PIN typed into the Web client is as safe as the server.
            if (kIsWeb)
              _messageLine(
                context,
                l10n.remoteAccessSettingsPinWebWarning,
                color: palette.orange,
                icon: Icons.warning_amber_rounded,
                key: const ValueKey('remote_pin_prompt_web_warning'),
              ),
          ],
          actions: [
            cancel,
            FilledButton(
              key: const ValueKey('remote_pin_prompt_submit'),
              onPressed: _pin.text.isEmpty || _waitingForRetry ? null : _submit,
              child: Text(l10n.remotePinPromptConnect),
            ),
          ],
        );
      case RemotePromptKind.unverifiedDevice:
        return dialog(
          key: 'remote_unverified_prompt',
          title: l10n.remotePinUnverifiedTitle,
          body: [
            Text(name, style: const TextStyle(fontWeight: FontWeight.w600)),
            _keyLine(
              context,
              _request.keyFingerprint,
              key: const ValueKey('remote_unverified_fingerprint'),
            ),
            _messageLine(
              context,
              l10n.remotePinUnverifiedBody(name),
              color: palette.orange,
              icon: Icons.warning_amber_rounded,
            ),
          ],
          actions: [
            cancel,
            FilledButton(
              key: const ValueKey('remote_prompt_continue'),
              onPressed: () => _finish(''),
              child: Text(l10n.continueLabel),
            ),
          ],
        );
      case RemotePromptKind.pinTurnedOff:
        return dialog(
          key: 'remote_pin_turned_off_prompt',
          title: l10n.remotePinTurnedOffTitle,
          body: [
            Text(l10n.remotePinTurnedOffBody(name)),
            if (_request.keyFingerprint.isNotEmpty)
              _keyLine(context, _request.keyFingerprint),
          ],
          actions: [
            cancel,
            FilledButton(
              key: const ValueKey('remote_prompt_continue'),
              onPressed: () => _finish(''),
              child: Text(l10n.continueLabel),
            ),
          ],
        );
      case RemotePromptKind.awaitingApproval:
        final self = widget.selfFingerprint;
        return dialog(
          key: 'remote_waiting_prompt',
          title: l10n.remotePinWaitingTitle,
          body: [
            Row(
              children: [
                _busyIndicator(),
                const SizedBox(width: 12),
                Expanded(child: Text(l10n.remotePinWaitingBody(name))),
              ],
            ),
            if (self != null && self.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SelectableText(
                  l10n.remotePinThisDeviceKey(self),
                  key: const ValueKey('remote_waiting_self_fingerprint'),
                  style: TextStyle(color: palette.muted, fontSize: 12.5),
                ),
              ),
          ],
          actions: [
            TextButton(
              key: const ValueKey('remote_prompt_close'),
              onPressed: () => _finish(null),
              child: Text(l10n.close),
            ),
          ],
        );
    }
  }
}

// ---------------------------------------------------------------------------
// Target: Allow / Deny (design §7.13)

/// Asks this device's user whether [request]'s device may use this device
/// remotely: true allows, false denies, null (closed, [dismissed], or no
/// answer within [timeout]) refuses without persisting anything.
Future<bool?> showRemoteAllowPrompt(
  BuildContext context,
  RemoteAllowRequest request, {
  String? frameId,
  Duration timeout = const Duration(seconds: 60),
  Future<void>? dismissed,
}) {
  if (!context.mounted) return Future.value();
  return showAppDialog<bool>(
    context: context,
    frameId: frameId,
    barrierDismissible: false,
    builder: (_) => McpUiProtected(
      child: _RemoteAllowDialog(
        request: request,
        timeout: timeout,
        dismissed: dismissed,
      ),
    ),
  );
}

class _RemoteAllowDialog extends StatefulWidget {
  const _RemoteAllowDialog({
    required this.request,
    required this.timeout,
    this.dismissed,
  });

  final RemoteAllowRequest request;
  final Duration timeout;
  final Future<void>? dismissed;

  @override
  State<_RemoteAllowDialog> createState() => _RemoteAllowDialogState();
}

class _RemoteAllowDialogState extends State<_RemoteAllowDialog> {
  ModalRoute<bool>? _route;
  late final DateTime _deadline = clock.now().add(widget.timeout);
  Timer? _timeout;
  Timer? _ticker;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _timeout = Timer(widget.timeout, () {
      if (mounted) _finish(null);
    });
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    widget.dismissed?.then((_) {
      if (mounted) _finish(null);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of<bool>(context);
  }

  void _finish(bool? result) {
    if (_closed) return;
    _closed = true;
    _timeout?.cancel();
    _ticker?.cancel();
    _closeRoute<bool>(_route, result);
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = context.palette;
    final request = widget.request;
    final name = request.deviceName.trim().isEmpty
        ? l10n.remoteAccessErrorUnknownDevice
        : request.deviceName;
    final remaining = _deadline.difference(clock.now());
    final seconds = remaining.isNegative
        ? 0
        : (remaining.inMilliseconds / 1000).ceil();
    return AlertDialog(
      key: const ValueKey('remote_allow_prompt'),
      title: Text(l10n.remotePinAllowTitle),
      content: SizedBox(
        width: appDialogWidth(context, 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.remotePinAllowBody(
                  name,
                  remotePlatformLabel(l10n, request.platform),
                  request.keyFingerprint,
                ),
                key: const ValueKey('remote_allow_body'),
              ),
              if (request.web)
                _messageLine(
                  context,
                  l10n.remotePinAllowWebWarning,
                  color: palette.orange,
                  icon: Icons.warning_amber_rounded,
                  key: const ValueKey('remote_allow_web_warning'),
                ),
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  l10n.remotePinAllowCountdown(seconds),
                  key: const ValueKey('remote_allow_countdown'),
                  style: TextStyle(color: palette.muted, fontSize: 12.5),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('remote_allow_deny'),
          onPressed: () => _finish(false),
          child: Text(l10n.remoteAccessSettingsDeny),
        ),
        FilledButton(
          key: const ValueKey('remote_allow_allow'),
          onPressed: () => _finish(true),
          child: Text(l10n.remoteAccessSettingsAllow),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Shell wiring

/// The pane of a connecting tab, as the shell knows it.
@immutable
class RemotePromptPane {
  const RemotePromptPane({required this.frameId, this.progress});

  /// Dialog frame of the tab (its session id).
  final String frameId;

  /// The tab's connection progress: a "waiting for approval" prompt goes
  /// away once the attempt moves on (connected, failed, stopped, closed).
  final ConnectProgress? progress;
}

/// The requester prompts and the Allow/Deny prompt of one workspace window.
/// The shell installs [askPin] as `AppController.askRemotePin` and
/// [askAllow] as `AppController.askRemoteAllow`, next to `askSshUserInfo`.
class RemoteAccessPromptHost {
  RemoteAccessPromptHost({
    required this._context,
    this._paneOf,
    this._selfFingerprint,
    this.approvalTimeout = const Duration(seconds: 60),
    this.waitingLimit = const Duration(seconds: 120),
  });

  final BuildContext? Function() _context;
  final RemotePromptPane? Function(String tabId)? _paneOf;
  final String Function()? _selfFingerprint;

  /// How long A's user has to answer an Allow/Deny prompt (§7.13).
  final Duration approvalTimeout;

  /// A "waiting for approval" prompt closes by itself after this long (the
  /// handshake cannot last longer, §7.5).
  final Duration waitingLimit;

  final Map<String, Completer<void>> _waiting = {};
  final Completer<void> _closed = Completer<void>();

  bool get disposed => _closed.isCompleted;

  /// `AppController.askRemotePin`: shows [request] in the pane of [tabId]
  /// (the current frame when there is no such tab in this window).
  Future<String?> askPin(String? tabId, RemotePinRequest request) async {
    // Anything new about this device means the handshake moved on.
    _dismissWaiting(request.deviceId);
    final context = _context();
    if (disposed || context == null || !context.mounted) return null;
    final pane = tabId == null ? null : _paneOf?.call(tabId);
    String? self;
    try {
      self = _selfFingerprint?.call();
    } on Object {
      self = null;
    }
    if (request.kind == RemotePromptKind.awaitingApproval) {
      return _showWaiting(context, request, pane, self);
    }
    return showRemotePinPrompt(
      context,
      request,
      frameId: pane?.frameId,
      dismissed: _closed.future,
    );
  }

  Future<String?> _showWaiting(
    BuildContext context,
    RemotePinRequest request,
    RemotePromptPane? pane,
    String? self,
  ) async {
    final dismiss = Completer<void>();
    void end() {
      if (!dismiss.isCompleted) dismiss.complete();
    }

    _waiting[request.deviceId] = dismiss;
    final progress = pane?.progress;
    final attempt = progress?.attempt;
    final loading = progress?.isLoading ?? false;
    void onProgress() {
      final current = progress!;
      if (current.retired ||
          current.attempt != attempt ||
          (loading && !current.isLoading)) {
        end();
      }
    }

    progress?.addListener(onProgress);
    final limit = Timer(waitingLimit, end);
    unawaited(_closed.future.then((_) => end()));
    try {
      return await showRemotePinPrompt(
        context,
        request,
        frameId: pane?.frameId,
        dismissed: dismiss.future,
        selfFingerprint: self,
      );
    } finally {
      limit.cancel();
      progress?.removeListener(onProgress);
      if (identical(_waiting[request.deviceId], dismiss)) {
        _waiting.remove(request.deviceId);
      }
      end();
    }
  }

  void _dismissWaiting(String deviceId) {
    final waiting = _waiting.remove(deviceId);
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  /// `AppController.askRemoteAllow`: a prompt in this window's current frame
  /// that refuses (null) after [approvalTimeout].
  Future<bool?> askAllow(RemoteAllowRequest request) async {
    final context = _context();
    if (disposed || context == null || !context.mounted) return null;
    return showRemoteAllowPrompt(
      context,
      request,
      timeout: approvalTimeout,
      dismissed: _closed.future,
    );
  }

  /// The window is going away: every open prompt closes with null.
  void dispose() {
    if (!_closed.isCompleted) _closed.complete();
    _waiting.clear();
  }
}
