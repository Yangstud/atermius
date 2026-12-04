import '../storage/scope.dart';
import '../storage/scope_files.dart';
import '../storage/scope_files_web.dart';

/// The Web client keeps only requester pins, in browser storage under the
/// scope prefix (design §16).
RemoteScopeFiles openPeerScopeFiles(
  RemoteAccessScope scope,
  String? appSupportPath,
) => openRemoteScopeFiles(scope: scope, appSupportPath: appSupportPath);
