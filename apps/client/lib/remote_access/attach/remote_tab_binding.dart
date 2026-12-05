// Requester-side tab binding and shared attach types (design §21.4, "C4
// adds"). A tab on C that shows a session of device A carries a
// [RemoteTabBinding]; such tabs are never reported or attachable themselves
// (design §8.5: attach depth 1).
import 'package:flutter/foundation.dart';

import '../contracts.dart';

enum RemoteTabMode { view, control }

@immutable
class RemoteTabBinding {
  const RemoteTabBinding({
    required this.deviceId,
    required this.instanceId,
    required this.sessionId,
    required this.protocol,
    required this.mode,
    required this.spawned,
  });
  final String deviceId;
  final String instanceId;
  final String sessionId;
  final RemoteSessionProtocol protocol;
  final RemoteTabMode mode;
  final bool spawned;

  RemoteTabBinding withMode(RemoteTabMode value) => RemoteTabBinding(
    deviceId: deviceId,
    instanceId: instanceId,
    sessionId: sessionId,
    protocol: protocol,
    mode: value,
    spawned: spawned,
  );

  RemoteTabBinding withSessionId(String value) => RemoteTabBinding(
    deviceId: deviceId,
    instanceId: instanceId,
    sessionId: value,
    protocol: protocol,
    mode: mode,
    spawned: spawned,
  );

  /// The target instance for follow-up channels (`session.end`); null
  /// selects the primary.
  RemoteTargetRef get target => RemoteTargetRef(
    deviceId,
    instanceId: instanceId.isEmpty ? null : instanceId,
  );
}

@immutable
class RemoteSerialPort {
  const RemoteSerialPort(
    this.path,
    this.label, {
    this.available = true,
    this.busy = false,
  });
  final String path;
  final String label;
  final bool available;
  final bool busy;

  Map<String, Object?> toJson() => {
    'path': path,
    'label': label,
    'available': available,
    'busy': busy,
  };

  @override
  bool operator ==(Object other) =>
      other is RemoteSerialPort &&
      other.path == path &&
      other.label == label &&
      other.available == available &&
      other.busy == busy;

  @override
  int get hashCode => Object.hash(path, label, available, busy);

  @override
  String toString() =>
      'RemoteSerialPort($path, $label, '
      'available: $available, busy: $busy)';
}

typedef RemoteDesktopAttachOpener = Future<String?> Function(
  RemoteTargetRef target,
  RemoteSessionInfo session, {
  required bool control,
});
