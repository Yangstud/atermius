import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/mcp/mcp_access_policy_store.dart';
import 'package:aterm_client/mcp/mcp_bind.dart';
import 'package:aterm_client/mcp/mcp_listen_settings_store.dart';
import 'package:aterm_client/mcp/mcp_service.dart';
import 'package:aterm_client/mcp/mcp_token_store.dart';
import 'package:aterm_client/platform/app_background.dart';
import 'package:aterm_client/platform/app_background_store.dart';
import 'package:aterm_client/platform/app_background_store_native.dart';
import 'package:aterm_client/platform/background_agent.dart';
import 'package:aterm_client/platform/login_item.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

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

/// The Android background agent as Dart sees it.
class _Agent extends BackgroundAgent {
  _Agent() : super(supported: true, channel: const MethodChannel('test/agent'));

  final acquired = <String>[];
  final released = <String>[];
  final mirrors = <(bool, bool)>[];
  bool grant = true;
  bool notifications = true;
  int notificationRequests = 0;
  final _stream = StreamController<BackgroundAgentEvent>.broadcast(sync: true);

  void emit(BackgroundAgentEvent event) => _stream.add(event);

  @override
  Stream<BackgroundAgentEvent> get events => _stream.stream;

  @override
  Future<BackgroundAgentGrant> acquire(
    String reason, {
    BackgroundAgentTexts texts = const BackgroundAgentTexts(),
  }) async {
    acquired.add(reason);
    return BackgroundAgentGrant(active: grant, notifications: notifications);
  }

  @override
  Future<void> release(String reason) async => released.add(reason);

  @override
  Future<void> mirror({
    required bool background,
    required bool autoStart,
  }) async => mirrors.add((background, autoStart));

  @override
  Future<BackgroundAgentState> state() async =>
      BackgroundAgentState(notifications: notifications);

  @override
  Future<void> setTexts(BackgroundAgentTexts texts) async {}

  @override
  Future<void> requestNotifications() async => notificationRequests++;
}

String _file({
  String device = 'device-a',
  bool background = false,
  bool autoStart = false,
}) => jsonEncode({
  'v': 1,
  'device_id': device,
  'background': background,
  'auto_start': autoStart,
});

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MemoryAppBackgroundStore store;
  late _LoginItem login;
  final controllers = <AppBackgroundController>[];

  setUp(() {
    store = MemoryAppBackgroundStore();
    login = _LoginItem();
  });

  tearDown(() {
    for (final controller in controllers) {
      controller.dispose();
    }
    controllers.clear();
  });

  AppBackgroundController create({
    AppBackgroundPlatform platform = AppBackgroundPlatform.windows,
    bool host = true,
    BackgroundAgent? agent,
  }) {
    final controller = AppBackgroundController(
      store: store,
      loginItem: login,
      agent: agent ?? BackgroundAgent(supported: false),
      platform: platform,
    );
    if (host) controller.markHostInstalled();
    controllers.add(controller);
    return controller;
  }

  Map<String, Object?> saved() =>
      (jsonDecode(store.value!) as Map).cast<String, Object?>();

  group('migration from the MCP device settings', () {
    // (legacy file, expected background, expected auto start)
    final matrix = <(String?, bool, bool)>[
      (null, false, false),
      ('{"v":1,"port":8765,"bind":"loopback","enabled":false}', false, false),
      // Written before resident mode existed: it was on.
      ('{"v":1,"port":8765,"bind":"loopback","enabled":true}', true, false),
      (
        const McpListenSettings(enabled: true, resident: true).encode(),
        true,
        false,
      ),
      (
        const McpListenSettings(enabled: true, resident: false).encode(),
        false,
        false,
      ),
      (
        const McpListenSettings(
          enabled: true,
          resident: true,
          startAtLogin: true,
        ).encode(),
        true,
        true,
      ),
      // Started at login, but MCP was off: nothing kept the window hidden.
      (
        const McpListenSettings(resident: true, startAtLogin: true).encode(),
        false,
        false,
      ),
      ('{"v":1,"port":', false, false),
    ];
    for (final (legacy, background, autoStart) in matrix) {
      test('$legacy → background $background, auto start $autoStart', () async {
        store.legacy = legacy;
        final controller = create();
        await controller.load();
        expect(controller.background, background);
        expect(controller.autoStart, autoStart);
        // Saved at once with this device's id: the migration runs once.
        expect(saved(), {
          'v': 1,
          'device_id': 'device-a',
          'background': background,
          'auto_start': autoStart,
        });
        // Nothing was registered or removed by reading.
        expect(login.enables + login.disables, 0);
      });
    }

    test('runs only once: a saved file wins over the MCP settings', () async {
      store
        ..legacy = const McpListenSettings(enabled: true).encode()
        ..value = _file();
      final controller = create();
      await controller.load();
      expect(controller.background, isFalse);
      expect(store.writes, 0);
    });

    test('unreadable MCP settings leave everything off and are tried again '
        'on the next start', () async {
      store.legacyError = const FileSystemException('denied');
      final controller = create();
      await controller.load();
      expect(controller.background, isFalse);
      expect(store.value, isNull);
      store.legacyError = null;
      store.legacy = const McpListenSettings(enabled: true).encode();
      final next = create();
      await next.load();
      expect(next.background, isTrue);
    });

    test('a start-at-login registration without its purpose is removed at '
        'the next start', () async {
      store.legacy = const McpListenSettings(startAtLogin: true).encode();
      final controller = create();
      await controller.load();
      expect(controller.autoStart, isFalse);
      await controller.refreshLoginItem();
      expect(login.disables, 1);
      expect(login.enables, 0);
      // Once.
      await controller.refreshLoginItem();
      expect(login.disables, 1);
    });

    test('MCP resident behaviour is preserved for migrated users', () async {
      store.legacy = '{"v":1,"port":8765,"bind":"loopback","enabled":true}';
      final controller = create();
      final mcp = McpService(
        policyStore: MemoryMcpAccessPolicyStore(),
        tokenStore: MemoryMcpTokenStore(),
        listenStore: MemoryMcpListenSettingsStore(),
        background: controller,
      );
      addTearDown(mcp.dispose);
      await controller.load();
      // MCP reports the app's Background Service as its resident mode.
      expect(mcp.resident, isTrue);
      expect(mcp.startAtLogin, isFalse);
      expect(await controller.setAutoStart(true), isTrue);
      expect(mcp.startAtLogin, isTrue);
      expect(await controller.setBackground(false), isTrue);
      expect(mcp.resident, isFalse);
      expect(mcp.startAtLogin, isFalse);
    });
  });

  group('device scoping', () {
    test('a file of another device (a restored backup) is ignored and never '
        'migrated', () async {
      store
        ..value = _file(device: 'device-b', background: true, autoStart: true)
        ..legacy = const McpListenSettings(enabled: true).encode();
      final controller = create();
      await controller.load();
      expect(controller.background, isFalse);
      expect(controller.autoStart, isFalse);
      expect(store.writes, 0, reason: 'nothing written until a change');
      await controller.refreshLoginItem();
      expect(login.enables, 0, reason: 'a restore registers nothing');

      // A change of this device replaces it with its own.
      expect(await controller.setBackground(true), isTrue);
      expect(saved()['device_id'], 'device-a');
      expect(saved()['background'], isTrue);
      expect(saved()['auto_start'], isFalse);
    });

    test('a device without an id only accepts what it wrote itself', () async {
      store
        ..device = null
        ..value = _file(device: 'device-b', background: true);
      final controller = create();
      await controller.load();
      expect(controller.background, isFalse);
      expect(await controller.setBackground(true), isTrue);
      expect(saved()['device_id'], AppBackgroundSettings.unknownDevice);
      final next = create();
      await next.load();
      expect(next.background, isTrue);
    });

    test('malformed files are treated as off', () async {
      for (final raw in [
        '',
        'null',
        '[]',
        '{"v":2,"device_id":"device-a","background":true,"auto_start":true}',
        '{"v":1,"device_id":"device-a","background":"yes","auto_start":false}',
        '{"v":1,"background":true,"auto_start":true}',
        '{"v":1,"device_id":"device-a","background":true,"auto_start":true'
            '${' ' * 600}}',
      ]) {
        store.value = raw;
        final controller = create();
        await controller.load();
        expect(controller.background, isFalse, reason: raw);
        expect(controller.autoStart, isFalse, reason: raw);
      }
    });

    test('auto start never holds without background, even in the file', () {
      expect(
        AppBackgroundSettings.parse(
          _file(autoStart: true),
          deviceId: 'device-a',
        ),
        const AppBackgroundSettings(),
      );
    });
  });

  group('the rules', () {
    test('auto start is refused while background is off', () async {
      store.value = _file();
      final controller = create();
      expect(await controller.setAutoStart(true), isFalse);
      expect(controller.autoStart, isFalse);
      expect(login.enables, 0);
      expect(store.writes, 0);
    });

    test(
      'turning background off turns auto start off and unregisters',
      () async {
        store.value = _file(background: true);
        final controller = create();
        expect(await controller.setAutoStart(true), isTrue);
        expect(login.registered, isTrue);
        expect(saved()['auto_start'], isTrue);

        var notified = 0;
        controller.addListener(() => notified++);
        expect(await controller.setBackground(false), isTrue);
        expect(controller.background, isFalse);
        expect(controller.autoStart, isFalse);
        expect(login.registered, isFalse);
        expect(saved(), {
          'v': 1,
          'device_id': 'device-a',
          'background': false,
          'auto_start': false,
        });
        expect(notified, greaterThan(0));
        // Turning background on again does not bring auto start back.
        expect(await controller.setBackground(true), isTrue);
        expect(controller.autoStart, isFalse);
        expect(login.registered, isFalse);
      },
    );

    test('a refusal of the system changes nothing', () async {
      store.value = _file(background: true);
      final controller = create();
      login.refuse = true;
      expect(await controller.setAutoStart(true), isFalse);
      expect(controller.autoStart, isFalse);
      expect(saved()['auto_start'], isFalse);

      login.refuse = false;
      expect(await controller.setAutoStart(true), isTrue);
      login.refuse = true;
      // Background cannot go off while Atermius would still start hidden.
      expect(await controller.setBackground(false), isFalse);
      expect(controller.background, isTrue);
      expect(controller.autoStart, isTrue);
      expect(saved()['background'], isTrue);
    });

    test('each start registers the current executable again', () async {
      store.value = _file(background: true, autoStart: true);
      final controller = create();
      await controller.refreshLoginItem();
      expect(login.enables, 1);
      // Off: nothing is touched.
      store.value = _file(background: true);
      final off = create();
      await off.refreshLoginItem();
      expect(login.enables, 1);
      expect(login.disables, 0);
      // Only a main window with a tray (host) does it.
      store.value = _file(background: true, autoStart: true);
      final child = create(host: false);
      await child.refreshLoginItem();
      expect(login.enables, 1);
    });

    test('a change another window saved is read before deciding', () async {
      store.value = _file(background: true);
      final controller = create();
      await controller.load();
      // Another Atermius window turns background off.
      store.value = _file();
      expect(await controller.setAutoStart(true), isFalse);
      expect(controller.background, isFalse);
      expect(login.enables, 0);
    });

    test('never touches Remote Access or MCP settings', () async {
      store
        ..value = _file()
        ..legacy = const McpListenSettings(
          enabled: true,
          resident: false,
        ).encode();
      final legacyBefore = store.legacy;
      final controller = create();
      expect(await controller.setBackground(true), isTrue);
      expect(await controller.setAutoStart(true), isTrue);
      expect(await controller.setBackground(false), isTrue);
      expect(store.legacy, legacyBefore);
      expect(saved().keys, {'v', 'device_id', 'background', 'auto_start'});
    });
  });

  group('where it applies', () {
    test('desktops only with a tray host, and auto start only with a login '
        'item', () async {
      final child = create(host: false);
      expect(child.backgroundSupported, isFalse);
      expect(child.autoStartSupported, isFalse);
      expect(await child.setBackground(true), isFalse);
      expect(store.writes, 0);

      final main = create();
      expect(main.backgroundSupported, isTrue);
      expect(main.autoStartSupported, isTrue);
      login.available = false;
      expect(main.autoStartSupported, isFalse);
      expect(await main.setBackground(true), isTrue);
      expect(await main.setAutoStart(true), isFalse);
      expect(login.enables, 0);
    });

    test('iOS and the browser report why not', () async {
      for (final (platform, note) in [
        (AppBackgroundPlatform.ios, 'ios_foreground_only'),
        (AppBackgroundPlatform.web, 'web_unsupported'),
      ]) {
        store.value = _file(background: true, autoStart: true);
        final controller = create(platform: platform);
        await controller.load();
        expect(controller.backgroundSupported, isFalse);
        expect(controller.autoStartSupported, isFalse);
        expect(controller.platformNote, note);
        expect(controller.background, isFalse);
        expect(controller.autoStart, isFalse);
        expect(await controller.setBackground(true), isFalse);
      }
      expect(create().platformNote, isNull);
    });
  });

  group('keep-alive reasons', () {
    test('are counted and announced; the registry takes the controller', () {
      final controller = create();
      BackgroundKeepAliveRegistry.instance = controller;
      addTearDown(() => BackgroundKeepAliveRegistry.instance = null);
      var notified = 0;
      controller.addListener(() => notified++);
      BackgroundKeepAliveRegistry.instance!.acquire('remote_access');
      BackgroundKeepAliveRegistry.instance!.acquire('remote_access');
      controller.acquire('mcp');
      expect(controller.reasons, {'remote_access', 'mcp'});
      expect(notified, 2);
      controller.release('remote_access');
      controller.release('unknown');
      expect(controller.reasons, {'mcp'});
      // Names that could not cross the channel are ignored.
      controller.acquire('Remote Access!');
      expect(controller.reasons, {'mcp'});
    });

    test('Android passes remote access to the agent only with '
        'background on, and not after Stop', () async {
      final agent = _Agent();
      store.value = _file(background: true);
      final controller = create(
        platform: AppBackgroundPlatform.android,
        host: false,
        agent: agent,
      )..installAndroid();
      await controller.load();
      await _settle();
      expect(controller.backgroundSupported, isTrue);
      expect(controller.autoStartSupported, isTrue);
      expect(agent.mirrors.last, (true, false));

      controller
        ..acquire('remote_access')
        ..acquire('mcp');
      await _settle();
      // MCP holds its own lease of the same service.
      expect(agent.acquired, ['remote_access']);

      // Background off: released; Remote Access only while the app is open.
      await controller.setBackground(false);
      await _settle();
      expect(agent.released, ['remote_access']);
      expect(agent.mirrors.last, (false, false));
      await controller.setBackground(true);
      await _settle();
      expect(agent.acquired, ['remote_access', 'remote_access']);
      expect(agent.notificationRequests, 1);

      // The notification's Stop: for this run only, settings untouched.
      agent.emit(
        const BackgroundAgentStopped(['remote_access'], 'run_stopped'),
      );
      expect(controller.stoppedThisRun, isTrue);
      expect(controller.background, isTrue);
      controller.release('remote_access');
      controller.acquire('remote_access');
      await _settle();
      expect(agent.acquired, ['remote_access', 'remote_access']);
    });

    test('Android tries again when the app is shown', () async {
      final agent = _Agent()..grant = false;
      store.value = _file(background: true);
      final controller = create(
        platform: AppBackgroundPlatform.android,
        host: false,
        agent: agent,
      )..installAndroid();
      await controller.load();
      controller.acquire('remote_access');
      await _settle();
      expect(agent.acquired, ['remote_access']);
      agent.grant = true;
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _settle();
      expect(agent.acquired, ['remote_access', 'remote_access']);
      // Held now: a second resume asks for nothing more.
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _settle();
      expect(agent.acquired, ['remote_access', 'remote_access']);
    });

    test('Android without notifications says so', () async {
      final agent = _Agent()..notifications = false;
      store.value = _file(background: true);
      final controller = create(
        platform: AppBackgroundPlatform.android,
        host: false,
        agent: agent,
      )..installAndroid();
      await controller.load();
      await _settle();
      expect(controller.platformNote, 'android_notification_required');
      agent.emit(const BackgroundAgentNotifications(true));
      expect(controller.platformNote, isNull);
    });
  });

  group('the file on disk', () {
    late Directory directory;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('app-background-');
    });

    tearDown(() async {
      await directory.delete(recursive: true);
    });

    FileAppBackgroundStore fileStore({String identity = 'machine-1'}) =>
        FileAppBackgroundStore(
          directory: () async => directory,
          machineIdentity: () async => identity,
          platformName: 'linux',
          excludeFromBackup: (_) async {},
        );

    test('is written atomically, owner-only, through its own lock', () async {
      final files = fileStore();
      final id = (await files.deviceId())!;
      expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(id, isNot(contains('machine-1')));
      final controller = AppBackgroundController(
        store: files,
        loginItem: login,
        agent: BackgroundAgent(supported: false),
        platform: AppBackgroundPlatform.linux,
      )..markHostInstalled();
      controllers.add(controller);
      expect(await controller.setBackground(true), isTrue);
      final file = File('${directory.path}/$appBackgroundFileName');
      expect(jsonDecode(await file.readAsString()), {
        'v': 1,
        'device_id': id,
        'background': true,
        'auto_start': false,
      });
      expect(
        File('${directory.path}/$appBackgroundLockFileName').existsSync(),
        isTrue,
      );
      if (Platform.isLinux || Platform.isMacOS) {
        expect((await file.stat()).mode & 0x1ff, 0x180);
      }
      // No temporary files are left behind.
      expect(directory.listSync().map((e) => e.uri.pathSegments.last).toSet(), {
        appBackgroundFileName,
        appBackgroundLockFileName,
      });
    });

    test('a copy from another machine is not this device\'s', () async {
      final here = fileStore();
      await here.update(
        (_) => const AppBackgroundSettings(
          background: true,
          autoStart: true,
        ).encode('x'),
      );
      final otherId = await fileStore(identity: 'machine-2').deviceId();
      expect(otherId, isNot(await here.deviceId()));
      expect(
        appBackgroundDeviceId('linux', 'machine-1'),
        isNot(appBackgroundDeviceId('windows', 'machine-1')),
      );
    });

    test(
      'an oversized or unreadable file is never taken for settings',
      () async {
        final file = File('${directory.path}/$appBackgroundFileName');
        await file.writeAsString('x' * (appBackgroundMaxFileLength + 1));
        expect(await fileStore().read(), '');
        await file.delete();
        await Directory(file.path).create();
        await expectLater(
          fileStore().read(),
          throwsA(isA<FileSystemException>()),
        );
        final controller = AppBackgroundController(
          store: fileStore(),
          loginItem: login,
          agent: BackgroundAgent(supported: false),
          platform: AppBackgroundPlatform.linux,
        );
        controllers.add(controller);
        await controller.load();
        expect(controller.background, isFalse);
      },
    );

    test('the resident slot is a lock file of its own', () async {
      final slot = FileResidentSlot(directory: () async => directory);
      expect(await slot.claim(), isTrue);
      expect(await slot.claim(), isTrue, reason: 'already held');
      expect(
        File('${directory.path}/${FileResidentSlot.fileName}').existsSync(),
        isTrue,
      );
      await slot.release();
      expect(await slot.claim(), isTrue);
      await slot.release();
    });
  });

  group('the Android agent channel', () {
    const channel = MethodChannel('test/agent_channel');
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return switch (call.method) {
              'acquire' => {'active': true, 'notifications': false},
              'deviceId' => 'not-a-hash',
              _ => null,
            };
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('carries reasons and display strings only', () async {
      final agent = BackgroundAgent(channel: channel, supported: true);
      addTearDown(agent.dispose);
      final grant = await agent.acquire(
        'remote_access',
        texts: BackgroundAgentTexts(
          title: 'line\none ${'x' * 300}',
          labels: const {'remote_access': 'Remote', 'Bad Key': 'x'},
        ),
      );
      expect(grant.active, isTrue);
      expect(grant.notifications, isFalse);
      final arguments = calls.single.arguments as Map;
      expect(arguments['reason'], 'remote_access');
      expect(
        (arguments['title'] as String).length,
        BackgroundAgentTexts.maxLength,
      );
      expect(arguments['title'], isNot(contains('\n')));
      expect(arguments['labels'], {'remote_access': 'Remote'});
      // MCP and boot are not Dart's to hold here; nor is garbage.
      for (final reason in ['mcp', 'boot', 'Remote', '']) {
        expect(() => agent.acquire(reason), throwsArgumentError);
      }
      // A device id that is not a hash is not used.
      expect(await agent.deviceId(), isNull);
      await agent.mirror(background: false, autoStart: true);
      expect(calls.last.arguments, {'background': false, 'autoStart': false});
    });

    test('native events are validated', () async {
      final agent = BackgroundAgent(channel: channel, supported: true);
      addTearDown(agent.dispose);
      final events = <BackgroundAgentEvent>[];
      agent.events.listen(events.add);
      Future<void> native(String method, Object? arguments) =>
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .handlePlatformMessage(
                channel.name,
                const StandardMethodCodec().encodeMethodCall(
                  MethodCall(method, arguments),
                ),
                (_) {},
              );
      await native('stopped', {
        'reasons': ['remote_access', 'Bad!', 3],
        'cause': 'run_stopped',
      });
      await native('stopped', {'reasons': [], 'cause': 'evil'});
      await native('notifications', {'visible': true});
      await native('stopped', 'not a map');
      expect(events, hasLength(3));
      final first = events[0] as BackgroundAgentStopped;
      expect(first.reasons, ['remote_access']);
      expect(first.cause, 'run_stopped');
      expect((events[1] as BackgroundAgentStopped).cause, 'unknown');
      expect((events[2] as BackgroundAgentNotifications).visible, isTrue);
    });

    test('elsewhere nothing crosses', () async {
      final agent = BackgroundAgent(channel: channel, supported: false);
      expect((await agent.acquire('remote_access')).active, isFalse);
      await agent.release('remote_access');
      await agent.mirror(background: true, autoStart: true);
      expect(await agent.deviceId(), isNull);
      expect(calls, isEmpty);
    });
  });
}
