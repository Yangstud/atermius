import 'dart:async';
import 'dart:convert';

import 'package:aterm_client/platform/app_background.dart';
import 'package:aterm_client/platform/app_background_host.dart';
import 'package:aterm_client/platform/app_background_store.dart';
import 'package:aterm_client/platform/application_windows.dart';
import 'package:aterm_client/platform/background_agent.dart';
import 'package:aterm_client/platform/login_item.dart';
import 'package:aterm_client/platform/resident_beacon.dart';
import 'package:aterm_client/platform/window_chrome.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

String _file({bool background = true, bool autoStart = false}) => jsonEncode({
  'v': 1,
  'device_id': 'device-a',
  'background': background,
  'auto_start': autoStart,
});

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('atermius/window_chrome_test');
  const runner = MethodChannel('atermius/window_chrome');
  late List<MethodCall> calls;
  late List<MethodCall> runnerCalls;
  late bool trayAvailable;

  /// When set, the runner answers a request for the icon only once this
  /// completes (a desktop whose notification area does not respond).
  Completer<bool>? trayAnswer;
  late bool chromeEnabled;
  late int forcedShows;
  late WindowChromeController chrome;
  late ApplicationWindows windows;
  late MemoryAppBackgroundStore store;
  late AppBackgroundController background;
  late AppBackgroundHost host;
  late _RecordingBeacon beacon;
  late _Slot slot;
  late String tooltip;

  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> fromNative(String method) async {
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method)),
      (_) {},
    );
    await settle();
  }

  List<String> methods() => [
    for (final call in calls)
      if (call.method != 'enable' && call.method != 'enableCloseGuard')
        call.method,
  ];

  AppBackgroundTexts texts() => AppBackgroundTexts(
    tooltip: tooltip,
    open: 'Open',
    quit: 'Quit',
    noticeTitle: 'Still running',
    notice: 'Use the icon',
  );

  AppBackgroundController controllerFor(AppBackgroundPlatform platform) =>
      AppBackgroundController(
        store: store,
        loginItem: const UnsupportedLoginItem(),
        agent: BackgroundAgent(supported: false),
        platform: platform,
      );

  /// A fresh window with its host, as at the start of the process.
  Future<void> start({
    Duration startGrace = const Duration(seconds: 60),
    Duration replyLimit = const Duration(seconds: 8),
    Duration hiddenPoll = const Duration(seconds: 5),
    AppBackgroundPlatform platform = AppBackgroundPlatform.windows,
  }) async {
    calls = [];
    chrome = WindowChromeController(channel: channel, supported: true);
    windows = ApplicationWindows(windowChrome: chrome);
    await windows.start();
    background = controllerFor(platform)..markHostInstalled();
    host = AppBackgroundHost(
      controller: background,
      chrome: chrome,
      windows: windows,
      texts: texts,
      startGrace: startGrace,
      replyLimit: replyLimit,
      hiddenPoll: hiddenPoll,
      forceShow: () async => forcedShows++,
      beacon: beacon = _RecordingBeacon(),
      slot: slot = _Slot(),
    );
  }

  Future<void> restart({
    Duration startGrace = const Duration(seconds: 60),
    Duration replyLimit = const Duration(seconds: 8),
    Duration hiddenPoll = const Duration(seconds: 5),
    AppBackgroundPlatform platform = AppBackgroundPlatform.windows,
  }) async {
    host.dispose();
    chrome.dispose();
    background.dispose();
    await start(
      startGrace: startGrace,
      replyLimit: replyLimit,
      hiddenPoll: hiddenPoll,
      platform: platform,
    );
  }

  setUp(() async {
    trayAvailable = true;
    trayAnswer = null;
    chromeEnabled = true;
    forcedShows = 0;
    tooltip = 'Atermius';
    runnerCalls = [];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      switch (call.method) {
        case 'enable':
          return {
            'enabled': chromeEnabled,
            'maximized': false,
            'minimized': false,
            'focused': true,
          };
        case 'showTray':
          return trayAnswer?.future ?? trayAvailable;
      }
      return null;
    });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(runner, (
      call,
    ) async {
      runnerCalls.add(call);
      return null;
    });
    store = MemoryAppBackgroundStore(value: _file());
    await start();
  });

  tearDown(() {
    host.dispose();
    chrome.dispose();
    background.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(runner, null);
  });

  test('closing with Background on hides to the tray instead of quitting, '
      'whatever runs', () async {
    expect(beacon.up, isFalse);
    await fromNative('closeRequested');
    expect(methods(), ['showTray', 'hide']);
    expect(host.hidden, isTrue);
    expect(slot.held, isTrue);
    // A second start of Atermius can now ask for this window.
    expect(beacon.up, isTrue);
    final tray = calls.firstWhere((call) => call.method == 'showTray');
    expect(tray.arguments, {
      'tooltip': 'Atermius',
      'open': 'Open',
      'quit': 'Quit',
      'noticeTitle': 'Still running',
      'notice': 'Use the icon',
    });

    // The tray icon opens the window again.
    await fromNative('trayOpen');
    expect(methods(), ['showTray', 'hide', 'hideTray', 'show']);
    expect(host.hidden, isFalse);
    expect(beacon.up, isFalse);
    expect(slot.held, isFalse);

    // So does another start of Atermius while the window is hidden.
    calls.clear();
    await fromNative('closeRequested');
    expect(host.hidden, isTrue);
    await beacon.ask();
    expect(methods(), ['showTray', 'hide', 'hideTray', 'show']);
    expect(host.hidden, isFalse);
    expect(beacon.up, isFalse);

    // The notification is shown only the first time.
    calls.clear();
    await fromNative('closeRequested');
    final again = calls.firstWhere((call) => call.method == 'showTray');
    expect((again.arguments as Map)['notice'], '');
    expect(methods(), ['showTray', 'hide']);
  });

  test('Quit from the tray closes for real', () async {
    await fromNative('closeRequested');
    calls.clear();
    await fromNative('trayQuit');
    expect(methods(), ['hideTray', 'closeNow']);
    expect(slot.held, isFalse);
  });

  test('with Background off, closing quits as before', () async {
    store.value = _file(background: false);
    await fromNative('closeRequested');
    expect(methods(), ['closeNow']);
    expect(host.hidden, isFalse);
    expect(slot.claims, 0);
  });

  test('without a tray icon, closing quits', () async {
    trayAvailable = false;
    await fromNative('closeRequested');
    expect(methods(), ['showTray', 'closeNow']);
    expect(host.hidden, isFalse);
    expect(slot.held, isFalse, reason: 'given back for another window');
  });

  test('only one Atermius sits hidden: another one closes for real', () async {
    slot.free = false;
    await fromNative('closeRequested');
    expect(methods(), ['closeNow']);
    expect(host.hidden, isFalse);
  });

  test('closing decides on the saved setting another window changed', () async {
    await background.load();
    expect(background.background, isTrue);
    store.value = _file(background: false);
    await fromNative('closeRequested');
    expect(methods(), ['closeNow']);
  });

  test('turning Background off while hidden brings the window back', () async {
    await restart(hiddenPoll: const Duration(milliseconds: 50));
    await fromNative('closeRequested');
    expect(host.hidden, isTrue);
    calls.clear();
    // Another window turned it off.
    store.value = _file(background: false);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await settle();
    expect(methods(), ['hideTray', 'show']);
    expect(host.hidden, isFalse);
  });

  test('nothing to run any more does not bring the window back', () async {
    background.acquire('mcp');
    await fromNative('closeRequested');
    calls.clear();
    background.release('mcp');
    await settle();
    expect(methods(), isEmpty);
    expect(host.hidden, isTrue);
  });

  test(
    'a quit while hidden (another window updating) stays out of sight',
    () async {
      await fromNative('closeRequested');
      calls.clear();
      var exits = 0;
      windows.registerOwnerCloser(Object(), () async {
        background.release('mcp');
      });
      windows.beforeExit = () async => exits++;
      await windows.requestParentClose(quit: true);
      await settle();
      expect(methods(), isNot(contains('show')));
      expect(methods().last, 'closeNow');
      expect(exits, 1);
    },
  );

  group('a start in the background', () {
    test('stays behind the tray icon while Background is on', () async {
      expect(await host.startInBackground(), isTrue);
      expect(methods(), ['showTray', 'hide']);
      expect(host.hidden, isTrue);
      // A start with the system says nothing.
      final tray = calls.firstWhere((call) => call.method == 'showTray');
      expect((tray.arguments as Map)['noticeTitle'], '');
      expect((tray.arguments as Map)['notice'], '');

      // The workspace loads; MCP and Remote Access come up. Nothing shows
      // the window.
      calls.clear();
      background
        ..acquire('mcp')
        ..acquire('remote_access');
      await settle();
      expect(methods(), isEmpty);

      // The language changed: the tooltip follows.
      tooltip = 'Atermius (zh)';
      background.release('remote_access');
      await settle();
      expect(methods(), ['showTray']);
      expect((calls.single.arguments as Map)['tooltip'], 'Atermius (zh)');
      expect((calls.single.arguments as Map)['notice'], '');
      expect(host.hidden, isTrue);

      // From here on it behaves like a window closed by the user.
      calls.clear();
      await fromNative('trayOpen');
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
      // The first real close of this run still explains the icon.
      calls.clear();
      await fromNative('closeRequested');
      expect(
        (calls.firstWhere((call) => call.method == 'showTray').arguments
            as Map)['notice'],
        'Use the icon',
      );
    });

    test('shows the window when no tray icon can be shown', () async {
      trayAvailable = false;
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['showTray', 'hideTray', 'show']);
      expect(host.hidden, isFalse);
      expect(forcedShows, 0, reason: 'the window controller showed it');
    });

    test('shows the window when Background is off', () async {
      store.value = _file(background: false);
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test('shows the window for a copy of another device\'s settings', () async {
      store.device = 'device-b';
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['hideTray', 'show']);
    });

    test('shows the window when anything fails', () async {
      store.readError = StateError('settings unreadable');
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test('shows the window when another Atermius is already hidden', () async {
      slot.free = false;
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['hideTray', 'show']);
    });

    test(
      'asks the runner itself when the window controller is not set up',
      () async {
        chromeEnabled = false;
        await restart();
        expect(await host.startInBackground(), isFalse);
        // The controller sends nothing in that state, so nothing was hidden
        // and nothing it sends could show the window.
        expect(methods(), isEmpty);
        expect(forcedShows, 1);
        expect(host.hidden, isFalse);
      },
    );

    test('shows the window when nothing needs the background after a while '
        '(e.g. the workspace waits for its password)', () async {
      await restart(startGrace: const Duration(milliseconds: 300));
      expect(await host.startInBackground(), isTrue);
      calls.clear();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await settle();
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test('stays hidden after that time when something runs', () async {
      await restart(startGrace: const Duration(milliseconds: 300));
      await host.startInBackground();
      background.acquire('remote_access');
      calls.clear();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await settle();
      expect(methods(), isEmpty);
      expect(host.hidden, isTrue);
    });
  });

  group('a runner that does not answer', () {
    test('closing still quits after the limit', () async {
      await restart(replyLimit: const Duration(milliseconds: 400));
      trayAnswer = Completer<bool>();
      final closing = fromNative('closeRequested');
      await settle();
      // Asked for the icon, nothing hidden while there is no answer.
      expect(methods(), ['showTray']);
      expect(host.hidden, isFalse);
      await closing;
      expect(methods(), ['showTray', 'closeNow']);
      expect(host.hidden, isFalse);
    });

    test('a start in the background shows the window after the limit, and '
        'takes a late icon away again', () async {
      await restart(replyLimit: const Duration(milliseconds: 400));
      final answer = trayAnswer = Completer<bool>();
      final started = host.startInBackground();
      await settle();
      expect(methods(), ['showTray']);
      expect(await started, isFalse);
      expect(methods(), ['showTray', 'hideTray', 'show']);
      expect(host.hidden, isFalse);

      // The icon turns up after all: the window is already shown, so the
      // icon goes; the window is not hidden behind it.
      calls.clear();
      answer.complete(true);
      await settle();
      expect(methods(), ['hideTray']);
      expect(host.hidden, isFalse);
    });

    test(
      'a late icon is kept when a later close hid the window behind it',
      () async {
        await restart(replyLimit: const Duration(milliseconds: 400));
        final first = trayAnswer = Completer<bool>();
        await host.startInBackground();
        expect(host.hidden, isFalse);
        // The user closes the shown window; this time the runner answers.
        trayAnswer = null;
        calls.clear();
        await fromNative('closeRequested');
        expect(methods(), ['showTray', 'hide']);
        expect(host.hidden, isTrue);
        calls.clear();
        first.complete(true);
        await settle();
        expect(methods(), isEmpty, reason: 'the icon belongs to the close');
        expect(host.hidden, isTrue);
      },
    );

    test('showing the window does not wait for the icon to go', () async {
      await fromNative('closeRequested');
      expect(host.hidden, isTrue);
      calls.clear();
      // Both requests are out before either is answered.
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
        calls.add(call);
        return Completer<Object?>().future;
      });
      unawaited(fromNative('trayOpen'));
      await settle();
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });
  });

  test(
    'an icon that is gone when its text is renewed brings the window back',
    () async {
      await host.startInBackground();
      expect(host.hidden, isTrue);
      calls.clear();
      // E.g. the desktop's notification area went away meanwhile.
      trayAvailable = false;
      tooltip = 'Atermius (ja)';
      background.acquire('mcp');
      await settle();
      expect(methods(), ['showTray', 'hideTray', 'show']);
      expect(host.hidden, isFalse);
    },
  );

  test('macOS: the runner learns whether Quit means quit', () async {
    await restart(platform: AppBackgroundPlatform.macos);
    await background.load();
    await settle();
    expect(runnerCalls.map((c) => c.method), [
      'setBackgroundMode',
      'setBackgroundMode',
    ]);
    expect(runnerCalls.map((c) => (c.arguments as Map)['enabled']), [
      false,
      true,
    ]);
    expect(await background.setBackground(false), isTrue);
    await settle();
    expect((runnerCalls.last.arguments as Map)['enabled'], isFalse);
    // Windows and Linux runners are not asked.
    runnerCalls.clear();
    await restart();
    await background.load();
    await settle();
    expect(runnerCalls, isEmpty);
  });

  group('install', () {
    AppBackgroundHost? install(
      AppBackgroundController controller,
      WindowChromeController chrome,
    ) => AppBackgroundHost.install(
      controller,
      texts: texts,
      chrome: chrome,
      windows: ApplicationWindows(windowChrome: chrome),
    );

    test('Windows, Linux and macOS main windows with the runner bridge', () {
      for (final platform in [
        AppBackgroundPlatform.windows,
        AppBackgroundPlatform.linux,
        AppBackgroundPlatform.macos,
      ]) {
        final controller = controllerFor(platform);
        addTearDown(controller.dispose);
        expect(controller.backgroundSupported, isFalse);
        final installed = install(controller, chrome);
        expect(installed, isNotNull, reason: platform.name);
        expect(controller.backgroundSupported, isTrue, reason: platform.name);
        installed!.dispose();

        // A runner without the window bridge can show no icon.
        final bare = controllerFor(platform);
        addTearDown(bare.dispose);
        final plain = WindowChromeController(
          channel: channel,
          supported: false,
        );
        expect(install(bare, plain), isNull, reason: platform.name);
        expect(bare.backgroundSupported, isFalse, reason: platform.name);
        plain.dispose();
      }
    });

    test('nowhere else', () {
      for (final platform in [
        AppBackgroundPlatform.android,
        AppBackgroundPlatform.ios,
        AppBackgroundPlatform.web,
      ]) {
        final controller = controllerFor(platform);
        addTearDown(controller.dispose);
        expect(install(controller, chrome), isNull, reason: platform.name);
      }
    });
  });
}

/// Records whether the host would answer a second start, and plays one.
class _RecordingBeacon implements ResidentBeacon {
  Future<void> Function()? _onShow;

  bool get up => _onShow != null;

  /// What a second start of Atermius does while the window is hidden.
  Future<void> ask() => _onShow!();

  @override
  Future<void> raise(Future<void> Function() onShow) async => _onShow = onShow;

  @override
  Future<void> lower() async => _onShow = null;
}

/// The resident slot of this OS user.
class _Slot implements AppBackgroundResidentSlot {
  bool free = true;
  bool held = false;
  int claims = 0;

  @override
  Future<bool> claim() async {
    claims++;
    if (!free) return false;
    return held = true;
  }

  @override
  Future<void> release() async => held = false;
}
