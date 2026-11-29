import 'resident_beacon_stub.dart'
    if (dart.library.io) 'resident_beacon_io.dart'
    as platform;

/// Lets a second start of Atermius find the one whose window sits hidden
/// behind its notification-area icon (resident mode) and bring that window
/// back, instead of opening another window next to an instance the user
/// cannot see.
///
/// Up only while the window is hidden. Nothing but "show your window" can
/// be asked through it.
abstract interface class ResidentBeacon {
  /// Starts answering: [onShow] runs when another start asks for the
  /// window. Never throws; without a beacon a second start simply opens its
  /// own window, as it did before.
  Future<void> raise(Future<void> Function() onShow);

  /// Stops answering and removes the trace [raise] left.
  Future<void> lower();
}

/// Platforms without a hidden window (mobile, macOS, the browser), and
/// tests.
class NoResidentBeacon implements ResidentBeacon {
  const NoResidentBeacon();

  @override
  Future<void> raise(Future<void> Function() onShow) async {}

  @override
  Future<void> lower() async {}
}

ResidentBeacon createResidentBeacon() => platform.createResidentBeacon();

/// For an ordinary start of the main window, before anything is shown:
/// when another Atermius of this user is hidden behind its icon, asks it to
/// show its window and ends this process. Returns (false) in every other
/// case; never throws.
Future<bool> handOverToHiddenInstance() => platform.handOverToHiddenInstance();
