import '../storage/scope.dart';
import '../storage/scope_files.dart';
import '../storage/scope_files_native.dart';

/// peers.json in the scope directory; in memory without an app-support path.
RemoteScopeFiles openPeerScopeFiles(
  RemoteAccessScope scope,
  String? appSupportPath,
) => openRemoteScopeFiles(scope: scope, appSupportPath: appSupportPath);
