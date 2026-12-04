import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../contracts.dart';

/// Best-effort `NSURLIsExcludedFromBackupKey` for remote-access storage on
/// iOS and macOS through the `atermius/backup_exclusion` channel, which C8
/// implements in the runners (design §16).
///
/// A missing handler or any platform error is ignored: device scoping and
/// the encrypted verifier already protect restored copies.
abstract final class RemoteBackupExclusion {
  static const MethodChannel channel = MethodChannel(
    RemoteAccessProtocol.backupExclusionChannel,
  );

  /// Overridable in tests; null means "decide from the platform".
  @visibleForTesting
  static bool? enabledOverride;

  static bool get _enabled {
    final override = enabledOverride;
    if (override != null) return override;
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;
  }

  /// Asks the runner to exclude [absolutePath] from backups.
  static Future<void> exclude(String absolutePath) async {
    if (!_enabled) return;
    try {
      await channel.invokeMethod<void>('exclude', absolutePath);
    } on MissingPluginException {
      // Older runner or a test host without the channel.
    } on PlatformException {
      // Best effort.
    }
  }
}
