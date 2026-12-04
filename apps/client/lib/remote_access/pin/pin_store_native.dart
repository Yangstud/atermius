import '../storage/scope.dart';
import '../storage/scope_files.dart';
import '../storage/scope_files_native.dart';

/// pin.json and guard.json live in the scope directory on native platforms.
/// Without an app-support path (unit tests) they are kept in memory.
RemoteScopeFiles? openPinScopeFiles(
  RemoteAccessScope scope,
  String? appSupportPath,
) => openRemoteScopeFiles(scope: scope, appSupportPath: appSupportPath);
