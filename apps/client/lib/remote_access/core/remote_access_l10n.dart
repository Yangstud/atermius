// Error-code to UI text (design §21.2: every [RemoteErrorCode] is mapped
// here). Codes come from HTTP errors, handshake rejects, channel REJECT,
// LINK_CLOSE and client-local checks; none of them carries secrets.
import '../../l10n/l10n.dart';
import '../contracts.dart';

/// Localized text for [error] (a [RemoteAccessException], a code string or
/// anything else). [deviceName] fills the `{device}` placeholder; unknown
/// devices read as "Unknown device".
String remoteAccessErrorText(
  Object error, {
  String? deviceName,
  AppLocalizations? l10n,
}) {
  final strings = l10n ?? currentL10n;
  final code = switch (error) {
    RemoteAccessException(:final code) => code,
    String value => value,
    _ => RemoteErrorCode.internal,
  };
  final retryAfter = error is RemoteAccessException ? error.retryAfter : null;
  final attemptsLeft = error is RemoteAccessException
      ? error.attemptsLeft
      : null;
  final device = deviceName == null || deviceName.trim().isEmpty
      ? strings.remoteAccessErrorUnknownDevice
      : deviceName;
  final seconds = retryAfter == null
      ? null
      : (retryAfter.inMilliseconds / 1000).ceil();
  return switch (code) {
    RemoteErrorCode.disabled => strings.remoteAccessErrorUnavailable,
    RemoteErrorCode.deviceNotFound => strings.remoteAccessErrorDeviceNotFound(
      device,
    ),
    RemoteErrorCode.linkPendingGone => strings.remoteAccessErrorRequestExpired,
    RemoteErrorCode.loop => strings.remoteAccessErrorLoop,
    RemoteErrorCode.targetOffline => strings.remoteAccessErrorOffline(device),
    RemoteErrorCode.remoteAccessOff => strings.remoteAccessErrorTurnedOff(
      device,
    ),
    RemoteErrorCode.deviceLocked => strings.remoteAccessErrorLocked(device),
    RemoteErrorCode.instanceGone => strings.remoteAccessErrorInstanceGone(
      device,
    ),
    RemoteErrorCode.featureUnavailable =>
      strings.remoteAccessErrorFeatureUnavailable(device),
    RemoteErrorCode.limitReached => strings.remoteAccessErrorLimitReached,
    RemoteErrorCode.rateLimited => strings.remoteAccessErrorRateLimited(
      seconds ?? 60,
    ),
    RemoteErrorCode.busy => strings.remoteAccessErrorBusy,
    RemoteErrorCode.targetTimeout => strings.remoteAccessErrorTimeout(device),
    RemoteErrorCode.accountMismatch => strings.remoteAccessErrorAccountMismatch(
      device,
    ),
    RemoteErrorCode.peerUnknown => strings.remoteAccessErrorPeerUnknown(device),
    RemoteErrorCode.peerKeyChanged => strings.remoteAccessErrorKeyChanged(
      device,
    ),
    RemoteErrorCode.peerDenied => strings.remoteAccessErrorDenied(device),
    RemoteErrorCode.peerNotAllowed => strings.remoteAccessErrorNotAllowed(
      device,
    ),
    RemoteErrorCode.helloReplayed => strings.remoteAccessErrorReplayed,
    RemoteErrorCode.badSignature => strings.remoteAccessErrorBadSignature(
      device,
    ),
    RemoteErrorCode.unsupportedSuite => strings.remoteAccessErrorIncompatible(
      device,
    ),
    RemoteErrorCode.grantUnknown ||
    RemoteErrorCode.grantRevoked => strings.remoteAccessErrorRevoked(device),
    RemoteErrorCode.pinRequired => strings.remoteAccessErrorPinRequired(device),
    RemoteErrorCode.pinInvalid =>
      attemptsLeft == null
          ? strings.remoteAccessErrorPinInvalid
          : strings.remoteAccessErrorPinInvalidAttempts(attemptsLeft),
    RemoteErrorCode.pinLocked =>
      seconds == null
          ? strings.remoteAccessErrorPinLockedLater(device)
          : strings.remoteAccessErrorPinLocked(device, seconds),
    RemoteErrorCode.pinHardLocked => strings.remoteAccessErrorPinHardLocked(
      device,
    ),
    RemoteErrorCode.pinChanged => strings.remoteAccessErrorPinChanged(device),
    RemoteErrorCode.pinCancelled => strings.remoteAccessErrorCancelled,
    RemoteErrorCode.pinAttemptsExhausted =>
      strings.remoteAccessErrorPinAttemptsExhausted(device),
    RemoteErrorCode.targetUnverified =>
      strings.remoteAccessErrorTargetUnverified(device),
    RemoteErrorCode.unverifiedDeclined =>
      strings.remoteAccessErrorUnverifiedDeclined,
    RemoteErrorCode.handshakeRateLimited =>
      strings.remoteAccessErrorHandshakeRateLimited(device),
    RemoteErrorCode.handshakeTimeout =>
      strings.remoteAccessErrorHandshakeTimeout(device),
    RemoteErrorCode.unsupportedKind => strings.remoteAccessErrorUnsupportedKind(
      device,
    ),
    RemoteErrorCode.featureOff => strings.remoteAccessErrorFeatureOff(device),
    RemoteErrorCode.sessionNotFound => strings.remoteAccessErrorSessionNotFound(
      device,
    ),
    RemoteErrorCode.sessionNotAttachable =>
      strings.remoteAccessErrorSessionNotAttachable,
    RemoteErrorCode.targetForbidden => strings.remoteAccessErrorTargetForbidden,
    RemoteErrorCode.targetUnreachable =>
      strings.remoteAccessErrorTargetUnreachable(device),
    RemoteErrorCode.egressTimeout => strings.remoteAccessErrorEgressTimeout(
      device,
    ),
    RemoteErrorCode.dnsFailed => strings.remoteAccessErrorDnsFailed(device),
    RemoteErrorCode.serialBusy => strings.remoteAccessErrorSerialBusy(device),
    RemoteErrorCode.serialUnavailable =>
      strings.remoteAccessErrorSerialUnavailable(device),
    RemoteErrorCode.consoleUnsupported =>
      strings.remoteAccessErrorConsoleUnsupported(device),
    RemoteErrorCode.hostNotFound => strings.remoteAccessErrorHostNotFound(
      device,
    ),
    RemoteErrorCode.hostUnavailable =>
      strings.remoteAccessErrorHostUnavailable(device),
    RemoteErrorCode.channelLimit ||
    RemoteErrorCode.limit => strings.remoteAccessErrorChannelLimit(device),
    RemoteErrorCode.controlBusy => strings.remoteAccessErrorControlBusy,
    RemoteErrorCode.serverGrantInvalid =>
      strings.remoteAccessErrorServerGrantInvalid(device),
    RemoteErrorCode.slowConsumer => strings.remoteAccessErrorSlowConsumer,
    RemoteErrorCode.protocolError => strings.remoteAccessErrorProtocol(device),
    RemoteErrorCode.linkClosed ||
    'closed' ||
    'eof' ||
    'ended' ||
    'detached' ||
    'replaced' => strings.remoteAccessErrorClosed(device),
    RemoteErrorCode.internal => strings.remoteAccessErrorInternal(device),
    RemoteErrorCode.passwordInvalid => strings.remoteAccessErrorPasswordInvalid,
    RemoteErrorCode.platformUnsupported =>
      strings.remoteAccessErrorPlatformUnsupported,
    RemoteErrorCode.noAccount => strings.remoteAccessErrorNoAccount,
    RemoteErrorCode.serverSourceUnconfirmed =>
      strings.remoteAccessErrorServerSourceUnconfirmed,
    _ => strings.remoteAccessErrorGeneric(_safeCode(code)),
  };
}

/// Codes from the network are shown only when they look like codes.
String _safeCode(String code) =>
    RegExp(r'^[A-Z0-9_]{1,48}$').hasMatch(code) ? code : 'ERROR';
