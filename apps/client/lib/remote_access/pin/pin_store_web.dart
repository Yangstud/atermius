import '../storage/scope.dart';
import '../storage/scope_files.dart';

/// The Web client is never a target (design I5), so it has no PIN record.
RemoteScopeFiles? openPinScopeFiles(
  RemoteAccessScope scope,
  String? appSupportPath,
) => null;
