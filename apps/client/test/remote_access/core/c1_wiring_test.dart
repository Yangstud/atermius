// The real C1 security core behind the controller (c1_security_suite.dart):
// signed adverts verified by the requester's directory, a real handshake
// with approval and first-contact confirmation, sealed frames, the CTRL
// grant handed to C1, and the lock path.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/crypto/vault_crypto.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/c1_security_suite.dart';
import 'package:aterm_client/remote_access/core/link_frames.dart';
import 'package:aterm_client/remote_access/core/remote_access_controller.dart';
import 'package:aterm_client/remote_access/core/settings_store.dart';
import 'package:aterm_client/remote_access/crypto/advert_signer.dart';
import 'package:aterm_client/remote_access/storage/scope.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support/fakes.dart';
import 'support/harness.dart' show FakeSessionSource;

void main() {
  late SodiumSumo sodium;

  setUpAll(() async {
    sodium = await SodiumSumoInit.init();
  });

  test('scope names match C1', () {
    expect(
      remoteAccessScopeName(
        serverSpaceId: 'space',
        accountId: 'acc',
        deviceId: 'dev',
      ),
      RemoteAccessScope.scopeHash(
        serverSpaceId: 'space',
        accountId: 'acc',
        deviceId: 'dev',
      ),
    );
  });

  group('two devices on the real security core', () {
    late FakeRemoteServer server;
    late String root;
    final controllers = <RemoteAccessController>[];

    setUp(() {
      MemoryRemoteScopeStore.resetAll();
      server = FakeRemoteServer(accountId: fakeUuid());
      root = tempDirectory('ra-c2-c1-');
    });

    tearDown(() async {
      for (final controller in controllers) {
        controller.dispose();
        await controller.stop();
      }
      controllers.clear();
      Directory(root).deleteSync(recursive: true);
    });

    ({FakeHost host, RemoteAccessController controller, DeviceIdentity id})
    device({String? storage, String platform = 'linux'}) {
      final identity = DeviceIdentity.create(sodium);
      server.addDevice(
        identity.deviceId,
        platform: platform,
        signingPublicKey: identity.signing.publicKey,
      );
      final host = FakeHost(
        deviceIdValue: identity.deviceId,
        accountIdValue: server.accountId,
        platform: platform,
        storage: storage,
        server: server,
      )..realIdentity = identity;
      host.allow = (_) async => true;
      host.pin = (_, request) async =>
          request.kind == RemotePromptKind.unverifiedDevice ? 'ok' : null;
      final controller = RemoteAccessController(
        host: host,
        securityFactory: c1SecuritySuiteFactory(() async => sodium),
        apiFactory: (_) => server.api(identity.deviceId),
        connector: server.connector(identity.deviceId),
        connectivity: const Stream.empty(),
        stateCoalesce: const Duration(milliseconds: 20),
      );
      controller.registerHandler(EchoHandler(RemoteChannelKind.egressTcp));
      controllers.add(controller);
      return (host: host, controller: controller, id: identity);
    }

    test('advert, handshake, sealed echo, grant hand-off and lock', () async {
      final a = device(storage: root);
      final b = device();
      a.controller.sessionSource = FakeSessionSource()..add();
      await a.controller.start();
      await a.controller.setRemoteAccessEnabled(true);
      await a.controller.setSessionSyncEnabled(true);
      await waitUntil(
        () => server.accepting(a.id.deviceId),
        reason: 'A accepting',
      );
      final advert = server.adverts[a.id.deviceId]!;
      expect(
        RemoteAdvertSigner.verify(
          sodium,
          json: advert,
          signature: server.advertSignatures[a.id.deviceId]!,
          publicKey: a.id.signing.publicKey,
        ),
        isNotNull,
        reason: 'C1 signature over the advert as sent',
      );
      expect(
        File(
          '$root/remote-access-v1/${remoteAccessScopeName(serverSpaceId: 'space-1', accountId: server.accountId, deviceId: a.id.deviceId)}/settings.json',
        ).existsSync(),
        isTrue,
      );

      await b.controller.start();
      final channel = await b.controller.openChannel(
        RemoteTargetRef(a.id.deviceId),
        {'kind': RemoteChannelKind.egressTcp, 'host': '10.0.0.9', 'port': 22},
      );
      final view = b.controller.directory.device(a.id.deviceId)!;
      expect(view.availability, RemoteDeviceAvailability.available);
      final reply = channel.data.first;
      await channel.send(utf8.encode('hello over C1'));
      expect(utf8.decode(await reply), 'hello over C1');
      final link = server.links.values.single;
      for (final frame in [...link.requesterFrames, ...link.targetFrames]) {
        if (frame.type == LinkFrameType.hello) continue;
        expect(
          utf8.decode(frame.body, allowMalformed: true),
          isNot(contains('hello over C1')),
        );
      }
      final inbound = a.controller.inboundLinks.single;
      expect(inbound.requesterDeviceId, b.id.deviceId);
      expect(inbound.keyFingerprint, startsWith('SHA256:'));
      expect(
        a.controller.requesters.single.state,
        RemoteRequesterState.allowed,
      );
      expect(a.host.allowRequests.single.deviceId, b.id.deviceId);

      // Lock: links close, locked advert signed by C1, socket closed.
      a.host.lock();
      await channel.done.timeout(const Duration(seconds: 1));
      await waitUntil(
        () => server.controlsOf(a.id.deviceId).isEmpty,
        timeout: const Duration(milliseconds: 1500),
        reason: 'control socket closed after lock',
      );
      expect(server.adverts[a.id.deviceId]!['locked'], isTrue);
      a.host.unlock();
      await waitUntil(
        () => server.accepting(a.id.deviceId),
        reason: 'accepting after unlock',
      );
    });

    test('a denied requester is refused by the real handshake', () async {
      final a = device(storage: root);
      final b = device();
      await a.controller.start();
      await a.controller.setRemoteAccessEnabled(true);
      await waitUntil(() => server.accepting(a.id.deviceId));
      await a.controller.revokeDevice(b.id.deviceId);
      await b.controller.start();
      await expectLater(
        b.controller.openChannel(RemoteTargetRef(a.id.deviceId), {
          'kind': RemoteChannelKind.egressTcp,
          'host': 'h',
          'port': 22,
        }),
        throwsA(isA<RemoteAccessException>()),
      ).timeout(const Duration(seconds: 3));
      expect(a.controller.inboundLinks, isEmpty);
    });
  });
}
