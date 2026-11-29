import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_access_policy_store.dart';
import 'package:aterm_client/mcp/mcp_listen_settings_store.dart';
import 'package:aterm_client/mcp/mcp_listener.dart';
import 'package:aterm_client/mcp/mcp_service.dart';
import 'package:aterm_client/mcp/mcp_token_store.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:aterm_client/platform/login_item.dart';
import 'package:flutter_test/flutter_test.dart';

McpWorkspace _workspace(String? Function() scope) => McpWorkspace(
  scope: scope,
  describe: () => {'mode': 'fixture'},
  hosts: () => const <HostRecord>[],
  sessions: () => const <McpSession>[],
  connect: (_) async {},
  openConsole: () async {},
);

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

/// The system's list of programs that start at sign-in.
class _LoginItem implements LoginItem {
  bool available = true;
  bool registered = false;
  bool refuse = false;
  int enables = 0, disables = 0;

  @override
  bool get supported => available;

  @override
  Future<bool> enable() async {
    enables++;
    if (refuse) return false;
    return registered = true;
  }

  @override
  Future<bool> disable() async {
    disables++;
    if (refuse) return false;
    registered = false;
    return true;
  }
}

String _authorization(McpService service) =>
    ((jsonDecode(service.connectionConfiguration()) as Map)['mcpServers']
            as Map)['atermius']['headers']['Authorization']
        as String;

Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late MemoryMcpListenSettingsStore listen;
  late _LoginItem login;
  final services = <McpService>[];

  setUp(() {
    listen = MemoryMcpListenSettingsStore();
    login = _LoginItem();
  });

  tearDown(() async {
    for (final service in services) {
      await service.stop();
      service.dispose();
    }
    services.clear();
  });

  McpService create({bool autoStart = true}) {
    final service = McpService(
      policyStore: MemoryMcpAccessPolicyStore(),
      tokenStore: MemoryMcpTokenStore(),
      listenStore: listen,
      loginItem: login,
    )..autoStart = autoStart;
    services.add(service);
    return service;
  }

  McpListenSettings saved() => McpListenSettings.parse(listen.value);

  test('enable remembers MCP on this device; disable forgets it', () async {
    final service = create()..attach(_workspace(() => 'local:one'));
    await service.reloadPermissions();
    final port = await _freePort();
    await service.enable(port: port, bind: const McpBind.loopback());
    expect(service.running, isTrue);
    var saved = McpListenSettings.parse(listen.value);
    expect(saved.enabled, isTrue);
    expect(saved.port, port);

    // A lock, a restart or the platform pausing it is not the user stopping.
    await service.stop();
    expect(McpListenSettings.parse(listen.value).enabled, isTrue);

    await service.enable(port: port, bind: const McpBind.loopback());
    await service.disable();
    expect(service.running, isFalse);
    saved = McpListenSettings.parse(listen.value);
    expect(saved.enabled, isFalse);
    expect(saved.port, port, reason: 'the port choice is kept');
  });

  test(
    'an enabled MCP starts by itself when a workspace is unlocked',
    () async {
      final port = await _freePort();
      listen.value = McpListenSettings(port: port, enabled: true).encode();
      String? scope;
      final service = create()..attach(_workspace(() => scope));
      await service.reloadPermissions();
      expect(service.running, isFalse, reason: 'locked: nothing to serve');

      scope = 'local:one';
      service.workspaceChanged();
      await _until(() => service.running);
      expect(service.running, isTrue);
      expect(service.endpoint!.port, port);

      // Locking stops it; unlocking brings it back on the same port.
      scope = null;
      service.workspaceChanged();
      await _until(() => !service.running);
      expect(service.running, isFalse);
      scope = 'local:one';
      service.workspaceChanged();
      await _until(() => service.running);
      expect(service.endpoint!.port, port);
    },
  );

  test(
    'nothing starts by itself when MCP is off or in other windows',
    () async {
      final port = await _freePort();
      listen.value = McpListenSettings(port: port).encode();
      final off = create()..attach(_workspace(() => 'local:one'));
      await off.reloadPermissions();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(off.running, isFalse);

      listen.value = McpListenSettings(port: port, enabled: true).encode();
      final child = create(autoStart: false)
        ..attach(_workspace(() => 'local:one'));
      await child.reloadPermissions();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(child.running, isFalse);
    },
  );

  test('a taken port is reported instead of failing silently', () async {
    final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(taken.close);
    listen.value = McpListenSettings(port: taken.port, enabled: true).encode();
    final service = create()..attach(_workspace(() => 'local:one'));
    await service.reloadPermissions();
    await _until(() => service.autoStartFailed);
    expect(service.autoStartFailed, isTrue);
    expect(service.running, isFalse);

    await taken.close();
    await service.enable(port: taken.port);
    expect(service.autoStartFailed, isFalse);
  });

  group('device settings', () {
    test('the service owns them: loaded once, lazily, and announced', () async {
      listen.value = const McpListenSettings(
        port: 9100,
        bind: McpBind.lan(),
        enabled: true,
        resident: false,
      ).encode();
      final service = create(autoStart: false);
      var notified = 0;
      service.addListener(() => notified++);
      // Defaults until read; asking starts the read.
      expect(service.settingsLoaded, isFalse);
      expect(service.enabled, isFalse);
      expect(service.resident, isTrue);
      await service.loadSettings();
      expect(service.settingsLoaded, isTrue);
      expect(notified, 1);
      expect(service.enabled, isTrue);
      expect(service.resident, isFalse);
      expect(service.startAtLogin, isFalse);
      expect(service.listenSettings.port, 9100);
      expect(service.listenSettings.bind, const McpBind.lan());
      // Loading again reads nothing new and says nothing.
      await service.loadSettings();
      expect(notified, 1);
    });

    test('an unreadable or damaged settings file never throws', () async {
      final broken = McpService(
        policyStore: MemoryMcpAccessPolicyStore(),
        tokenStore: MemoryMcpTokenStore(),
        listenStore: _BrokenListenStore(),
        loginItem: login,
      );
      services.add(broken);
      await broken.loadSettings();
      expect(broken.settingsLoaded, isTrue);
      expect(broken.listenSettings, const McpListenSettings());
      expect(await broken.setResident(false), isTrue);
      expect(broken.resident, isFalse, reason: 'applies to this run');

      listen.value = '{"v":1,"port":';
      final damaged = create(autoStart: false);
      await damaged.loadSettings();
      expect(damaged.listenSettings, const McpListenSettings());
    });

    test('resident mode is on unless turned off, and is remembered', () async {
      // A file written before the setting existed.
      listen.value = '{"v":1,"port":8765,"bind":"loopback","enabled":true}';
      final service = create(autoStart: false);
      await service.loadSettings();
      expect(service.resident, isTrue);

      var notified = 0;
      service.addListener(() => notified++);
      expect(await service.setResident(false), isTrue);
      expect(service.resident, isFalse);
      expect(notified, 1);
      expect(saved().resident, isFalse);
      expect(saved().enabled, isTrue, reason: 'nothing else changes');

      // The next launch sees it.
      final again = create(autoStart: false);
      await again.loadSettings();
      expect(again.resident, isFalse);
      expect(await again.setResident(true), isTrue);
      expect(saved().resident, isTrue);
    });

    test('enabling and disabling keep the other settings', () async {
      final service = create(autoStart: false)
        ..attach(_workspace(() => 'local:one'))
        ..residentSupported = true;
      await service.reloadPermissions();
      expect(await service.setStartAtLogin(true), isTrue);
      final port = await _freePort();
      await service.enable(port: port);
      expect(service.enabled, isTrue);
      expect(
        saved(),
        McpListenSettings(port: port, enabled: true, startAtLogin: true),
      );
      await service.setResident(false);
      await service.disable();
      expect(service.enabled, isFalse);
      expect(saved(), McpListenSettings(port: port, resident: false));
    });

    test('a change another window saved is not undone', () async {
      final service = create(autoStart: false);
      await service.loadSettings();
      // Another Atermius window turns MCP on and moves the port.
      listen.value = const McpListenSettings(
        port: 9300,
        enabled: true,
      ).encode();
      await service.setResident(false);
      expect(
        saved(),
        const McpListenSettings(port: 9300, enabled: true, resident: false),
      );
      expect(service.enabled, isTrue);
    });
  });

  group('start at login', () {
    McpService desktop() => create(autoStart: false)..residentSupported = true;

    test('registers and unregisters, and is remembered', () async {
      final service = desktop();
      expect(service.startAtLoginSupported, isTrue);
      expect(await service.setStartAtLogin(true), isTrue);
      expect(login.registered, isTrue);
      expect(service.startAtLogin, isTrue);
      expect(saved().startAtLogin, isTrue);

      expect(await service.setStartAtLogin(false), isTrue);
      expect(login.registered, isFalse);
      expect(service.startAtLogin, isFalse);
      expect(saved().startAtLogin, isFalse);
    });

    test('a refusal of the system is reported and changes nothing', () async {
      final service = desktop();
      login.refuse = true;
      expect(await service.setStartAtLogin(true), isFalse);
      expect(service.startAtLogin, isFalse);
      expect(saved().startAtLogin, isFalse);

      login.refuse = false;
      expect(await service.setStartAtLogin(true), isTrue);
      login.refuse = true;
      expect(await service.setStartAtLogin(false), isFalse);
      expect(service.startAtLogin, isTrue, reason: 'still registered');
      // Resident mode cannot go off while Atermius would still start hidden.
      expect(await service.setResident(false), isFalse);
      expect(service.resident, isTrue);
      expect(saved().resident, isTrue);
    });

    test('turning resident mode off unregisters too', () async {
      final service = desktop();
      await service.setStartAtLogin(true);
      expect(await service.setResident(false), isTrue);
      expect(login.registered, isFalse);
      expect(service.startAtLogin, isFalse);
      expect(saved().resident, isFalse);
      expect(saved().startAtLogin, isFalse);
      // And it cannot be turned on without resident mode.
      expect(await service.setStartAtLogin(true), isFalse);
      expect(login.registered, isFalse);
    });

    test('not offered where it cannot work', () async {
      // No background host in this window (mobile, file windows).
      final plain = create(autoStart: false);
      expect(plain.startAtLoginSupported, isFalse);
      expect(await plain.setStartAtLogin(true), isFalse);
      expect(login.enables, 0);

      // A desktop without a way to start with the system.
      login.available = false;
      final service = desktop();
      expect(service.startAtLoginSupported, isFalse);
      expect(await service.setStartAtLogin(true), isFalse);
      expect(login.enables, 0);
    });

    test('each start registers the current executable again', () async {
      // Off: nothing is touched.
      final off = desktop();
      await off.refreshStartAtLogin();
      expect(login.enables, 0);
      expect(login.disables, 0);

      listen.value = const McpListenSettings(startAtLogin: true).encode();
      // A new release was installed elsewhere; the old entry is stale.
      final service = desktop();
      await service.refreshStartAtLogin();
      expect(login.enables, 1);
      expect(login.registered, isTrue);
      // A refusal is not an error; the setting stays.
      login.refuse = true;
      await service.refreshStartAtLogin();
      expect(service.startAtLogin, isTrue);

      // Only the main window (with a background host) does it.
      login.enables = 0;
      await create(autoStart: false).refreshStartAtLogin();
      expect(login.enables, 0);
    });
  });

  group('reconfigure', () {
    test('a running MCP moves to the new port with the same token', () async {
      final service = create(autoStart: false)
        ..attach(_workspace(() => 'local:one'));
      await service.reloadPermissions();
      final first = await _freePort();
      await service.enable(port: first);
      final token = service.token;
      final authorization = _authorization(service);
      final end = service.debugBeginCall('hosts_list', const {});
      end(true);

      final second = await _freePort();
      await service.reconfigure(port: second, bind: const McpBind.loopback());
      expect(service.running, isTrue);
      expect(service.endpoint!.port, second);
      expect(service.token, token);
      expect(_authorization(service), authorization);
      expect(service.audit, hasLength(1), reason: 'recent calls stay listed');
      expect(saved().port, second);
      expect(saved().enabled, isTrue);
      // The old port is free again.
      final probe = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        first,
      );
      await probe.close();

      // The same address again is nothing to do.
      await service.reconfigure(port: second, bind: const McpBind.loopback());
      expect(service.endpoint!.port, second);
    });

    test('a port that cannot be used is reported and MCP goes back', () async {
      final service = create(autoStart: false)
        ..attach(_workspace(() => 'local:one'));
      await service.reloadPermissions();
      final port = await _freePort();
      await service.enable(port: port);
      final authorization = _authorization(service);
      final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(taken.close);

      await expectLater(
        service.reconfigure(port: taken.port, bind: const McpBind.loopback()),
        throwsA(anything),
      );
      expect(service.running, isTrue);
      expect(service.endpoint!.port, port);
      expect(_authorization(service), authorization);
      expect(saved().port, port, reason: 'the failed choice is not saved');
    });

    test('while MCP is off only the choice is saved', () async {
      final service = create(autoStart: false)
        ..attach(_workspace(() => 'local:one'));
      await service.reloadPermissions();
      await service.reconfigure(port: 9400, bind: const McpBind.lan());
      expect(service.running, isFalse);
      expect(saved().port, 9400);
      expect(saved().bind, const McpBind.lan());
      expect(saved().enabled, isFalse);
    });
  });
}

class _BrokenListenStore implements McpListenSettingsStore {
  @override
  Future<String?> read() => Future.error(const FileSystemException('denied'));

  @override
  Future<void> write(String value) =>
      Future.error(const FileSystemException('denied'));
}
