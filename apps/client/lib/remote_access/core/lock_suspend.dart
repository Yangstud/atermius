// Workspace lock (design §7.3b, I31). The local part of a suspend runs
// synchronously in RemoteAccessController.suspend; this file bounds the
// network part (advert locked:true, state.clear) to one budget, so a slow
// or dead server never delays the lock.
import 'dart:async';

import 'package:clock/clock.dart';

/// Runs [steps] in order until they are done or [budget] has elapsed. A
/// failing step does not stop the following ones. Returns true when every
/// step finished in time.
Future<bool> runWithinBudget(
  List<Future<void> Function()> steps, {
  Duration budget = const Duration(seconds: 1),
}) async {
  final deadline = clock.now().add(budget);
  var complete = true;
  for (final step in steps) {
    final left = deadline.difference(clock.now());
    if (left <= Duration.zero) return false;
    try {
      await step().timeout(left);
    } on TimeoutException {
      return false;
    } on Object {
      complete = false;
    }
  }
  return complete;
}
