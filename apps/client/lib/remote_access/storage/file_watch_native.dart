// Change signals for the remote-access scope files (design I15, §16).
// Pure Dart (dart:io), so the two-process tests can run it in a plain
// `dart` process.
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Signals that [name] in [directory] may have changed. Where the platform
/// reports file-system events (inotify, FSEvents, ReadDirectoryChangesW)
/// the signal follows them, plus a slow [safetyInterval] tick for an event
/// the platform dropped; an idle scope then wakes nobody up. Without events,
/// or once the watch fails, it ticks every [pollInterval]. Listeners compare
/// what they read; a spurious signal is harmless.
Stream<void> watchRemoteScopeFile(
  Directory directory,
  String name, {
  required Duration pollInterval,
  Duration safetyInterval = const Duration(seconds: 10),
  bool? eventsSupported,
}) {
  StreamSubscription<FileSystemEvent>? events;
  Timer? timer;
  late final StreamController<void> controller;

  void tick() {
    if (!controller.isClosed) controller.add(null);
  }

  void schedule(Duration interval) {
    timer?.cancel();
    timer = Timer.periodic(interval, (_) => tick());
  }

  // Atomic writes rename `<name>.tmp-…` over `<name>`; depending on the
  // platform the event names either path.
  bool concerns(FileSystemEvent event) {
    if (p.basename(event.path).startsWith(name)) return true;
    return event is FileSystemMoveEvent &&
        event.destination != null &&
        p.basename(event.destination!).startsWith(name);
  }

  void fallBack() {
    final subscription = events;
    if (subscription == null) return;
    events = null;
    unawaited(subscription.cancel());
    schedule(pollInterval);
    tick();
  }

  controller = StreamController<void>(
    onListen: () {
      var watching = false;
      if (eventsSupported ?? FileSystemEntity.isWatchSupported) {
        try {
          events = directory.watch().listen(
            (event) {
              if (concerns(event)) tick();
            },
            onError: (Object _) => fallBack(),
            onDone: fallBack,
          );
          watching = true;
        } on Object {
          events = null;
        }
      }
      schedule(
        watching && safetyInterval > pollInterval
            ? safetyInterval
            : pollInterval,
      );
    },
    onCancel: () {
      timer?.cancel();
      timer = null;
      final subscription = events;
      events = null;
      return subscription?.cancel();
    },
  );
  return controller.stream;
}
