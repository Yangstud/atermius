import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/cloud/icloud_sync.dart';
import 'package:aterm_client/cloud/icloud_sync_store.dart';
import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/storage/local_host_repository.dart';
import 'package:aterm_client/storage/local_profile_catalog.dart';
import 'package:aterm_client/storage/local_profile_service.dart';
import 'package:aterm_client/storage/local_vault_database.dart';
import 'package:aterm_client/storage/workspace_mode.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/icloud_sync_settings_card.dart';
import 'package:aterm_client/ui/workspace_mode_settings.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const knownHostFingerprint =
      'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

  late VaultCrypto crypto;
  late Directory tempDir;
  final openDatabases = <LocalVaultDatabase>[];
  final openCatalogs = <LocalProfileCatalog>[];
  final openProfiles = <UnlockedLocalProfile>[];
  final syncControllers = <ICloudSyncController>[];

  setUpAll(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    crypto = VaultCrypto(await SodiumSumoInit.init());
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('atermius-icloud-sync-');
    openDatabases.clear();
    openCatalogs.clear();
    openProfiles.clear();
    syncControllers.clear();
  });

  tearDown(() async {
    debugICloudWorkspaceAvailableOverride = null;
    for (final ctrl in syncControllers.reversed) {
      ctrl.dispose();
    }
    for (final db in openDatabases.reversed) {
      await db.close();
    }
    for (final profile in openProfiles.reversed) {
      await profile.lock();
    }
    for (final catalog in openCatalogs.reversed) {
      await catalog.close();
    }
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<LocalHostRepository> createIsolatedRepository(String tag) async {
    final catalog = LocalProfileCatalog.forTesting(
      NativeDatabase(File('${tempDir.path}/catalog-$tag.sqlite')),
    );
    openCatalogs.add(catalog);
    final service = LocalProfileService(catalog: catalog, crypto: crypto);
    final profile = await service.create(
      password: 'correct horse battery staple $tag',
    );
    openProfiles.add(profile);
    final db = await LocalVaultDatabase.openForTesting(
      executor: NativeDatabase(File('${tempDir.path}/vault-$tag.sqlite')),
      profileId: profile.record.profileId,
      localDataDomainId: profile.record.localDataDomainId,
      localVaultId: profile.record.localVaultId,
    );
    openDatabases.add(db);
    return LocalHostRepository(database: db, profile: profile, crypto: crypto);
  }

  test('WorkspaceMode.icloud parses cleanly and honors platform gating', () {
    expect(parseWorkspaceMode('icloud'), WorkspaceMode.icloud);
    expect(parseWorkspaceMode(' icloud\n'), WorkspaceMode.icloud);
    expect(parseWorkspaceMode('local'), WorkspaceMode.local);
    expect(parseWorkspaceMode('server'), WorkspaceMode.server);
    expect(parseWorkspaceMode('unknown'), isNull);

    debugICloudWorkspaceAvailableOverride = true;
    expect(icloudWorkspaceAvailable, isTrue);
    debugICloudWorkspaceAvailableOverride = false;
    expect(icloudWorkspaceAvailable, isFalse);
  });

  test(
    'ICloudRecordCrypto seals zero-knowledge AEAD payloads and rejects AAD or key tampering',
    () async {
      final masterKeyA = crypto.randomBytes(32);
      final masterKeyB = crypto.randomBytes(32);
      final sealerA = ICloudRecordCrypto(
        vaultCrypto: crypto,
        masterKey: masterKeyA,
      );
      final sealerB = ICloudRecordCrypto(
        vaultCrypto: crypto,
        masterKey: masterKeyB,
      );
      addTearDown(() {
        sealerA.dispose();
        sealerB.dispose();
      });

      const secretAddress = '10.99.88.77.internal.sentinel';
      const secretKey = 'OPENSSH-PRIVATE-KEY-SENTINEL-99182';
      final envelope = await sealerA.seal(
        recordName: 'rec_0e5b5b2a-9a35-44e5-8f57-6eb9bc9d0101',
        entityKind: 'host',
        entityId: '0e5b5b2a-9a35-44e5-8f57-6eb9bc9d0101',
        revisionId: '1a5b5b2a-9a35-44e5-8f57-6eb9bc9d0202',
        updatedAtMs: 1765000000123,
        isDeleted: false,
        plaintext: {
          'id': '0e5b5b2a-9a35-44e5-8f57-6eb9bc9d0101',
          'type': 'host',
          'address': secretAddress,
          'secret': secretKey,
        },
      );

      final rawBytesAsLatin1 = latin1.decode(envelope.ciphertext);
      expect(rawBytesAsLatin1, isNot(contains(secretAddress)));
      expect(rawBytesAsLatin1, isNot(contains(secretKey)));

      final opened = await sealerA.open(envelope);
      expect(opened['address'], secretAddress);
      expect(opened['secret'], secretKey);

      // Tampering with updatedAtMs (part of AAD) must fail AEAD verification.
      final tamperedTimestamp = ICloudRemoteRecordEnvelope(
        recordName: envelope.recordName,
        entityKind: envelope.entityKind,
        entityId: envelope.entityId,
        revisionId: envelope.revisionId,
        updatedAtMs: envelope.updatedAtMs + 1,
        isDeleted: envelope.isDeleted,
        keyId: envelope.keyId,
        ciphertext: Uint8List.fromList(envelope.ciphertext),
      );
      await expectLater(sealerA.open(tamperedTimestamp), throwsA(anything));

      // Tampering with isDeleted flag must fail AEAD verification.
      final tamperedDeleted = ICloudRemoteRecordEnvelope(
        recordName: envelope.recordName,
        entityKind: envelope.entityKind,
        entityId: envelope.entityId,
        revisionId: envelope.revisionId,
        updatedAtMs: envelope.updatedAtMs,
        isDeleted: true,
        keyId: envelope.keyId,
        ciphertext: Uint8List.fromList(envelope.ciphertext),
      );
      await expectLater(sealerA.open(tamperedDeleted), throwsA(anything));

      // Opening with a different Master Key must fail closed.
      await expectLater(sealerB.open(envelope), throwsA(anything));

      // Portable Sync Key export & parse round-trip.
      final portable = sealerA.exportPortableKey();
      expect(portable, startsWith('atermius-icloud-key-v1:'));
      final parsedBytes = ICloudRecordCrypto.parsePortableKey('  $portable\n');
      expect(parsedBytes, equals(masterKeyA));
      expect(
        () => ICloudRecordCrypto.parsePortableKey('invalid-prefix:abc'),
        throwsFormatException,
      );
    },
  );

  test(
    'Mac and iPhone converge incrementally over CloudKit E2EE with Synchronizable Keychain',
    () async {
      final cloud = SimulatedCloudKitCloud(
        accountState: ICloudAccountState.available,
        syncedKeychainEnabled: true,
      );
      final macRepo = await createIsolatedRepository('mac');
      final iphoneRepo = await createIsolatedRepository('iphone');

      final macSync = ICloudSyncController(
        vaultCrypto: crypto,
        transport: InMemoryICloudTransport(cloud: cloud),
        checkpointStore: InMemoryICloudSyncCheckpointStore(),
        mutationDebounce: Duration.zero,
      );
      final iphoneSync = ICloudSyncController(
        vaultCrypto: crypto,
        transport: InMemoryICloudTransport(cloud: cloud),
        checkpointStore: InMemoryICloudSyncCheckpointStore(),
        mutationDebounce: Duration.zero,
      );
      syncControllers.addAll([macSync, iphoneSync]);

      await macSync.attachRepository(macRepo);

      const groupId = '11111111-2222-4333-8444-555555555501';
      const credId = '11111111-2222-4333-8444-555555555502';
      const snippetId = '11111111-2222-4333-8444-555555555503';
      const privateKeySentinel =
          '-----BEGIN OPENSSH PRIVATE KEY-----\nicloud-e2ee-key-material-sentinel\n-----END OPENSSH PRIVATE KEY-----\n';
      const hostAddressSentinel = 'pve-node.internal.example';
      const snippetBodySentinel = 'systemctl status xray-home --no-pager';

      await macRepo.createGroup(
        const GroupRecord(id: groupId, name: 'Homelab Core', color: 2),
      );
      await macRepo.createCredential(
        const CredentialRecord(
          id: credId,
          name: 'PVE Root Key',
          username: 'root',
          kind: AuthKind.privateKey,
          privateKey: privateKeySentinel,
        ),
      );
      final createdHost = await macRepo.createHost(
        const HostRecord(
          id: 'draft',
          name: 'PVE Node',
          address: hostAddressSentinel,
          port: 22,
          username: 'root',
          groupId: groupId,
          credentialId: credId,
          authKind: AuthKind.privateKey,
          tags: ['proxmox', 'lan'],
          isFavorite: true,
        ),
      );
      final createdSnippet = await macRepo.createSnippet(
        const SnippetRecord(
          id: snippetId,
          title: 'Check Router Service',
          body: snippetBodySentinel,
          tags: ['ops'],
        ),
      );
      final approvedKnownHost = await macRepo.approveKnownHost(
        host: hostAddressSentinel,
        port: 22,
        algorithm: 'ssh-ed25519',
        fingerprint: knownHostFingerprint,
        explicitlyConfirmed: true,
      );

      await macSync.synchronize();
      expect(macSync.syncedKeychain, isTrue);
      expect(macSync.activeRecordCount, 4);
      expect(macSync.knownHostCount, 1);

      // Verify zero plaintext leakage inside CloudKit records.
      expect(cloud.recordsByName, isNotEmpty);
      for (final stored in cloud.recordsByName.values) {
        final rawText = latin1.decode(stored.envelope.ciphertext);
        expect(rawText, isNot(contains(privateKeySentinel)));
        expect(rawText, isNot(contains(hostAddressSentinel)));
        expect(rawText, isNot(contains(snippetBodySentinel)));
      }

      // iPhone attaches to its own isolated LocalVault and pulls from CloudKit.
      var iphoneReloadCalls = 0;
      await iphoneSync.attachRepository(
        iphoneRepo,
        onRemoteApplied: () async {
          iphoneReloadCalls++;
        },
      );
      expect(iphoneReloadCalls, 1);
      expect(iphoneSync.keyFingerprint, equals(macSync.keyFingerprint));

      final iphoneHosts = await iphoneRepo.listHosts();
      expect(iphoneHosts, hasLength(1));
      expect(iphoneHosts.single.name, 'PVE Node');
      expect(iphoneHosts.single.address, hostAddressSentinel);
      expect(iphoneHosts.single.groupId, groupId);
      expect(iphoneHosts.single.credentialId, credId);

      final iphoneCred = await iphoneRepo.getCredential(credId);
      expect(iphoneCred?.privateKey, privateKeySentinel);
      expect((await iphoneRepo.listGroups()).single.name, 'Homelab Core');
      expect(
        (await iphoneRepo.getSnippet(snippetId))?.snippet.body,
        snippetBodySentinel,
      );
      expect(
        await iphoneRepo.knownHostTrustStatus(
          host: hostAddressSentinel,
          port: 22,
          algorithm: 'ssh-ed25519',
          fingerprint: knownHostFingerprint,
        ),
        LocalKnownHostTrustStatus.trusted,
      );

      // Now mutate on iPhone: rename Host, delete Snippet, revoke SSH host key.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final iphoneHost = iphoneHosts.single;
      await iphoneRepo.updateHost(
        host: iphoneHost.copyWith(name: 'PVE Node (Updated on iPhone)'),
        baseRevisionId: iphoneHost.revisionId!,
      );
      final iphoneSnippet = (await iphoneRepo.getSnippet(snippetId))!;
      await iphoneRepo.deleteSnippet(
        createdSnippet.id,
        expectedRevisionId: iphoneSnippet.revisionId,
      );
      await iphoneRepo.revokeKnownHost(recordId: approvedKnownHost.id);

      await iphoneSync.synchronize();

      // Mac pulls incremental delta via serverChangeToken and converges.
      var macReloadCalls = 0;
      await macSync.attachRepository(
        macRepo,
        onRemoteApplied: () async {
          macReloadCalls++;
        },
      );
      await macSync.synchronize();
      expect(macReloadCalls, 1);

      final macHostsAfter = await macRepo.listHosts();
      expect(macHostsAfter.single.name, 'PVE Node (Updated on iPhone)');
      expect(macHostsAfter.single.id, createdHost.id);
      expect(await macRepo.listSnippets(), isEmpty);
      expect(
        await macRepo.knownHostTrustStatus(
          host: hostAddressSentinel,
          port: 22,
          algorithm: 'ssh-ed25519',
          fingerprint: knownHostFingerprint,
        ),
        LocalKnownHostTrustStatus.revoked,
      );
    },
  );

  test(
    'Manual Sync Key pairing & one-tap import from Local-Only workspace',
    () async {
      final cloud = SimulatedCloudKitCloud(
        accountState: ICloudAccountState.available,
        syncedKeychainEnabled: false,
      );
      final localOnlyRepo = await createIsolatedRepository('local-only');
      final macICloudRepo = await createIsolatedRepository('mac-icloud');
      final ipadICloudRepo = await createIsolatedRepository('ipad-icloud');

      await localOnlyRepo.createHost(
        const HostRecord(
          id: 'draft',
          name: 'Office Gateway',
          address: '10.66.0.1',
          port: 22,
          username: 'root',
        ),
      );
      // Device-local terminal history must never be uploaded to iCloud.
      await localOnlyRepo.createPreference(
        scope: 'terminal-history',
        key: 'host-secret-history',
        platformFamily: 'all',
        value: const ['ssh secret-command'],
      );

      final macSync = ICloudSyncController(
        vaultCrypto: crypto,
        transport: InMemoryICloudTransport(cloud: cloud),
        checkpointStore: InMemoryICloudSyncCheckpointStore(),
        onLoadLocalSnapshot: localOnlyRepo.exportPortableArchiveSnapshot,
        mutationDebounce: Duration.zero,
      );
      final ipadSync = ICloudSyncController(
        vaultCrypto: crypto,
        transport: InMemoryICloudTransport(cloud: cloud),
        checkpointStore: InMemoryICloudSyncCheckpointStore(),
        mutationDebounce: Duration.zero,
      );
      syncControllers.addAll([macSync, ipadSync]);

      await macSync.attachRepository(macICloudRepo);
      expect(macSync.syncedKeychain, isFalse);

      final importedCount = await macSync.importFromLocalWorkspace();
      expect(importedCount, 1);
      expect((await macICloudRepo.listHosts()).single.name, 'Office Gateway');
      expect(cloud.recordsByName, hasLength(1));

      // Pair iPad by exporting Mac's Sync Key and importing on iPad.
      await ipadSync.attachRepository(ipadICloudRepo);
      expect(await ipadICloudRepo.listHosts(), isEmpty);

      final syncKey = await macSync.exportSyncKey();
      await ipadSync.importSyncKey(syncKey);

      final ipadHosts = await ipadICloudRepo.listHosts();
      expect(ipadHosts, hasLength(1));
      expect(ipadHosts.single.name, 'Office Gateway');
      expect(ipadHosts.single.address, '10.66.0.1');
    },
  );

  test(
    'Concurrent group deletion on one device sanitizes dangling host group_id on merge',
    () async {
      final macRepo = await createIsolatedRepository('concurrent-mac');
      final iphoneRepo = await createIsolatedRepository('concurrent-iphone');

      const groupId = '22222222-3333-4444-8555-666666666601';
      final createdGroup = await macRepo.createGroup(
        const GroupRecord(id: groupId, name: 'Transient Group', color: 1),
      );
      final hostOnMac = await macRepo.createHost(
        const HostRecord(
          id: 'draft',
          name: 'Worker VM',
          address: '192.168.10.93',
          port: 22,
          username: 'dev',
          groupId: groupId,
        ),
      );

      // Seed iPhone with initial snapshot.
      final initial = await macRepo.exportPortableArchiveSnapshot();
      await iphoneRepo.applyICloudRemoteBatch(records: initial.records);

      // Mac moves host out of group and deletes the group.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final ungrouped = await macRepo.updateHost(
        host: hostOnMac.copyWith(clearGroup: true),
        baseRevisionId: hostOnMac.revisionId!,
      );
      await macRepo.deleteGroup(
        recordId: groupId,
        baseRevisionId: createdGroup.revisionId,
      );
      final macAfterDelete = await macRepo.exportPortableArchiveSnapshot();
      final groupTombstone = macAfterDelete.records.singleWhere(
        (r) => r.recordId == groupId,
      );
      expect(groupTombstone.isDeleted, isTrue);

      // Concurrently (later timestamp), iPhone renames the host while still
      // referencing the now-deleted groupId.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final iphoneHostBefore = (await iphoneRepo.listHosts()).single;
      await iphoneRepo.updateHost(
        host: iphoneHostBefore.copyWith(name: 'Worker VM (Renamed Offline)'),
        baseRevisionId: iphoneHostBefore.revisionId!,
      );

      // Applying Mac's group tombstone onto iPhone must keep iPhone's newer host
      // edit while cleanly clearing its dangling group_id to null!
      expect(ungrouped.groupId, isNull);
      await iphoneRepo.applyICloudRemoteBatch(records: [groupTombstone]);
      final mergedHost = (await iphoneRepo.listHosts()).single;
      expect(mergedHost.name, 'Worker VM (Renamed Offline)');
      expect(mergedHost.groupId, isNull);
      expect(await iphoneRepo.listGroups(), isEmpty);
    },
  );

  testWidgets(
    'WorkspaceModeSettings and ICloudSyncSettingsCard render 3-way switch and status cleanly',
    (tester) async {
      debugICloudWorkspaceAvailableOverride = true;
      WorkspaceMode selectedMode = WorkspaceMode.local;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizationSetup.delegates,
          supportedLocales: AppLocalizationSetup.locales,
          theme: buildAppTheme(),
          home: StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: WorkspaceModeSettings(
                mode: selectedMode,
                onSwitch: () => setState(() {
                  selectedMode = selectedMode == WorkspaceMode.server
                      ? WorkspaceMode.local
                      : WorkspaceMode.server;
                }),
                onSelectMode: (target) => setState(() {
                  selectedMode = target;
                }),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('workspace_mode_switch_icloud')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('workspace_mode_switch_icloud')),
      );
      await tester.pumpAndSettle();
      expect(selectedMode, WorkspaceMode.icloud);
      expect(
        find.byKey(const ValueKey('workspace_mode_switch_local')),
        findsOneWidget,
      );

      // Verify ICloudSyncSettingsCard renders entitlement_missing fallback cleanly.
      final unentitledCloud = SimulatedCloudKitCloud(
        accountState: ICloudAccountState.entitlementMissing,
      );
      final repo = await createIsolatedRepository('ui-card');
      final controller = ICloudSyncController(
        vaultCrypto: crypto,
        transport: InMemoryICloudTransport(cloud: unentitledCloud),
        checkpointStore: InMemoryICloudSyncCheckpointStore(),
      );
      syncControllers.add(controller);
      await tester.runAsync(() => controller.attachRepository(repo));

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizationSetup.delegates,
          supportedLocales: AppLocalizationSetup.locales,
          theme: buildAppTheme(),
          home: Scaffold(body: ICloudSyncSettingsCard(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('icloud_sync_settings_card')),
        findsOneWidget,
      );
      expect(find.textContaining('iCloud.com.atermius.sync'), findsOneWidget);
      expect(find.byKey(const ValueKey('icloud_sync_now')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('icloud_sync_copy_key')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('icloud_sync_import_key')),
        findsOneWidget,
      );
    },
  );
}
