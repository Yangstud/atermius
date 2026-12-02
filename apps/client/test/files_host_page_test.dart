import 'dart:async';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ui/files_host_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const hosts = [
    HostRecord(
      id: 'one',
      name: 'Database',
      address: 'db.example',
      username: 'ops',
    ),
    HostRecord(
      id: 'two',
      name: 'Router',
      address: 'router.example',
      tags: ['edge'],
    ),
    HostRecord(
      id: 'other',
      name: 'Desktop',
      address: 'desk.example',
      protocol: HostProtocol.rdp,
    ),
  ];

  testWidgets(
    'Files filters SSH hosts and passes the selected host and protocol once',
    (tester) async {
      final opened = <(String, SshTransferProtocol)>[];
      final pending = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FilesHostPage(
              hosts: hosts,
              onOpen: (host, protocol) async {
                opened.add((host.id, protocol));
                if (protocol == SshTransferProtocol.scp) await pending.future;
              },
              onShowHosts: () {},
              errorText: (_) => 'failed',
            ),
          ),
        ),
      );
      expect(find.text('Desktop'), findsNothing);
      await tester.tap(find.text('Database'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'EDGE');
      await tester.pump();
      expect(find.text('Database'), findsNothing);
      await tester.tap(find.text('SCP'));
      await tester.pump();
      await tester.tap(find.text('Router'));
      await tester.pump();
      await tester.tap(find.text('Router'));
      expect(opened, [
        ('one', SshTransferProtocol.sftp),
        ('two', SshTransferProtocol.scp),
      ]);
      pending.complete();
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'no-such-host');
      await tester.pump();
      expect(find.text('No matching hosts'), findsOneWidget);
    },
  );

  testWidgets('a workspace without SSH hosts links back to Hosts', (
    tester,
  ) async {
    var clicked = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilesHostPage(
            hosts: [hosts.last],
            onOpen: (_, _) async => fail('no SSH host to open'),
            onShowHosts: () => clicked = true,
            errorText: (_) => 'failed',
          ),
        ),
      ),
    );
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.widgetWithText(TextButton, 'Hosts'));
    expect(clicked, isTrue);
  });
}
