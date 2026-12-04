// Bridges one TCP socket and one remote channel (protocol §13, §14.1):
// used by the target's egress handler and by the requester's route tunnel.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../contracts.dart';
import '../core/channel_mux.dart' show MuxChannel;

/// Pumps bytes between [socket] and [channel] until both directions ended
/// (CLOSE `eof`), either side failed, or the channel closed. Always
/// destroys [socket] and closes [channel] before it completes.
///
/// * socket → channel: the socket subscription pauses while a chunk waits
///   for credit, so a requester that stops reading pauses the TCP read.
/// * channel → socket: each chunk is written and flushed before the next
///   is read; until then the channel holds back its credit.
/// * TCP EOF becomes CTRL `eof`; the peer's `eof` half-closes the socket
///   after every byte received before it was written.
Future<void> pumpRemoteChannelSocket(Socket socket, RemoteChannel channel) {
  final done = Completer<void>();
  StreamSubscription<Uint8List>? socketSubscription;
  StreamSubscription<Uint8List>? dataSubscription;
  StreamSubscription<Map<String, Object?>>? controlSubscription;
  var finished = false;
  var socketEof = false; // our CTRL eof was sent
  var peerEof = false; // the peer's CTRL eof arrived
  var outputClosed = false; // socket write side half-closed
  var writing = false;
  var finishScheduled = false;

  void finish([String code = 'closed']) {
    if (finished) return;
    finished = true;
    unawaited(socketSubscription?.cancel());
    unawaited(dataSubscription?.cancel());
    unawaited(controlSubscription?.cancel());
    socket.destroy();
    if (!channel.isClosed) unawaited(channel.close(code));
    done.complete();
  }

  void maybeBothEnded() {
    if (socketEof && outputClosed) finish('eof');
  }

  void closeOutput() {
    if (outputClosed || finished) return;
    outputClosed = true;
    // Half-close: the read side stays open until the destination ends it.
    unawaited(socket.close().then((_) {}, onError: (Object _) => finish()));
    maybeBothEnded();
  }

  // The peer's eof follows its DATA on the wire, but CTRL reaches us a
  // microtask later than synchronous DATA, and paused DATA waits in the
  // channel. Close our output only once nothing is held back any more.
  void maybeFinishPeerEof() {
    if (!peerEof || outputClosed || finished || writing || finishScheduled) {
      return;
    }
    finishScheduled = true;
    Timer.run(() {
      finishScheduled = false;
      if (finished || outputClosed || writing) return;
      if (dataSubscription?.isPaused == true) return;
      if (channel is MuxChannel && channel.bufferedBytes > 0) {
        maybeFinishPeerEof();
        return;
      }
      closeOutput();
    });
  }

  socketSubscription = socket.listen(
    (bytes) {
      if (finished) return;
      socketSubscription!.pause();
      channel.send(bytes).then((_) {
        if (!finished) socketSubscription!.resume();
      }, onError: (Object _) => finish());
    },
    onError: (Object _) => finish(),
    onDone: () {
      // Every earlier chunk was sent: the subscription only resumes (and
      // so only delivers done) after the last send completed.
      if (finished || socketEof) return;
      socketEof = true;
      channel
          .sendControl(const {'t': 'eof'})
          .then((_) => maybeBothEnded(), onError: (Object _) => finish());
    },
    cancelOnError: true,
  );

  dataSubscription = channel.data.listen((chunk) {
    if (finished || outputClosed) return;
    try {
      socket.add(chunk);
    } on Object {
      finish();
      return;
    }
    writing = true;
    dataSubscription!.pause();
    socket.flush().then((_) {
      writing = false;
      if (finished) return;
      dataSubscription!.resume();
      maybeFinishPeerEof();
    }, onError: (Object _) => finish());
  }, onError: (Object _) => finish());

  controlSubscription = channel.control.listen((message) {
    if (message['t'] != 'eof' || peerEof) return;
    peerEof = true;
    maybeFinishPeerEof();
  }, onError: (Object _) {});

  unawaited(channel.done.then((_) => finish()));
  return done.future;
}
