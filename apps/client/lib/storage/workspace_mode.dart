import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;

enum WorkspaceMode { server, local, icloud }

/// Overrides [icloudWorkspaceAvailable] in cross-platform widget tests.
@visibleForTesting
bool? debugICloudWorkspaceAvailableOverride;

/// Whether the Apple-native iCloud Workspace mode is offered on this platform.
bool get icloudWorkspaceAvailable =>
    debugICloudWorkspaceAvailableOverride ??
    (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS));

/// Device-local navigation preference. Never stores passwords or Vault keys.
abstract interface class WorkspaceModeStore {
  Future<WorkspaceMode?> read();
  Future<void> write(WorkspaceMode mode);
}

WorkspaceMode? parseWorkspaceMode(String? value) => switch (value?.trim()) {
  'server' => WorkspaceMode.server,
  'local' => WorkspaceMode.local,
  'icloud' => WorkspaceMode.icloud,
  _ => null,
};
