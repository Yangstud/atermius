// The headless Linux tool (tools/atermius-mcp-linux) as a Remote Access
// target, end to end on the REAL server binary.
//
// A and B are GUI devices of one account (AppController, B enrolled through
// A). The headless device signs in with `account login` (CLI device code,
// approved by A) and serves with `remote-access run`. The scenarios run in
// order and share state:
//
//   the headless device shows up in A's Remote devices list, online, with a
//   PIN → three wrong PINs from A are refused and counted → the right PIN:
//   egress to a TCP echo server (3 MiB both ways, credit windows) and an SSH
//   banner → the egress floor refuses metadata/unspecified targets → Session
//   Sync reports an MCP SSH session as not attachable → PIN off: an unknown
//   requester is refused, B on the allow list gets in → A waits for approval
//   and is allowed from the CLI → deny closes B's link and refuses it →
//   Remote Access off. Then the headless device as a requester, with A (PIN
//   on) as its Connection Source: a batch proxy without a grant is refused
//   with instructions, `remote-access pair` asks for A's PIN at a terminal
//   (a wrong one first), a batch proxy then reaches the echo server through
//   A, A's egress floor refuses metadata, and MCP `ssh_login` on an account
//   host whose source is A connects through A → no PIN in files or logs.
//
// Run:
//   (cd tools/atermius-mcp-linux && go build -o /tmp/atermius-mcp-linux .)
//   ATERMIUS_TEST_SERVER_BINARY=<target>/debug/atermius-server \
//   ATERMIUS_TEST_HEADLESS_BINARY=/tmp/atermius-mcp-linux \
//     flutter test test/remote_access_headless_real_server_test.dart
//
// The SSH banner and Session Sync scenarios need /usr/sbin/sshd,
// ssh-keygen and ssh-keyscan.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/domain/connection_source.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/crypto/fingerprint.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';
import 'package:uuid/uuid.dart';

import 'support/cloud_real_server.dart';
import 'support/l10n_fixture.dart';
import 'support/remote_access_fixtures.dart';

const _pin = 'Headless-PIN-7f3c91';
const _wrongPin = 'Wrong-PIN-000001';
const _aPin = 'Device-A-PIN-52e8';
const _username = 'owner@example.test';
const _headlessName = 'E2E Headless';
const _long = Timeout(Duration(minutes: 4));

final _headlessBinary = Platform.environment['ATERMIUS_TEST_HEADLESS_BINARY'];

Matcher _code(Object code) =>
    isA<RemoteAccessException>().having((e) => e.code, 'code', code);

/// One run of the headless binary.
class _Cli {
  _Cli(this.binary, this.home);

  final String binary;
  final Directory home;

  Map<String, String> get environment => {
    ...Platform.environment,
    'HOME': home.path,
    'XDG_CONFIG_HOME': '${home.path}/.config',
  };

  Future<String> call(
    List<String> args, {
    String? input,
    int expectExit = 0,
  }) async {
    final process = await Process.start(binary, args, environment: environment);
    final out = StringBuffer();
    final err = StringBuffer();
    final outDone = process.stdout.transform(utf8.decoder).forEach(out.write);
    final errDone = process.stderr.transform(utf8.decoder).forEach(err.write);
    if (input != null) process.stdin.write(input);
    await process.stdin.close();
    final code = await process.exitCode.timeout(const Duration(seconds: 60));
    await outDone;
    await errDone;
    if (code != expectExit) {
      fail('`${args.join(' ')}` exited $code\n$out\n$err');
    }
    return '$out$err';
  }
}

/// A tiny newline-delimited JSON-RPC client for `atermius-mcp-linux serve`.
class _StdioMcp {
  _StdioMcp(this.process) {
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final message = jsonDecode(line) as Map<String, Object?>;
          final completer = _pending.remove(message['id']);
          completer?.complete(message);
        });
    process.stderr.transform(utf8.decoder).listen(stderr.write);
  }

  final Process process;
  final StringBuffer stderr = StringBuffer();
  final _pending = <Object?, Completer<Map<String, Object?>>>{};
  var _next = 1;

  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params,
  ) {
    final id = _next++;
    final completer = _pending[id] = Completer<Map<String, Object?>>();
    process.stdin.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    return completer.future.timeout(
      const Duration(seconds: 90),
      onTimeout: () => fail('$method $params timed out\n$stderr'),
    );
  }

  void notify(String method) =>
      process.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'method': method}));

  Future<Map<String, Object?>> tool(
    String name,
    Map<String, Object?> args,
  ) async {
    final reply = await request('tools/call', {
      'name': name,
      'arguments': args,
    });
    final result = reply['result'] as Map<String, Object?>?;
    if (result == null || result['isError'] == true) {
      fail('$name failed: $reply\n$stderr');
    }
    return result['structuredContent'] as Map<String, Object?>;
  }
}

/// A JSON-RPC client for the standalone HTTP service (stateless, JSON).
class _HttpMcp {
  _HttpMcp(this.url, this.authorization, this.log);

  final Uri url;
  final String authorization;
  final StringBuffer log;
  final _client = HttpClient();
  var _next = 1;

  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params,
  ) async {
    final request = await _client.postUrl(url);
    request.headers
      ..set('Content-Type', 'application/json')
      ..set('Accept', 'application/json, text/event-stream')
      ..set('Authorization', authorization)
      ..set('MCP-Protocol-Version', '2025-11-25');
    request.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': _next++,
        'method': method,
        'params': params,
      }),
    );
    final response = await request.close().timeout(
      const Duration(seconds: 90),
      onTimeout: () => fail('$method $params timed out\n$log'),
    );
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode != 200) {
      fail('$method: HTTP ${response.statusCode} $body\n$log');
    }
    return jsonDecode(body) as Map<String, Object?>;
  }

  Future<Map<String, Object?>> tool(
    String name,
    Map<String, Object?> args,
  ) async {
    final reply = await request('tools/call', {
      'name': name,
      'arguments': args,
    });
    final result = reply['result'] as Map<String, Object?>?;
    if (result == null || result['isError'] == true) {
      fail('$name failed: $reply\n$log');
    }
    return result['structuredContent'] as Map<String, Object?>;
  }
}

void main() {
  final serverBinary = realServerBinary;
  if (serverBinary == null ||
      !File(serverBinary).existsSync() ||
      _headlessBinary == null ||
      !File(_headlessBinary!).existsSync()) {
    test(
      'headless remote access on a real server',
      () {},
      skip: 'set ATERMIUS_TEST_SERVER_BINARY and ATERMIUS_TEST_HEADLESS_BINARY',
    );
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppLocaleFixture('en');

  late SodiumSumo sodium;
  late TestServer server;
  late Directory root;
  late RemoteParty a, b;
  late _Cli cli;
  late String headlessId;
  late LoopbackTcpServer echo;
  Process? agent;
  final agentLog = StringBuffer();
  TemporarySshd? sshd;
  RemoteDirectorySubscription? aWatch;
  RemoteDirectorySubscription? bWatch;
  RemoteChannel? bChannel;

  Map<String, Object?> egress(
    String host,
    int port, [
    String protocol = 'ssh',
  ]) => {
    'kind': RemoteChannelKind.egressTcp,
    'host': host,
    'port': port,
    'protocol': protocol,
    'window': 1048576,
  };

  Future<RemoteChannel> open(RemoteParty party, String host, int port) => party
      .app
      .remoteAccess
      .openChannel(RemoteTargetRef(headlessId), egress(host, port));

  Future<void> echoThrough(RemoteChannel channel, List<int> bytes) async {
    final got = BytesBuilder(copy: false);
    final sub = channel.data.listen(got.add);
    try {
      await channel.send(Uint8List.fromList(bytes));
      await waitUntil(
        'echo through the headless device',
        () => got.length >= bytes.length,
        timeout: const Duration(seconds: 60),
      );
      expect(got.takeBytes(), bytes);
    } finally {
      await sub.cancel();
    }
  }

  /// The fingerprint of the key the headless device pinned for [deviceId].
  String pinnedFingerprint(String deviceId) {
    final peers = jsonDecode(
      File(
        '${cli.home.path}/.config/atermius-mcp-linux/account/remote-access/'
        '$headlessId/peers.json',
      ).readAsStringSync(),
    ) as Map;
    final key = ((peers['peers'] as Map)[deviceId] as Map)['key'] as String;
    return remoteKeyFingerprint(base64Url.decode(base64Url.normalize(key)));
  }

  RemoteDeviceView? headlessIn(RemoteParty party) =>
      party.app.remoteAccess.directory.device(headlessId);

  void answer(RemoteParty party, String pin) =>
      party.onPin = (tabId, request) async =>
          request.kind == RemotePromptKind.pin ? pin : '';

  setUpAll(() async {
    HttpOverrides.global = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    FlutterSecureStorage.setMockInitialValues({});
    sodium = await SodiumSumoInit.init();
    root = await Directory(
      Platform.environment['TMPDIR'] ?? Directory.systemTemp.path,
    ).createTemp('ra-headless-');
    server = await TestServer.start(
      extraEnv: const {'ATERMIUS_REMOTE_ACCESS_ENABLED': 'true'},
      encryptedDatabase: false,
      logPath: '${root.path}/server.log',
    );
    a = await RemoteParty.create(sodium, 'a', root);
    await a.register(
      server.baseUrl,
      username: _username,
      bootstrap: server.bootstrapToken(),
    );
    b = await RemoteParty.create(sodium, 'b', root);
    await b.enrollThrough(a, server.baseUrl, username: _username);
    final home = await Directory('${root.path}/headless-home').create();
    cli = _Cli(_headlessBinary!, home);
    echo = await LoopbackTcpServer.echo();
    if (TemporarySshd.available) sshd = await TemporarySshd.start(root);
  });

  tearDownAll(() async {
    aWatch?.cancel();
    bWatch?.cancel();
    agent?.kill(ProcessSignal.sigterm);
    await agent?.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        agent?.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    for (final party in [b, a]) {
      try {
        await party.dispose();
      } on Object {
        // Keep tearing down.
      }
    }
    await echo.close();
    await sshd?.stop();
    await server.stop();
    debugDefaultTargetPlatformOverride = null;
    if (Platform.environment['RA_E2E_KEEP'] != null) {
      // ignore: avoid_print
      print('kept ${root.path}\n--- agent log\n$agentLog');
      return;
    }
    try {
      await root.delete(recursive: true);
    } on Object {
      // Best effort.
    }
  });

  test(
    'the headless device signs in through A and shows up online with a PIN',
    () async {
      final login = await Process.start(cli.binary, [
        'account',
        'login',
        '--server',
        server.baseUrl,
        '--name',
        'headless e2e',
      ], environment: cli.environment);
      final loginOut = StringBuffer();
      final codeSeen = Completer<String>();
      login.stdout.transform(utf8.decoder).listen((chunk) {
        loginOut.write(chunk);
        final match = RegExp(r'\b([2-9A-HJ-NP-Z]{4}-[2-9A-HJ-NP-Z]{4})\b')
            .firstMatch(loginOut.toString());
        if (match != null && !codeSeen.isCompleted) {
          codeSeen.complete(match.group(1));
        }
      });
      login.stderr.transform(utf8.decoder).listen(loginOut.write);
      final code = await codeSeen.future.timeout(const Duration(seconds: 30));
      final inspected = await a.app.inspectCliDeviceLogin(code);
      await a.app.approveCliDeviceLogin(
        loginId: inspected['login_id'] as String,
        code: code,
        deviceName: inspected['device_name'] as String?,
        encryptionPublicKey: inspected['encryption_public_key'] as String,
      );
      expect(
        await login.exitCode.timeout(const Duration(seconds: 60)),
        0,
        reason: '$loginOut',
      );

      final status = await cli(['remote-access', 'status']);
      headlessId = RegExp(r'Device:\s+([0-9a-f-]{36})')
          .firstMatch(status)!
          .group(1)!;
      expect(status, contains('Remote Access: on'));
      expect(status, contains('PIN:           off'));

      await cli(['remote-access', 'pin', 'set'], input: '$_pin\n');
      await cli(['remote-access', 'session-sync', 'on']);
      final pinStatus = await cli(['remote-access', 'pin', 'status']);
      expect(pinStatus.trim(), 'PIN: on');

      agent = await Process.start(cli.binary, [
        'remote-access',
        'run',
        '--name',
        _headlessName,
      ], environment: cli.environment);
      agent!.stdout.transform(utf8.decoder).listen(agentLog.write);
      agent!.stderr.transform(utf8.decoder).listen(agentLog.write);

      aWatch = a.app.remoteAccess.directory.subscribe();
      bWatch = b.app.remoteAccess.directory.subscribe();
      try {
        await waitUntil('A sees the headless device available with a PIN', () {
          final view = headlessIn(a);
          return view != null &&
              view.availability == RemoteDeviceAvailability.available &&
              view.pinRequired &&
              view.advertVerified;
        }, timeout: const Duration(seconds: 30));
      } catch (_) {
        // ignore: avoid_print
        print('agent log:\n$agentLog');
        rethrow;
      }
      final view = headlessIn(a)!;
      expect(view.platform, 'linux');
      expect(view.name, _headlessName);
      expect(view.features, {'egress'});
      expect(view.sessionSync, isTrue);
      expect(view.online, isTrue);
      final served = await cli(['remote-access', 'status']);
      expect(served, contains('Agent:         online'));
      expect(served, contains('Server view:   online=true accepting=true'));
    },
    timeout: _long,
  );

  test(
    'three wrong PINs are refused and counted on the headless device',
    () async {
      var asked = 0;
      a.onPin = (tabId, request) async {
        if (request.kind != RemotePromptKind.pin) return '';
        asked++;
        return _wrongPin;
      };
      await expectLater(
        open(a, '127.0.0.1', echo.port),
        throwsA(_code(RemoteErrorCode.pinInvalid)),
      );
      expect(asked, 3, reason: 'three hellos per link');
      expect(echo.accepted, 0, reason: 'nothing was dialled without the PIN');
      final status = await cli(['remote-access', 'pin', 'status']);
      expect(status, contains('3 wrong attempts'));
      expect(agentLog.toString(), contains('wrong PIN'));
    },
    timeout: _long,
  );

  test('with the right PIN A reaches a TCP echo server and sshd through the '
      'headless device', () async {
    var asked = 0;
    a.onPin = (tabId, request) async {
      if (request.kind != RemotePromptKind.pin) return '';
      asked++;
      return _pin;
    };
    final channel = await open(a, '127.0.0.1', echo.port);
    expect(channel.info['address'], '127.0.0.1');
    expect(channel.info['family'], 'ipv4');
    // 3 MiB is three times every window: WINDOW frames flow both ways.
    final payload = List<int>.generate(
      3 * 1024 * 1024,
      (i) => (i * 31 + 7) & 0xff,
    );
    await echoThrough(channel, payload);
    await channel.close();
    expect(asked, 1);
    expect(echo.accepted, 1);
    final pin = await cli(['remote-access', 'pin', 'status']);
    expect(pin.trim(), 'PIN: on', reason: 'a right PIN clears the counter');

    if (sshd != null) {
      final ssh = await open(a, '127.0.0.1', sshd!.port);
      final banner = BytesBuilder();
      final sub = ssh.data.listen(banner.add);
      await waitUntil('SSH banner', () => banner.length >= 8);
      await sub.cancel();
      expect(latin1.decode(banner.takeBytes()), startsWith('SSH-2.0-'));
      await ssh.close();
    }
    expect(asked, 1, reason: 'later channels reuse the link or its grant');
    final status = await cli(['remote-access', 'status']);
    expect(status, contains('Agent:         online'));
  }, timeout: _long);

  test('the egress floor refuses metadata and unspecified targets', () async {
    answer(a, _pin);
    for (final host in [
      '169.254.169.254',
      '0.0.0.0',
      '::ffff:169.254.169.254',
      '224.0.0.1',
      '100.100.100.200',
    ]) {
      await expectLater(
        open(a, host, 80),
        throwsA(_code(RemoteErrorCode.targetForbidden)),
        reason: host,
      );
    }
    // Refusals end only the channel; the link still works.
    final channel = await open(a, '127.0.0.1', echo.port);
    await echoThrough(channel, utf8.encode('still linked'));
    await channel.close();
  }, timeout: _long);

  test('Session Sync reports an MCP SSH session as not attachable', () async {
    if (sshd == null) {
      markTestSkipped('needs sshd');
      return;
    }
    final keyFile = File('${root.path}/mcp-user-key');
    await keyFile.writeAsString(sshd!.userPrivateKey);
    await Process.run('chmod', ['600', keyFile.path]);
    final scan = await Process.run('ssh-keyscan', [
      '-p',
      '${sshd!.port}',
      '127.0.0.1',
    ]);
    final knownHosts = File('${root.path}/mcp-known-hosts');
    await knownHosts.writeAsString(scan.stdout as String);
    final process = await Process.start(cli.binary, [
      'serve',
      '--host',
      '127.0.0.1',
      '--port',
      '${sshd!.port}',
      '--user',
      sshd!.user,
      '--identity',
      keyFile.path,
      '--known-hosts',
      knownHosts.path,
    ], environment: cli.environment);
    final mcp = _StdioMcp(process);
    try {
      await mcp.request('initialize', {
        'protocolVersion': '2025-06-18',
        'capabilities': <String, Object?>{},
        'clientInfo': {'name': 'e2e', 'version': '1'},
      });
      mcp.notify('notifications/initialized');
      final login = await mcp.tool('ssh_login', {});
      final sessionId = login['session_id'] as String;
      await waitUntil('A sees the MCP session', () {
        final sessions = headlessIn(a)?.sessions ?? const [];
        return sessions.length == 1;
      }, timeout: const Duration(seconds: 20));
      final session = headlessIn(a)!.sessions.single;
      expect(session.attachable, isFalse);
      expect(session.protocol, RemoteSessionProtocol.ssh);
      expect(session.kind, RemoteSessionKind.quick);
      expect(session.state, RemoteSessionState.connected);
      expect(session.via, RemoteSessionVia.local);
      await mcp.tool('ssh_logout', {'session_id': sessionId});
      await waitUntil(
        'the session is gone',
        () => (headlessIn(a)?.sessions ?? const []).isEmpty,
        timeout: const Duration(seconds: 20),
      );
    } finally {
      await process.stdin.close();
      process.kill();
      await process.exitCode;
    }
  }, timeout: _long);

  test(
    'PIN off: an unknown device is refused; B on the allow list gets in',
    () async {
      await cli(['remote-access', 'pin', 'reset']);
      await cli(['remote-access', 'approval-wait', '2']);
      await waitUntil(
        'B sees the PIN off',
        () => headlessIn(b)?.pinRequired == false,
        timeout: const Duration(seconds: 20),
      );
      answer(b, '');
      await expectLater(
        open(b, '127.0.0.1', echo.port),
        throwsA(_code(RemoteErrorCode.peerNotAllowed)),
      );
      final requesters = await cli(['remote-access', 'requesters']);
      expect(requesters, contains(b.deviceId));
      expect(requesters, contains('known'));

      final allowed = await cli(['remote-access', 'allow', b.deviceId]);
      // allow pinned B's key and shows that key's fingerprint, the one B's
      // own Settings show.
      expect(allowed, contains(pinnedFingerprint(b.deviceId)));
      final channel = bChannel = await open(b, '127.0.0.1', echo.port);
      await echoThrough(channel, utf8.encode('allowed by the list'));
      final status = await cli(['remote-access', 'status']);
      expect(status, contains('via none'));
    },
    timeout: _long,
  );

  test('A waits for approval and is allowed from the CLI', () async {
    await cli(['remote-access', 'approval-wait', '45']);
    answer(a, '');
    // The PIN reset revoked A's grant, and A is not on the list.
    final pending = open(a, '127.0.0.1', echo.port);
    final watch = Stopwatch()..start();
    while (true) {
      final listed = await cli(['remote-access', 'requesters']);
      if (listed
          .split('\n')
          .any(
            (line) =>
                line.startsWith(a.deviceId) &&
                line.contains('waiting for allow'),
          )) {
        break;
      }
      if (watch.elapsed > const Duration(seconds: 30)) {
        fail('A never waited for allow:\n$listed\n$agentLog');
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final allowed = await cli(['remote-access', 'allow', a.deviceId]);
    // The waiting log line and allow show the same pinned fingerprint.
    final fingerprint = pinnedFingerprint(a.deviceId);
    expect(allowed, contains(fingerprint));
    expect(
      agentLog
          .toString()
          .split('\n')
          .any(
            (line) =>
                line.contains('asks to use this device') &&
                line.contains(fingerprint),
          ),
      isTrue,
      reason: '$agentLog',
    );
    final channel = await pending;
    await echoThrough(channel, utf8.encode('approved from the terminal'));
    await channel.close();
  }, timeout: _long);

  test('allow is bound to the pinned key: a swapped key is refused', () async {
    // A was allowed from the CLI above with the key the account listed
    // then. A server that later serves another key for A must not get in.
    final state = Directory(
      '${cli.home.path}/.config/atermius-mcp-linux/account/remote-access/'
      '$headlessId',
    );
    final peersFile = File('${state.path}/peers.json');
    final settingsFile = File('${state.path}/settings.json');
    final peers = peersFile.readAsStringSync();
    final settings = settingsFile.readAsStringSync();
    final realKey =
        ((jsonDecode(peers) as Map)['peers'] as Map)[a.deviceId]['key']
            as String;
    final allowed =
        ((jsonDecode(settings) as Map)['requesters'] as Map)[a.deviceId] as Map;
    expect(allowed['state'], 'allowed');
    expect(allowed['key'], realKey, reason: 'allow recorded the pinned key');
    final fakeKey = base64Url
        .encode(List<int>.generate(32, (i) => i + 1))
        .replaceAll('=', '');
    Future<void> rewrite(File file, String text) async {
      final temp = File('${file.path}.e2e');
      await temp.writeAsString(text);
      await Process.run('chmod', ['600', temp.path]);
      await temp.rename(file.path);
    }

    // A's link from the previous test lingers after its last channel;
    // only a new link runs the handshake.
    final statusFile = File('${state.path}/status.json');
    await waitUntil(
      'A\'s earlier link has closed',
      () =>
          !((jsonDecode(statusFile.readAsStringSync()) as Map)['links'] as List)
              .any(
                (link) => (link as Map)['requester_device_id'] == a.deviceId,
              ),
      timeout: const Duration(seconds: 60),
    );
    answer(a, '');
    try {
      // 1. The key pinned at allow time differs from what the account
      //    lists now.
      final swapped = jsonDecode(peers) as Map<String, Object?>;
      ((swapped['peers'] as Map)[a.deviceId] as Map)['key'] = fakeKey;
      await rewrite(peersFile, jsonEncode(swapped));
      await expectLater(
        open(a, '127.0.0.1', echo.port),
        throwsA(_code(RemoteErrorCode.peerKeyChanged)),
      );
      // 2. Allowed for one key, but the first pin learns another.
      final unpinned = jsonDecode(peers) as Map<String, Object?>;
      (unpinned['peers'] as Map).remove(a.deviceId);
      await rewrite(peersFile, jsonEncode(unpinned));
      final rekeyed = jsonDecode(settings) as Map<String, Object?>;
      ((rekeyed['requesters'] as Map)[a.deviceId] as Map)['key'] = fakeKey;
      await rewrite(settingsFile, jsonEncode(rekeyed));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      await expectLater(
        open(a, '127.0.0.1', echo.port),
        throwsA(_code(RemoteErrorCode.peerKeyChanged)),
      );
      expect(agentLog.toString(), contains('another key'));
    } finally {
      await rewrite(peersFile, peers);
      final current = jsonDecode(settingsFile.readAsStringSync()) as Map;
      ((current['requesters'] as Map)[a.deviceId] as Map)['key'] = realKey;
      await rewrite(settingsFile, jsonEncode(current));
    }
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final channel = await open(a, '127.0.0.1', echo.port);
    await echoThrough(channel, utf8.encode('the pinned key again'));
    await channel.close();
  }, timeout: _long);

  test('deny closes B\'s link and refuses B afterwards', () async {
    final channel = bChannel!;
    await cli(['remote-access', 'deny', b.deviceId]);
    await channel.done.timeout(const Duration(seconds: 20));
    await expectLater(
      open(b, '127.0.0.1', echo.port),
      throwsA(_code(RemoteErrorCode.peerDenied)),
    );
  }, timeout: _long);

  test('Remote Access off shows in the directory and ends links', () async {
    answer(a, '');
    final channel = await open(a, '127.0.0.1', echo.port);
    await cli(['remote-access', 'disable']);
    await channel.done.timeout(const Duration(seconds: 20));
    await waitUntil(
      'A sees Remote Access off',
      () =>
          headlessIn(a)?.availability ==
          RemoteDeviceAvailability.remoteAccessOff,
      timeout: const Duration(seconds: 20),
    );
    await expectLater(
      open(a, '127.0.0.1', echo.port),
      throwsA(isA<RemoteAccessException>()),
    );
  }, timeout: _long);

  // --- The headless device as a requester (A is its Connection Source) ---

  String aId() => a.deviceId;

  int linkOffersTo(RemoteParty party) => party.sockets.frames
      .where((f) => f.control && !f.outgoing && f.type == 'link.offer')
      .length;

  test(
    'A turns on Remote Access with a PIN for the headless requester',
    () async {
      await a.app.remoteAccess.setRemoteAccessEnabled(true);
      await a.app.remoteAccess.enablePin(_aPin);
      await waitUntil(
        'A online',
        () =>
            a.app.remoteAccess.connectionState ==
            RemoteAccessConnectionState.online,
      );
      final devices = await cli.call(['remote-access', 'devices']);
      expect(devices, contains(aId()));
    },
    timeout: _long,
  );

  test(
    'without a grant a batch proxy is refused and says what to run',
    () async {
      final out = await cli.call(
        [
          'remote-access',
          'proxy',
          '--batch',
          aId(),
          '127.0.0.1',
          '${echo.port}',
        ],
        input: 'never sent\n',
        expectExit: 1,
      );
      expect(out, contains('PIN_CANCELLED'));
      expect(out, contains('remote-access pair ${aId()}'));
      expect(
        a.app.remoteAccess.pinStatus.consecutiveFailures,
        0,
        reason: 'no proof was sent, so nothing counts on A',
      );
    },
    timeout: _long,
  );

  test('pair asks for A\'s PIN at the terminal: a wrong one is refused, then '
      'the right one keeps a grant', () async {
    // `script` gives the command a terminal, as a person's shell would.
    final process = await Process.start('script', [
      '-qec',
      '${cli.binary} remote-access pair ${aId()}',
      '/dev/null',
    ], environment: cli.environment);
    final out = StringBuffer();
    process.stdout.transform(utf8.decoder).listen(out.write);
    process.stderr.transform(utf8.decoder).listen(out.write);
    Future<void> waitFor(String text) => waitUntil(
      'pair printing "$text"\n$out',
      () => out.toString().contains(text),
      timeout: const Duration(seconds: 60),
    );
    await waitFor('PIN of');
    process.stdin.write('$_wrongPin\n');
    await waitFor('Wrong PIN');
    expect(out.toString(), contains('attempts left'));
    await waitUntil(
      'the second PIN prompt\n$out',
      () => 'PIN of'.allMatches(out.toString()).length >= 2,
      timeout: const Duration(seconds: 60),
    );
    process.stdin.write('$_aPin\n');
    final code = await process.exitCode.timeout(const Duration(seconds: 90));
    await process.stdin.close().catchError((Object _) {});
    expect(code, 0, reason: '$out');
    expect(out.toString(), contains('Connected to'));
    expect(out.toString(), contains('resume without asking'));
    expect(
      out.toString(),
      isNot(contains(_aPin)),
      reason: 'the PIN is not echoed',
    );
    expect(
      a.app.remoteAccess.pinStatus.consecutiveFailures,
      0,
      reason: 'the right PIN resets A\'s counter',
    );
  }, timeout: _long);

  test(
    'a batch proxy resumes the grant and reaches the echo server through A',
    () async {
      final offers = linkOffersTo(a);
      const payload = 'through device A\n';
      final out = await cli.call([
        'remote-access',
        'proxy',
        '--batch',
        aId(),
        '127.0.0.1',
        '${echo.port}',
      ], input: payload);
      expect(out, payload);
      expect(linkOffersTo(a), offers + 1, reason: 'one link to A');
      final refused = await cli.call(
        ['remote-access', 'proxy', '--batch', aId(), '169.254.169.254', '80'],
        input: '',
        expectExit: 1,
      );
      expect(refused, contains('TARGET_FORBIDDEN'));
    },
    timeout: _long,
  );

  test(
    'MCP ssh_login on an account host whose source is A connects through A',
    () async {
      if (sshd == null) {
        markTestSkipped('needs sshd');
        return;
      }
      final server = sshd!;
      final host = HostConnectionSource.write(
        HostRecord(
          id: const Uuid().v4(),
          name: 'via-a-sshd',
          address: '127.0.0.1',
          port: server.port,
          username: server.user,
          authKind: AuthKind.privateKey,
          login: HostLogin(
            kind: AuthKind.privateKey,
            privateKey: server.userPrivateKey,
          ),
        ),
        HostConnectionSource.device(aId()),
      );
      await a.app.saveHost(host);
      await a.app.syncNow();
      // The headless device trusts sshd's key from its own known_hosts.
      final scan = await Process.run('ssh-keyscan', [
        '-p',
        '${server.port}',
        '127.0.0.1',
      ]);
      final ssh = await Directory('${cli.home.path}/.ssh').create();
      await File('${ssh.path}/known_hosts')
          .writeAsString(scan.stdout as String);
      final listed = await cli.call(['account', 'hosts', '--json']);
      final described = (jsonDecode(listed) as List)
          .cast<Map<String, Object?>>()
          .firstWhere((h) => h['name'] == 'via-a-sshd');
      expect(described['via_device'], aId());
      // The standalone HTTP service serves the account's hosts.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      final config = File('${root.path}/daemon.yaml');
      await config.writeAsString('listen: 127.0.0.1:$port\n');
      final daemon = await Process.start(cli.binary, [
        'start',
        '--config',
        config.path,
      ], environment: cli.environment);
      final daemonLog = StringBuffer();
      daemon.stdout.transform(utf8.decoder).listen(daemonLog.write);
      daemon.stderr.transform(utf8.decoder).listen(daemonLog.write);
      final offers = linkOffersTo(a);
      try {
        final listening = DateTime.now().add(const Duration(seconds: 15));
        while (true) {
          try {
            (await Socket.connect('127.0.0.1', port)).destroy();
            break;
          } on SocketException {
            if (DateTime.now().isAfter(listening)) {
              fail('the MCP service did not listen\n$daemonLog');
            }
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
        final entry =
            (jsonDecode(
                  await cli.call(['http-config', '--config', config.path]),
                ) as Map<String, Object?>)['mcpServers']
                as Map<String, Object?>;
        final mcp = _HttpMcp(
          Uri.parse(
            (entry.values.single as Map<String, Object?>)['url'] as String,
          ),
          ((entry.values.single as Map<String, Object?>)['headers']
                  as Map<String, Object?>)['Authorization']
              as String,
          daemonLog,
        );
        await mcp.request('initialize', {
          'protocolVersion': '2025-11-25',
          'capabilities': <String, Object?>{},
          'clientInfo': {'name': 'e2e', 'version': '1'},
        });
        final hosts = await mcp.tool('hosts_list', {});
        expect(hosts['hosts'], contains('via-a-sshd'));
        final login = await mcp.tool('ssh_login', {'host': 'via-a-sshd'});
        final sessionId = login['session_id'] as String;
        final ran = await mcp.tool('ssh_exec', {
          'session_id': sessionId,
          'command': 'echo through-a',
        });
        expect(jsonEncode(ran), contains('through-a'));
        expect(
          linkOffersTo(a),
          greaterThanOrEqualTo(offers + 2),
          reason:
              'the host key scan and the SSH connection both went through A',
        );
        await mcp.tool('ssh_logout', {'session_id': sessionId});
      } finally {
        daemon.kill(ProcessSignal.sigterm);
        await daemon.exitCode.timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            daemon.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
      }
    },
    timeout: _long,
  );

  test('a signal ends a proxy still waiting for A\'s approval', () async {
    // PIN off on A (which also revokes the grant): the headless device is
    // not on A's list, so A asks its user, and the proxy waits.
    final asked = Completer<void>();
    final answer = Completer<bool?>();
    a.onAllow = (request) {
      if (!asked.isCompleted) asked.complete();
      return answer.future;
    };
    try {
      await a.app.remoteAccess.disablePin(currentPin: _aPin);
      // The headless requester refuses a target whose signed advert still
      // asks for a PIN (downgrade guard): wait for the new advert.
      await waitUntil(
        'the account sees A without a PIN',
        () => b.app.remoteAccess.directory.device(aId())?.pinRequired == false,
        timeout: const Duration(seconds: 30),
      );
      // The headless device saw A's PIN before, so it would refuse A's
      // offer of approval (downgrade guard, a refusal right away). Make it
      // a requester that never saw the PIN, so it waits for A's user.
      final peersFile = File(
        '${cli.home.path}/.config/atermius-mcp-linux/account/remote-access/'
        '$headlessId/peers.json',
      );
      final peers = jsonDecode(peersFile.readAsStringSync()) as Map;
      ((peers['peers'] as Map)[aId()] as Map)['pin_seen'] = false;
      final temp = File('${peersFile.path}.e2e')
        ..writeAsStringSync(jsonEncode(peers));
      await Process.run('chmod', ['600', temp.path]);
      temp.renameSync(peersFile.path);
      final proxy = await Process.start(cli.binary, [
        'remote-access',
        'proxy',
        '--batch',
        aId(),
        '127.0.0.1',
        '${echo.port}',
      ], environment: cli.environment);
      final out = StringBuffer();
      final outDone = proxy.stdout.transform(utf8.decoder).forEach(out.write);
      final errDone = proxy.stderr.transform(utf8.decoder).forEach(out.write);
      await asked.future.timeout(
        const Duration(seconds: 60),
        onTimeout: () => fail('A was never asked:\n$out'),
      );
      final watch = Stopwatch()..start();
      proxy.kill(ProcessSignal.sigterm);
      final code = await proxy.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proxy.kill(ProcessSignal.sigkill);
          fail('the proxy kept waiting after SIGTERM:\n$out');
        },
      );
      await outDone;
      await errDone;
      expect(code, isNot(0));
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(out.toString(), contains('context canceled'));
    } finally {
      if (!answer.isCompleted) answer.complete(null);
      a.onAllow = null;
    }
  }, timeout: _long);

  test('the PIN is in no file and no log of the headless device', () async {
    final config = Directory('${cli.home.path}/.config/atermius-mcp-linux');
    final pins = [utf8.encode(_pin), utf8.encode(_aPin)];
    final files = config.listSync(recursive: true).whereType<File>().toList();
    expect(files, isNotEmpty);
    for (final file in files) {
      final mode = file.statSync().mode & 0x1ff;
      if (!file.path.endsWith('/lock') && !file.path.endsWith('agent.lock')) {
        expect(mode, 0x180, reason: '${file.path} is mode 0600');
      }
      final data = file.readAsBytesSync();
      for (final pin in pins) {
        expect(_contains(data, pin), isFalse, reason: file.path);
      }
    }
    for (final dir in config.listSync(recursive: true).whereType<Directory>()) {
      expect(dir.statSync().mode & 0x3f, 0, reason: '${dir.path} is private');
    }
    for (final pin in [_pin, _aPin]) {
      expect(agentLog.toString(), isNot(contains(pin)));
      expect(
        File('${root.path}/server.log').readAsStringSync(),
        isNot(contains(pin)),
      );
    }
  });

  test('account logout wipes the device\'s remote access state', () async {
    final account = Directory(
      '${cli.home.path}/.config/atermius-mcp-linux/account',
    );
    final state = Directory('${account.path}/remote-access');
    expect(state.existsSync(), isTrue);
    expect(
      File('${state.path}/$headlessId/resume.json').existsSync(),
      isTrue,
      reason: 'the requester kept a grant before',
    );
    final out = await cli(['account', 'logout']);
    expect(out, contains('Signed out'));
    expect(state.existsSync(), isFalse, reason: 'both roles\' state is gone');
    expect(Directory('${account.path}/ssh').existsSync(), isFalse);
    expect(File('${account.path}/session.json').existsSync(), isFalse);
    // A running agent notices and stops for good (status 3).
    final code = await agent!.exitCode.timeout(const Duration(seconds: 20));
    expect(code, 3, reason: '$agentLog');
    expect(
      state.existsSync(),
      isFalse,
      reason: 'the agent did not recreate it',
    );
    agent = null;
  }, timeout: _long);
}

bool _contains(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}
