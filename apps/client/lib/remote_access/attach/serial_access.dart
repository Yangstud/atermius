// Serial ports as a remote requester sees them (protocol §14.5, §14.6):
// the list, the tty check before a spawn, and opening a port without ever
// showing a permission prompt. AppController uses [defaultRemoteSerialAccess];
// tests inject fakes.
import '../../console/local_console_contract.dart';
import 'serial_access_stub.dart'
    if (dart.library.io) 'serial_access_io.dart'
    as platform;

/// One port as the platform reports it (busy is added by the caller, who
/// knows which tabs have a port open).
class RemoteSerialCandidate {
  const RemoteSerialCandidate(this.path, this.label, {this.available = true});
  final String path;
  final String label;

  /// False for an Android adapter without USB access (checked, never asked).
  final bool available;
}

abstract interface class RemoteSerialAccess {
  /// The ports of this device, computed fresh, at most 64.
  Future<List<RemoteSerialCandidate>> ports();

  /// Whether [path] really is a serial device right now: POSIX opens it with
  /// `O_NOCTTY | O_NONBLOCK` and requires `isatty` (a regular file, FIFO,
  /// socket or, without the test switch, a pseudo-terminal fails); Windows
  /// accepts only `COMn` or `\\.\COMn`; Android only an adapter that already
  /// has USB access.
  Future<bool> usable(String path);

  /// Opens [path] for a remote spawn. Never shows a permission prompt.
  LocalConsole open(String path, int baudRate);
}

/// The platform's serial access (none on the Web).
RemoteSerialAccess defaultRemoteSerialAccess() =>
    platform.platformRemoteSerialAccess();

/// At most this many ports are reported (protocol §14.6).
const remoteSerialPortLimit = 64;
