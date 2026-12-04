// Web is never a remote-access target (I5): it keeps no settings.json. The
// conditional import resolves here only when dart:io is unavailable, and the
// store opener then always uses the in-memory store.
import 'settings_store.dart';

Future<RemoteScopeStore> openNativeScopeStore({
  required String rootPath,
  required String scopeName,
  required String deviceId,
  required Duration pollInterval,
}) async => MemoryRemoteScopeStore.shared(scopeName, deviceId);
