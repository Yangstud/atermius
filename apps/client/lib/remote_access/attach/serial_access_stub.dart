import '../../console/local_console_contract.dart';
import 'serial_access.dart';

RemoteSerialAccess platformRemoteSerialAccess() => const _NoSerialAccess();

class _NoSerialAccess implements RemoteSerialAccess {
  const _NoSerialAccess();

  @override
  Future<List<RemoteSerialCandidate>> ports() async => const [];

  @override
  Future<bool> usable(String path) async => false;

  @override
  LocalConsole open(String path, int baudRate) =>
      throw UnsupportedError('serial');
}
