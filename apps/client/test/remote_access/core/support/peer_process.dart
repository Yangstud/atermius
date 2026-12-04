// A second process of the same device for the cross-process tests: plain
// Dart (no Flutter), driving the same files a real instance uses
// (settings.json, owner.lock, instances/, the PIN file of the fake suite).
//
//   dart test/remote_access/core/support/peer_process.dart <root> <scope> <device>
//
// Commands on stdin, one per line; each answers one line on stdout.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/remote_access/core/owner_election.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';

import 'fake_pin_file.dart';

Future<void> main(List<String> args) async {
  final root = args[0];
  final scope = args[1];
  final deviceId = args[2];
  final store = await openRemoteScopeStore(
    rootPath: root,
    scopeName: scope,
    deviceId: deviceId,
    pollInterval: const Duration(milliseconds: 100),
  );
  final directory = store.directoryPath!;
  RemoteOwnerElection? election;
  stdout.writeln('ready');
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    final space = line.indexOf(' ');
    final command = space < 0 ? line : line.substring(0, space);
    final rest = space < 0 ? '' : line.substring(space + 1);
    switch (command) {
      case 'elect':
        final owner = Completer<void>();
        election =
            createOwnerElection(
                scopeDirectory: directory,
                scopeKey: scope,
                retry: const Duration(milliseconds: 100),
              )
              ..onChanged = (value) {
                if (value && !owner.isCompleted) owner.complete();
              };
        election.start();
        await owner.future;
        stdout.writeln('owner');
      case 'deny':
        await store.updateSettings(
          (s) => s.copyWith(
            requesters: {
              ...s.requesters,
              rest: const RemoteRequesterRecord(
                state: RemoteRequesterStateName.denied,
              ),
            },
          ),
        );
        stdout.writeln('denied');
      case 'off':
        await store.updateSettings((s) => s.copyWith(remoteAccess: false));
        stdout.writeln('off');
      case 'pin':
        await FakePinStore.file(directory)
            .update((record) => record.copyWith(enabled: true, pin: rest));
        stdout.writeln('pin');
      case 'instance':
        final record = jsonDecode(rest) as Map<String, Object?>;
        await store.writeInstance(record['instance_id'] as String, record);
        stdout.writeln('written');
      case 'touch':
        await store.touchInstance(rest);
        stdout.writeln('touched');
      case 'instances':
        final records = await store.readInstances(
          staleAfter: const Duration(seconds: 6),
        );
        stdout.writeln(jsonEncode(records));
      case 'settings':
        stdout.writeln(jsonEncode((await store.readSettings()).toJson()));
      case 'exit':
        // The OS releases owner.lock with the process.
        await stdout.flush();
        exit(0);
      default:
        stdout.writeln('unknown');
    }
  }
}
