import 'dart:async';
import 'dart:io';

import 'package:aterm_client/platform/native_file_drag.dart';
import 'package:aterm_client/platform/native_file_drag_io.dart';
import 'package:aterm_client/ssh/file_workspace_controller.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/remote_file_workspace.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

// Drags files out of the real file browser (RemoteFileWorkspace) through
// the runner's drag-out bridge (linux/runner/file_drag_out.cc,
// windows/runner/file_drag_out.cpp), without the app's profile and hosts:
//
//   flutter build linux --debug -t tool/file_drag_out_probe.dart
//   PROBE_SSH=127.0.0.1:2222:user:password PROBE_PATH=/srv \
//     [PROBE_PROTOCOL=scp] build/linux/x64/debug/bundle/aterm_client
//
// Connects with a password (any host key), lists PROBE_PATH and fills the
// window with the listing. Each drag that leaves the window and how it ended
// is a line on stdout, as are the download's progress and the folder it went
// to.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  void say(String line) => stdout.writeln('probe: $line');
  final ssh = (Platform.environment['PROBE_SSH'] ?? '').split(':');
  if (ssh.length != 4) {
    say('PROBE_SSH=host:port:user:password is required');
    exit(2);
  }
  final client = SSHClient(
    await SSHSocket.connect(ssh[0], int.parse(ssh[1])),
    username: ssh[2],
    onPasswordRequest: () => ssh[3],
    onVerifyHostKey: (_, _) => true,
  );
  final session = await client.shell();
  final protocol = Platform.environment['PROBE_PROTOCOL'] == 'scp'
      ? SshTransferProtocol.scp
      : SshTransferProtocol.sftp;
  final files = FileWorkspaceController(
    connection: SshConnection(client: client, session: session),
    protocol: protocol,
    initialPath: Platform.environment['PROBE_PATH'] ?? '/',
  );
  NativeFileDragOut.debugInstance = _Logged(ChannelNativeFileDragOut(), say);
  files.addListener(() {
    final activity = files.activity;
    if (activity != null) {
      say(
        'activity ${activity.kind.name} ${activity.name} '
        '${activity.done}/${activity.total}',
      );
    }
  });
  say(
    'connected protocol=${protocol.name} '
    'supported=${NativeFileDragOut.instance.isSupported}',
  );
  runApp(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: Scaffold(body: RemoteFileWorkspace(controller: files)),
    ),
  );
}

class _Logged implements NativeFileDragOut {
  _Logged(this._inner, this._say);

  final NativeFileDragOut _inner;
  final void Function(String line) _say;

  @override
  bool get isSupported => _inner.isSupported;

  @override
  Future<NativeFileDragResult> start(NativeFileDragRequest request) async {
    _say('start ${request.items.map((item) => item.name).join(',')}');
    final result = await _inner.start(
      NativeFileDragRequest(
        items: request.items,
        produce: (target) async {
          _say('produce requested');
          final complete = await request.produce(target);
          final folder = target is DragOutFolderTarget
              ? target.folder.path
              : '?';
          _say('produced complete=$complete folder=$folder');
          return complete;
        },
        abandon: () {
          _say('abandon');
          request.abandon?.call();
        },
      ),
    );
    _say('ended ${result.name}');
    return result;
  }
}
