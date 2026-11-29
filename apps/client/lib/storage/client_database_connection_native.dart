import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

/// How long a statement waits for another window's write lock before it
/// fails with "database is locked".
const clientDatabaseBusyTimeout = Duration(seconds: 15);

/// The busy handler of every native connection to a client database.
///
/// Every window of the desktop app (a new window, a Files window, …) is its
/// own process with its own connection to the same database file, so one
/// window regularly finds another holding the write lock. SQLite's built-in
/// `busy_timeout` does not help here: the bundled SQLite is built without
/// `usleep`, sleeps in whole seconds and gives up after a handful of
/// interrupted sleeps (a few hundred milliseconds in practice). This handler
/// waits in short steps for up to [clientDatabaseBusyTimeout]. Drift starts
/// transactions with BEGIN IMMEDIATE, so waiting cannot deadlock.
bool Function(int count) clientDatabaseBusyHandler() {
  Stopwatch? waited;
  return (count) {
    if (count == 0) waited = Stopwatch()..start();
    if (waited!.elapsed >= clientDatabaseBusyTimeout) return false;
    sleep(Duration(milliseconds: count < 10 ? 5 : 25));
    return true;
  };
}

Future<DatabaseConnection> openClientDatabaseConnection({
  required String name,
}) async => driftDatabase(
  name: name,
  native: DriftNativeOptions(
    setup: (database) => database.busyHandler = clientDatabaseBusyHandler(),
  ),
);
