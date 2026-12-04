// Web is never a target (I5), so it never holds the primary election.
import 'owner_election.dart';

RemoteOwnerElection createPlatformOwnerElection(
  String scopeDirectory, {
  required Duration retry,
}) => _NeverOwner();

class _NeverOwner implements RemoteOwnerElection {
  @override
  bool get isOwner => false;

  @override
  set onChanged(void Function(bool owner)? callback) {}

  @override
  void start() {}

  @override
  Future<void> stop() async {}
}
