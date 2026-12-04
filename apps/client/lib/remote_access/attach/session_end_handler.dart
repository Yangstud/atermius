// Target side of `session.end` (protocol §14.7): only the device that
// spawned a session may end it; anyone else gets SESSION_NOT_FOUND, exactly
// as for a session that does not exist.
import '../contracts.dart';
import 'terminal_attach_handler.dart';

class SessionEndHandler implements RemoteChannelHandler {
  SessionEndHandler(this.attachments);

  final RemoteTerminalAttachments attachments;

  @override
  String get kind => RemoteChannelKind.sessionEnd;

  @override
  Future<RemoteChannelAcceptance> accept(RemoteInboundOpen open) async {
    if (open.serverTerminated) {
      throw const RemoteAccessException(RemoteErrorCode.unsupportedKind);
    }
    if (open.tier != RemoteRequesterTier.strong) {
      throw const RemoteAccessException(RemoteErrorCode.featureOff);
    }
    final sessionId = open.params['session_id'];
    if (sessionId is! String || sessionId.isEmpty || sessionId.length > 64) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    if (attachments.spawnedBy(sessionId) != open.requesterDeviceId ||
        attachments.host.terminal(sessionId) == null) {
      throw const RemoteAccessException(RemoteErrorCode.sessionNotFound);
    }
    return RemoteChannelAcceptance(
      info: const {},
      window: 4096,
      run: (channel) async {
        try {
          await attachments.endSpawned(sessionId);
        } finally {
          if (!channel.isClosed) {
            await channel.close(RemoteAttachCloseCode.closed);
          }
        }
      },
    );
  }
}
