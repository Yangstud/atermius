import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/domain/host_sort.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/ssh/port_forward_runtime.dart';
import 'package:aterm_client/ssh/scp_transfer_types.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/database_quarantine.dart';
import 'package:aterm_client/storage/local_host_repository.dart';
import 'package:aterm_client/storage/local_profile_catalog.dart';
import 'package:aterm_client/storage/local_profile_service.dart';
import 'package:aterm_client/storage/local_vault_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/ui/app_shell.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/cloud_ssh.dart';
import 'package:aterm_client/ui/file_engine_choice.dart';
import 'package:aterm_client/ui/home_add_sharing_row.dart';
import 'package:aterm_client/ui/ios_native/ios_hosts_tab.dart';
import 'package:aterm_client/ui/ios_native/ios_mode.dart';
import 'package:aterm_client/ui/ios_native/ios_workspace_scope.dart';
import 'package:aterm_client/ui/local_profile_flow.dart';
import 'package:aterm_client/ui/remote_file_workspace.dart';
import 'package:aterm_client/ui/window_combinations.dart';
import 'package:aterm_client/ui/workspace_controls.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:uuid/uuid.dart';

import 'support/l10n_fixture.dart';

// Home "Files" is the Hosts page in its files mode: the same search, sort and
// host cards, for SSH Hosts only, and a card asks SFTP or SCP before it opens
// the Host's files.

const _vault = '11111111-1111-4111-8111-111111111111';
const _group = GroupRecord(id: 'group-ops', name: 'Ops');
const _alpha = HostRecord(
  id: 'host-a',
  name: 'Alpha',
  address: 'a.test',
  username: 'u',
  credentialId: 'credential',
  groupId: 'group-ops',
);
const _beta = HostRecord(
  id: 'host-b',
  name: 'Beta',
  address: 'b.test',
  username: 'u',
  credentialId: 'credential',
  groupId: 'group-ops',
);
const _desk = HostRecord(
  id: 'host-rdp',
  name: 'Desk',
  address: 'desk.test',
  port: 3389,
  username: 'u',
  protocol: HostProtocol.rdp,
);

Future<void> _pumpFor(WidgetTester tester, bool Function() done) async {
  for (var attempt = 0; attempt < 100 && !done(); attempt++) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  await tester.pumpAndSettle();
  expect(done(), isTrue);
}

void main() {
  useAppLocaleFixture('en');
  late HostSortController sort;
  setUp(() {
    sort = HostSortController();
    HostSortController.debugInstance = sort;
  });
  tearDown(() => HostSortController.debugInstance = null);

  group('chooseFileEngine', () {
    Future<List<SshTransferProtocol?>> choose(
      WidgetTester tester,
      List<Key> answers, {
      bool iosPhone = false,
      Locale locale = const Locale('en'),
    }) async {
      final results = <SshTransferProtocol?>[];
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          localizationsDelegates: AppLocalizationSetup.delegates,
          supportedLocales: AppLocalizationSetup.locales,
          theme: buildAppTheme(),
          home: IosNativeScope(
            enabled: iosPhone,
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async =>
                      results.add(await chooseFileEngine(context, _alpha)),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      for (final answer in answers) {
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(find.byKey(answer), findsOneWidget);
        await tester.tap(find.byKey(answer));
        await tester.pumpAndSettle();
      }
      return results;
    }

    testWidgets('asks SFTP or SCP for the named host, Cancel opens nothing', (
      tester,
    ) async {
      final results = await choose(tester, const [
        ValueKey('files-open-sftp'),
        ValueKey('files-open-scp'),
        ValueKey('files-open-cancel'),
      ]);
      expect(results, [
        SshTransferProtocol.sftp,
        SshTransferProtocol.scp,
        null,
      ]);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Open files on Alpha'), findsOneWidget);
      // SFTP is the filled default, as "Connect from cloud" is for terminals.
      expect(
        find.ancestor(
          of: find.text('SFTP'),
          matching: find.byKey(const ValueKey('files-open-sftp')),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget(find.byKey(const ValueKey('files-open-sftp'))),
        isA<FilledButton>(),
      );
      expect(
        tester.widget(find.byKey(const ValueKey('files-open-scp'))),
        isA<TextButton>(),
      );
    });

    testWidgets('an iPhone gets an action sheet with the same choices', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        final results = await choose(tester, const [
          ValueKey('files-open-scp'),
          ValueKey('files-open-cancel'),
          ValueKey('files-open-sftp'),
        ], iosPhone: true);
        expect(results, [
          SshTransferProtocol.scp,
          null,
          SshTransferProtocol.sftp,
        ]);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('the title is translated', (tester) async {
      for (final (locale, title) in [
        (const Locale('zh'), '打开 Alpha 的文件'),
        (const Locale('ja'), 'Alpha のファイルを開く'),
        (const Locale('ru'), 'Открыть файлы на Alpha'),
      ]) {
        await choose(tester, const [], locale: locale);
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(find.text(title), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('files-open-cancel')));
        await tester.pumpAndSettle();
      }
    });
  });

  group('cloud Home', () {
    testWidgets(
      'Files is the Hosts page for SSH Hosts and opens SFTP or SCP after asking',
      (tester) async {
        final fixture = await _cloudFixture();
        final app = fixture.app;
        try {
          await tester.binding.setSurfaceSize(const Size(1400, 900));
          await tester.pumpWidget(_cloudShell(app));
          await tester.pumpAndSettle();
          // Hosts: everything, with the terminal-only sections.
          expect(find.byKey(const ValueKey('cloud_home_search')), findsOne);
          expect(find.byKey(const ValueKey('host_connect_host-rdp')), findsOne);
          expect(find.byType(HomeAddSharingRow), findsOneWidget);
          expect(find.byType(WindowCombinationsStrip), findsOneWidget);
          expect(
            find.byKey(const ValueKey('cloud_group_connect_group-ops')),
            findsOneWidget,
          );

          app.showWorkspacePage(WorkspacePage.sftp);
          await tester.pumpAndSettle();
          // Files: the same cards in the same grid, SSH Hosts only, and
          // nothing that only terminals use.
          expect(find.byKey(const ValueKey('cloud_files_search')), findsOne);
          expect(find.byKey(const ValueKey('cloud_home_search')), findsNothing);
          expect(find.byKey(const ValueKey('cloud_files_grid')), findsOne);
          expect(find.byKey(const ValueKey('host_connect_host-a')), findsOne);
          expect(find.byKey(const ValueKey('host_connect_host-b')), findsOne);
          expect(
            find.byKey(const ValueKey('host_connect_host-rdp')),
            findsNothing,
          );
          expect(find.byType(HomeAddSharingRow), findsNothing);
          expect(find.byType(WindowCombinationsStrip), findsNothing);
          expect(find.byType(CloudSshRunningSection), findsNothing);
          expect(
            find.byKey(const ValueKey('cloud_group_connect_group-ops')),
            findsNothing,
          );
          expect(find.text('Search SSH hosts to open their files'), findsOne);

          // The search only searches: a typed command connects nothing.
          final search = find.byKey(const ValueKey('cloud_files_search'));
          await tester.enterText(search, 'ssh root@example.test');
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('quick_connect_action')),
            findsNothing,
          );
          expect(find.text('No matching hosts'), findsOneWidget);
          await tester.enterText(search, 'beta');
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('host_connect_host-a')),
            findsNothing,
          );
          // Enter opens the chooser for the first match.
          await tester.testTextInput.receiveAction(TextInputAction.go);
          await tester.pumpAndSettle();
          expect(find.text('Open files on Beta'), findsOneWidget);
          await tester.tap(find.byKey(const ValueKey('files-open-cancel')));
          await tester.pumpAndSettle();
          await tester.enterText(search, '');
          await tester.pumpAndSettle();

          // Cancel connects nothing and opens nothing.
          final alpha = find.byKey(const ValueKey('host_connect_host-a'));
          await tester.tap(alpha);
          await tester.pumpAndSettle();
          expect(find.text('Open files on Alpha'), findsOneWidget);
          await tester.tap(find.byKey(const ValueKey('files-open-cancel')));
          await tester.pumpAndSettle();
          expect(fixture.calls, isEmpty);
          expect(app.terminalTabs, isEmpty);
          expect(find.byType(RemoteFileWorkspace), findsNothing);
          expect(app.page, WorkspacePage.sftp);

          // SFTP connects the Host and opens its files with SFTP.
          await tester.tap(alpha);
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('files-open-sftp')));
          await _pumpFor(
            tester,
            () => find.byType(RemoteFileWorkspace).evaluate().isNotEmpty,
          );
          var files = tester
              .widget<RemoteFileWorkspace>(find.byType(RemoteFileWorkspace))
              .controller;
          expect(files.protocol, SshTransferProtocol.sftp);
          expect(files.host?.id, _alpha.id);
          expect(fixture.calls, [_alpha.id]);

          // SCP reuses the connection and opens an SCP file window.
          app.showWorkspacePage(WorkspacePage.sftp);
          await tester.pumpAndSettle();
          await tester.tap(alpha);
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const ValueKey('files-open-scp')));
          await _pumpFor(
            tester,
            () => find.byType(RemoteFileWorkspace).evaluate().isNotEmpty,
          );
          files = tester
              .widget<RemoteFileWorkspace>(find.byType(RemoteFileWorkspace))
              .controller;
          expect(files.protocol, SshTransferProtocol.scp);
          expect(files.host?.id, _alpha.id);
          expect(fixture.calls, [_alpha.id]);
          expect(tester.takeException(), isNull);
        } finally {
          await _cleanup(tester, fixture);
        }
      },
    );

    testWidgets('the card menu still offers what it offers on Hosts', (
      tester,
    ) async {
      final fixture = await _cloudFixture();
      final app = fixture.app..page = WorkspacePage.sftp;
      try {
        await tester.binding.setSurfaceSize(const Size(1400, 900));
        await tester.pumpWidget(_cloudShell(app));
        await tester.pumpAndSettle();
        final card = find.byKey(const ValueKey('host_card_header_host-a'));
        await tester.tap(
          find.descendant(of: card, matching: find.byIcon(Icons.more_horiz)),
        );
        await tester.pumpAndSettle();
        for (final id in [
          'host-connect-host-a',
          'host-sftp-host-a',
          'host-scp-host-a',
          'host-edit-host-a',
          'host-delete-host-a',
        ]) {
          expect(find.byKey(ValueKey(id)), findsOneWidget, reason: id);
        }
        // Its SCP entry opens SCP directly, as on Hosts.
        await tester.tap(find.byKey(const ValueKey('host-scp-host-a')));
        await _pumpFor(
          tester,
          () => find.byType(RemoteFileWorkspace).evaluate().isNotEmpty,
        );
        expect(
          tester
              .widget<RemoteFileWorkspace>(find.byType(RemoteFileWorkspace))
              .controller
              .protocol,
          SshTransferProtocol.scp,
        );
      } finally {
        await _cleanup(tester, fixture);
      }
    });

    testWidgets('without SSH Hosts Files points to Hosts', (tester) async {
      final fixture = await _cloudFixture(hosts: const [_desk]);
      final app = fixture.app..page = WorkspacePage.sftp;
      try {
        await tester.binding.setSurfaceSize(const Size(1400, 900));
        await tester.pumpWidget(_cloudShell(app));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('cloud_files_no_ssh_hosts')),
          findsOneWidget,
        );
        expect(find.text('No SSH hosts'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('cloud_files_show_hosts')));
        await tester.pumpAndSettle();
        expect(app.page, WorkspacePage.hosts);
        expect(find.byKey(const ValueKey('host_connect_host-rdp')), findsOne);
      } finally {
        await _cleanup(tester, fixture);
      }
    });

    testWidgets('a narrow window lists the same cards', (tester) async {
      final fixture = await _cloudFixture();
      final app = fixture.app..page = WorkspacePage.sftp;
      try {
        await tester.binding.setSurfaceSize(const Size(340, 800));
        await tester.pumpWidget(_cloudShell(app));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('cloud_files_list')), findsOneWidget);
        expect(find.byKey(const ValueKey('host_connect_host-b')), findsOne);
        expect(tester.takeException(), isNull);
      } finally {
        await _cleanup(tester, fixture);
      }
    });
  });

  group('local Home', () {
    late Directory directory;
    late LocalProfileCatalog catalog;
    late LocalProfileService profileService;
    late VaultCrypto crypto;
    late LocalProfileRecord profileRecord;
    late Map<String, String> ids;
    late String groupId;
    late List<LocalVaultDatabase> openedDatabases;

    setUpAll(() async {
      crypto = VaultCrypto(await SodiumSumoInit.init());
    });

    Future<void> seed(List<HostRecord> hosts) async {
      directory = await Directory.systemTemp.createTemp('atermius-files-home-');
      catalog = LocalProfileCatalog.forTesting(
        NativeDatabase(File('${directory.path}/catalog.sqlite')),
      );
      profileService = LocalProfileService(catalog: catalog, crypto: crypto);
      final profile = await profileService.create(password: _password);
      profileRecord = profile.record;
      final database = await LocalVaultDatabase.openForTesting(
        executor: NativeDatabase(File('${directory.path}/vault.sqlite')),
        profileId: profileRecord.profileId,
        localDataDomainId: profileRecord.localDataDomainId,
        localVaultId: profileRecord.localVaultId,
      );
      final repository = LocalHostRepository(
        database: database,
        profile: profile,
        crypto: crypto,
      );
      groupId = (await repository.createGroup(
        GroupRecord(id: const Uuid().v4(), name: 'Ops'),
      )).id;
      ids = {};
      for (final host in hosts) {
        ids[host.name] = (await repository.createHost(
          host.copyWith(groupId: groupId, clearCredential: true),
        )).id;
      }
      await database.close();
      await profile.lock();
      openedDatabases = [];
    }

    tearDown(() async {
      for (final database in openedDatabases.reversed) {
        try {
          await database.close();
        } on Object {
          // LocalProfileFlow may already have closed it.
        }
      }
      await catalog.close();
      if (await directory.exists()) await directory.delete(recursive: true);
    });

    Future<void> pumpUntilIdle(WidgetTester tester) async {
      var idle = 0;
      for (var attempt = 0; attempt < 100 && idle < 4; attempt++) {
        await tester.pump(const Duration(milliseconds: 50));
        final waiting =
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty ||
            find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
        idle = waiting ? 0 : idle + 1;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
    }

    Future<void> openProfile(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme().copyWith(platform: TargetPlatform.windows),
          home: LocalProfileFlow(
            catalog: catalog,
            service: profileService,
            crypto: crypto,
            onExit: () {},
            quarantineRegistry: DatabaseQuarantineRegistry(),
            databaseFactory: (profile, {required mode}) async {
              final record = profile.record;
              final database = await LocalVaultDatabase.openForTesting(
                executor: NativeDatabase(
                  File('${directory.path}/vault.sqlite'),
                ),
                profileId: record.profileId,
                localDataDomainId: record.localDataDomainId,
                localVaultId: record.localVaultId,
                mode: mode,
              );
              openedDatabases.add(database);
              return database;
            },
          ),
        ),
      );
      await pumpUntilIdle(tester);
      await tester.tap(
        find.byKey(ValueKey('local_profile_${profileRecord.profileId}')),
      );
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('local_profile_unlock_password')),
        _password,
      );
      await tester.tap(
        find.byKey(const ValueKey('local_profile_unlock_button')),
      );
      await pumpUntilIdle(tester);
    }

    Future<void> closeFlow(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      for (var i = 0; i < 20; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      await tester.pump(const Duration(seconds: 5));
    }

    testWidgets('Files is the Hosts page for SSH Hosts and asks SFTP or SCP', (
      tester,
    ) async {
      await tester.runAsync(() => seed(const [_alpha, _beta, _desk]));
      await openProfile(tester);
      Finder card(String name) =>
          find.byKey(ValueKey('local_host_${ids[name]}'));
      // Hosts: everything, with the terminal-only sections.
      expect(card('Desk'), findsOneWidget);
      expect(find.byType(HomeAddSharingRow), findsOneWidget);
      expect(find.byType(WindowCombinationsStrip), findsOneWidget);
      expect(find.byKey(ValueKey('local_host_group_$groupId')), findsOne);
      await tester.enterText(
        find.byKey(const ValueKey('local_home_search')),
        'alp',
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('home_nav_files')));
      await tester.pumpAndSettle();
      // Files keeps its own search text.
      final search = find.byKey(const ValueKey('local_files_search'));
      expect(search, findsOneWidget);
      expect(tester.widget<TextField>(search).controller!.text, isEmpty);
      expect(find.byKey(const ValueKey('local_files_list')), findsOneWidget);
      expect(card('Alpha'), findsOneWidget);
      expect(card('Beta'), findsOneWidget);
      expect(card('Desk'), findsNothing);
      expect(find.byType(HomeAddSharingRow), findsNothing);
      expect(find.byType(WindowCombinationsStrip), findsNothing);
      expect(find.byKey(ValueKey('local_host_group_$groupId')), findsNothing);

      await tester.enterText(search, 'ssh root@example.test');
      await tester.pump();
      expect(find.byKey(const ValueKey('quick_connect_action')), findsNothing);
      expect(find.text('No matching hosts'), findsOneWidget);
      await tester.enterText(search, 'beta');
      await tester.pump();
      expect(card('Alpha'), findsNothing);
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      expect(find.text('Open files on Beta'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('files-open-cancel')));
      await tester.pumpAndSettle();
      await tester.enterText(search, '');
      await tester.pump();

      // Cancel connects nothing: no session tab appears.
      await tester.tap(card('Alpha'));
      await tester.pumpAndSettle();
      expect(find.text('Open files on Alpha'), findsOneWidget);
      expect(find.byKey(const ValueKey('files-open-sftp')), findsOneWidget);
      expect(find.byKey(const ValueKey('files-open-scp')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('files-open-cancel')));
      await tester.pumpAndSettle();
      expect(find.text('Open files on Alpha'), findsNothing);
      expect(
        find.byKey(
          const ValueKey('connect_progress_pane'),
          skipOffstage: false,
        ),
        findsNothing,
      );
      expect(search, findsOneWidget);
      await closeFlow(tester);
    });

    testWidgets('without SSH Hosts Files points to Hosts', (tester) async {
      await tester.runAsync(() => seed(const [_desk]));
      await openProfile(tester);
      await tester.tap(find.byKey(const ValueKey('home_nav_files')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local_files_no_ssh_hosts')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('local_files_show_hosts')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local_home_search')), findsOneWidget);
      expect(find.byKey(ValueKey('local_host_${ids['Desk']}')), findsOneWidget);
      await closeFlow(tester);
    });
  });

  group('iPhone Home', () {
    Future<void> pumpTab(WidgetTester tester, IosWorkspaceData data) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizationSetup.delegates,
          supportedLocales: AppLocalizationSetup.locales,
          theme: ThemeData(platform: TargetPlatform.iOS),
          home: IosNativeScope(
            enabled: true,
            child: IosWorkspaceScope(
              data: data,
              child: const IosHostsTab(files: true),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('the Files tab lists SSH Hosts and asks SFTP or SCP', (
      tester,
    ) async {
      final search = TextEditingController();
      final filesSearch = TextEditingController();
      addTearDown(search.dispose);
      addTearDown(filesSearch.dispose);
      final opened = <(String, SshTransferProtocol)>[];
      final connected = <String>[];
      await pumpTab(
        tester,
        IosWorkspaceData(
          hosts: const [_alpha, _beta, _desk],
          groups: const [_group],
          search: search,
          filesSearch: filesSearch,
          connect: (host) => connected.add(host.id),
          edit: (_) {},
          delete: (_) {},
          hostActions: (_) => const [],
          openHostFiles: (host, protocol) => opened.add((host.id, protocol)),
          addMenu: [
            [
              WorkspaceAction(
                'local_host_add',
                'New SSH host',
                Icons.add,
                () {},
              ),
            ],
          ],
        ),
      );
      expect(find.byKey(const ValueKey('ios_files_tab')), findsOneWidget);
      expect(find.text('Files'), findsWidgets);
      List<String> rows() => tester
          .widgetList<IosHostRow>(find.byType(IosHostRow))
          .map((row) => row.host.id)
          .toList();
      expect(rows(), unorderedEquals([_alpha.id, _beta.id]));
      expect(find.byKey(const ValueKey('ios_hosts_add_button')), findsNothing);
      expect(
        find.byKey(const ValueKey('local_host_group_group-ops')),
        findsNothing,
      );

      await tester.enterText(
        find.byKey(const ValueKey('local_files_search')),
        'ssh root@example.test',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('quick_connect_action')), findsNothing);
      expect(search.text, isEmpty, reason: 'Hosts keeps its own search');
      await tester.enterText(
        find.byKey(const ValueKey('local_files_search')),
        '',
      );
      await tester.pumpAndSettle();

      for (final answer in const [
        ValueKey('files-open-cancel'),
        ValueKey('files-open-sftp'),
        ValueKey('files-open-scp'),
      ]) {
        await tester.tap(find.byKey(const ValueKey('local_host_host-a')));
        await tester.pumpAndSettle();
        expect(find.text('Open files on Alpha'), findsOneWidget);
        await tester.tap(find.byKey(answer));
        await tester.pumpAndSettle();
      }
      expect(opened, [
        (_alpha.id, SshTransferProtocol.sftp),
        (_alpha.id, SshTransferProtocol.scp),
      ]);
      expect(connected, isEmpty);
    });

    testWidgets('without SSH Hosts the Files tab points to Hosts', (
      tester,
    ) async {
      final search = TextEditingController();
      addTearDown(search.dispose);
      var shown = 0;
      await pumpTab(
        tester,
        IosWorkspaceData(
          hosts: const [_desk],
          groups: const [],
          search: search,
          connect: (_) {},
          edit: (_) {},
          delete: (_) {},
          hostActions: (_) => const [],
          showHosts: () => shown++,
        ),
      );
      expect(
        find.byKey(const ValueKey('ios_files_no_ssh_hosts')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('ios_files_show_hosts')));
      expect(shown, 1);
    });
  });

  testWidgets('Files renders like Hosts (PNG for a visual check)', (
    tester,
  ) async {
    final out = Platform.environment['ATERMIUS_FILES_HOME_PNG_DIR'];
    final fixture = await _cloudFixture(
      hosts: [
        _alpha,
        _beta,
        _desk,
        for (var i = 1; i <= 7; i++)
          HostRecord(
            id: 'node-$i',
            name: 'node-$i',
            address: 'node-$i.test',
            username: 'ops',
            tags: i.isEven ? const ['web'] : const [],
          ),
      ],
    );
    final app = fixture.app;
    try {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(key: boundary, child: _cloudShell(app)),
      );
      await tester.pumpAndSettle();
      Future<void> shoot(String name) async {
        if (out == null) return;
        final render =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final bytes = await tester.runAsync(() async {
          final image = await render.toImage();
          final data = await image.toByteData(format: ImageByteFormat.png);
          return data!.buffer.asUint8List();
        });
        await tester.runAsync(
          () => File('$out/$name.png').writeAsBytes(bytes!),
        );
      }

      await shoot('hosts');
      final hostsCard = tester.getSize(
        find.byKey(const ValueKey('host_connect_host-a')),
      );
      app.showWorkspacePage(WorkspacePage.sftp);
      await tester.pumpAndSettle();
      await shoot('files');
      // The same card, the same size.
      expect(
        tester.getSize(find.byKey(const ValueKey('host_connect_host-a'))),
        hostsCard,
      );
      await tester.tap(find.byKey(const ValueKey('host_connect_host-a')));
      await tester.pumpAndSettle();
      await shoot('files-chooser');
    } finally {
      await _cleanup(tester, fixture);
    }
  });
}

const _password = 'correct horse battery staple';

Widget _cloudShell(AppController app) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizationSetup.delegates,
  supportedLocales: AppLocalizationSetup.locales,
  theme: buildAppTheme(),
  home: AppShell(controller: app),
);

class _CloudFixture {
  _CloudFixture(this.app, this.database, this.calls);
  final AppController app;
  final ClientDatabase database;
  final List<String> calls;
}

Future<_CloudFixture> _cloudFixture({
  List<HostRecord> hosts = const [_alpha, _beta, _desk],
}) async {
  final sodium = await SodiumSumoInit.init();
  final database = ClientDatabase.forTesting(NativeDatabase.memory());
  final identity = DeviceIdentity.create(sodium);
  final calls = <String>[];
  const vault = VaultDescriptor(
    id: _vault,
    role: 'owner',
    activeKeyEpoch: '1',
    membershipVersion: '1',
  );
  final app =
      AppController(
          sodium: sodium,
          database: database,
          secureStore: ClientSecureStore(),
          sshConnectorForTesting:
              ({
                required host,
                required credential,
                required verifyHostKey,
              }) async {
                calls.add(host.id);
                return _Connection();
              },
        )
        ..api = ApiClient(baseUrl: 'https://server.test')
        ..session = AuthSession(
          accountId: 'account-test',
          accessToken: 'test',
          expiresIn: 3600,
          refreshToken: 'test',
          deviceId: identity.deviceId,
          vaults: const [],
        )
        ..identity = identity
        ..stage = ClientStage.workspace
        ..page = WorkspacePage.hosts
        ..activeVault = vault
        ..vaults.add(vault)
        ..credentials.add(
          const CredentialRecord(
            id: 'credential',
            name: 'Credential',
            username: 'u',
          ),
        )
        ..groups.add(_group)
        ..hosts.addAll(hosts);
  return _CloudFixture(app, database, calls);
}

Future<void> _cleanup(WidgetTester tester, _CloudFixture fixture) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.runAsync(() => fixture.app.disconnectAllTerminalTabs());
  fixture.app.dispose();
  await tester.runAsync(() => fixture.database.close());
  await tester.binding.setSurfaceSize(null);
}

class _Connection implements SshConnection {
  final _output = StreamController<String>.broadcast();
  final _Client _client = _Client();
  @override
  SSHClient get client => _client;
  @override
  Stream<String> get output => _output.stream;
  @override
  late final portForwards = SshPortForwardManager(_client);
  @override
  void input(String text) {}
  @override
  void resize(int columns, int rows) {}
  @override
  Future<void> close() async {
    await _output.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client extends Fake implements SSHClient {
  @override
  Future<SftpClient> sftp() async => _Sftp();
}

class _Sftp extends Fake implements SftpClient {
  @override
  Future<SftpHandsake> get handshake async => SftpHandsake(3, const {});
  @override
  Future<List<SftpName>> listdir(String path) async => [];
  @override
  Future<void> close() async {}
}
