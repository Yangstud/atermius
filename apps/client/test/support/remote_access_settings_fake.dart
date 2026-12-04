// Test doubles for Settings › Remote Access & Security (slice C6).
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records every call; dependency rules follow the C2 controller, so the
/// page is tested against the same refusals it gets in the app.
class FakeRemoteAccessSettings extends ChangeNotifier
    implements RemoteAccessSettingsApi {
  FakeRemoteAccessSettings({
    this.available = true,
    this.unavailableReason,
    this.remoteAccessEnabled = true,
    this.sessionSyncEnabled = false,
    this.connectionState = RemoteAccessConnectionState.online,
    this.pinStatus = const RemotePinStatus(state: RemotePinState.off),
    this.deviceName = 'Office PC',
    this.keyFingerprint = 'SHA256:AbCdEfGh12345678',
    List<RemoteInboundLinkView>? inboundLinks,
    List<RemoteRequesterView>? requesters,
  }) : inboundLinks = inboundLinks ?? [],
       requesters = requesters ?? [];

  @override
  bool available;
  @override
  String? unavailableReason;
  @override
  bool foregroundOnly = false;
  @override
  bool remoteAccessEnabled;
  @override
  bool sessionSyncEnabled;
  @override
  RemoteAccessConnectionState connectionState;
  @override
  RemotePinStatus pinStatus;
  @override
  String deviceName;
  @override
  String keyFingerprint;
  @override
  List<RemoteInboundLinkView> inboundLinks;
  @override
  List<RemoteRequesterView> requesters;

  /// Every call, as `name(args)`. Secrets are recorded so tests can assert
  /// what reached the API; the page itself never shows them.
  final calls = <String>[];

  /// The PIN this device would accept; null when none is set.
  String? currentPin;
  String accountPassword = 'account-password';

  /// Thrown by the next PIN check that fails, instead of PIN_INVALID.
  RemoteAccessException? nextPinError;

  /// Thrown by [setSessionSyncEnabled] when set.
  RemoteAccessException? sessionSyncError;

  void update(void Function(FakeRemoteAccessSettings api) change) {
    change(this);
    notifyListeners();
  }

  bool get _locked => connectionState == RemoteAccessConnectionState.locked;

  @override
  Future<void> setRemoteAccessEnabled(bool enabled) async {
    calls.add('setRemoteAccessEnabled($enabled)');
    if (!available) {
      throw RemoteAccessException(
        unavailableReason ?? RemoteErrorCode.platformUnsupported,
      );
    }
    if (enabled && _locked) {
      throw const RemoteAccessException(RemoteErrorCode.deviceLocked);
    }
    remoteAccessEnabled = enabled;
    connectionState = enabled
        ? RemoteAccessConnectionState.connecting
        : RemoteAccessConnectionState.off;
    if (!enabled) sessionSyncEnabled = false;
    notifyListeners();
  }

  @override
  Future<void> setSessionSyncEnabled(bool enabled) async {
    calls.add('setSessionSyncEnabled($enabled)');
    if (sessionSyncError case final error?) throw error;
    if (enabled && !remoteAccessEnabled) {
      throw const RemoteAccessException(RemoteErrorCode.remoteAccessOff);
    }
    sessionSyncEnabled = enabled;
    notifyListeners();
  }

  @override
  Future<void> setDeviceName(String name) async {
    calls.add('setDeviceName($name)');
    deviceName = name;
    notifyListeners();
  }

  Future<void> _checkPin(String pin) async {
    final error = nextPinError;
    if (error != null) {
      nextPinError = null;
      throw error;
    }
    if (pin != currentPin) {
      pinStatus = RemotePinStatus(
        state: RemotePinState.on,
        consecutiveFailures: pinStatus.consecutiveFailures + 1,
        generation: pinStatus.generation,
      );
      notifyListeners();
      throw const RemoteAccessException(RemoteErrorCode.pinInvalid);
    }
  }

  void _setPin(String? pin) {
    currentPin = pin;
    pinStatus = RemotePinStatus(
      state: pin == null ? RemotePinState.off : RemotePinState.on,
      generation: pinStatus.generation + 1,
    );
    notifyListeners();
  }

  @override
  Future<void> enablePin(String newPin) async {
    calls.add('enablePin($newPin)');
    _setPin(newPin);
  }

  @override
  Future<void> changePin(String currentPin, String newPin) async {
    calls.add('changePin($currentPin, $newPin)');
    await _checkPin(currentPin);
    _setPin(newPin);
  }

  @override
  Future<void> disablePin({String? currentPin, String? accountPassword}) async {
    calls.add('disablePin(pin: $currentPin, password: $accountPassword)');
    if ((currentPin == null) == (accountPassword == null)) {
      throw ArgumentError('exactly one of currentPin or accountPassword');
    }
    if (accountPassword != null) {
      if (accountPassword != this.accountPassword) {
        throw const RemoteAccessException(RemoteErrorCode.passwordInvalid);
      }
    } else {
      await _checkPin(currentPin!);
    }
    _setPin(null);
  }

  @override
  Future<void> resetPin({
    required String accountPassword,
    String? newPin,
  }) async {
    calls.add('resetPin(password: $accountPassword, pin: $newPin)');
    if (accountPassword != this.accountPassword) {
      throw const RemoteAccessException(RemoteErrorCode.passwordInvalid);
    }
    _setPin(newPin);
  }

  @override
  Future<void> disconnectLink(String linkId) async {
    calls.add('disconnectLink($linkId)');
    inboundLinks = [
      for (final link in inboundLinks)
        if (link.linkId != linkId) link,
    ];
    notifyListeners();
  }

  void _setState(String deviceId, RemoteRequesterState state) {
    requesters = [
      for (final r in requesters)
        r.deviceId == deviceId
            ? RemoteRequesterView(
                deviceId: r.deviceId,
                name: r.name,
                platform: r.platform,
                keyFingerprint: r.keyFingerprint,
                state: state,
              )
            : r,
    ];
  }

  @override
  Future<void> revokeDevice(String deviceId) async {
    calls.add('revokeDevice($deviceId)');
    _setState(deviceId, RemoteRequesterState.denied);
    inboundLinks = [
      for (final link in inboundLinks)
        if (link.requesterDeviceId != deviceId) link,
    ];
    notifyListeners();
  }

  @override
  Future<void> allowDevice(String deviceId) async {
    calls.add('allowDevice($deviceId)');
    _setState(deviceId, RemoteRequesterState.allowed);
    notifyListeners();
  }

  @override
  Future<void> revokeAll() async {
    calls.add('revokeAll()');
    for (final r in [...requesters]) {
      _setState(r.deviceId, RemoteRequesterState.denied);
    }
    inboundLinks = [];
    notifyListeners();
  }
}

class FakeAppBackground extends ChangeNotifier
    implements AppBackgroundSettingsApi {
  FakeAppBackground({
    this.backgroundSupported = true,
    this.autoStartSupported = true,
    this.background = false,
    this.autoStart = false,
    this.platformNote,
  });

  @override
  bool backgroundSupported;
  @override
  bool autoStartSupported;
  @override
  bool background;
  @override
  bool autoStart;
  @override
  String? platformNote;

  final calls = <String>[];

  @override
  Future<bool> setBackground(bool enabled) async {
    calls.add('setBackground($enabled)');
    if (!backgroundSupported) return false;
    background = enabled;
    if (!enabled) autoStart = false;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> setAutoStart(bool enabled) async {
    calls.add('setAutoStart($enabled)');
    if (enabled && (!background || !autoStartSupported)) return false;
    autoStart = enabled;
    notifyListeners();
    return true;
  }
}

RemoteInboundLinkView fakeInboundLink({
  String linkId = 'link-1',
  String deviceId = 'device-b',
  String name = 'Laptop',
  String platform = 'macos',
  String fingerprint = 'SHA256:LaptopKey1234567',
  bool pinVerified = true,
  bool serverTerminated = false,
  RemoteRequesterTier tier = RemoteRequesterTier.strong,
  List<RemoteInboundChannelView> channels = const [],
}) => RemoteInboundLinkView(
  linkId: linkId,
  instanceId: 'instance-1',
  requesterDeviceId: deviceId,
  requesterName: name,
  requesterPlatform: platform,
  keyFingerprint: fingerprint,
  authenticatedAt: DateTime.now(),
  pinVerified: pinVerified,
  tier: tier,
  serverTerminated: serverTerminated,
  channels: channels,
  grantId: 'grant-$linkId',
);

/// The app's theme and localizations around [child], at [size].
Future<void> pumpRemoteAccessHost(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(1280, 900),
  TargetPlatform platform = TargetPlatform.windows,
  Locale locale = const Locale('en'),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      localizationsDelegates: AppLocalizationSetup.delegates,
      supportedLocales: AppLocalizationSetup.locales,
      theme: buildAppTheme(
        locale: locale,
        platform: platform,
      ).copyWith(platform: platform),
      home: Scaffold(body: child),
    ),
  );
  await tester.pump();
}
