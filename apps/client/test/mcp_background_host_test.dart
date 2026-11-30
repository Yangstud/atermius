import 'dart:async';

import 'package:aterm_client/mcp/mcp_bind.dart';
import 'package:aterm_client/mcp/mcp_service.dart';
import 'package:aterm_client/platform/application_windows.dart';
import 'package:aterm_client/platform/mcp_background_host.dart';
import 'package:aterm_client/platform/resident_beacon.dart';
import 'package:aterm_client/platform/window_chrome.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Only what the host reads: whether MCP runs, the saved settings, and
/// change notifications.
class _Mcp extends ChangeNotifier implements McpService {
  bool isRunning = true;
  bool isStarting = false;
  @override
  bool ownsLocalEndpoint = true;
  bool failed = false;
  int port = 8765;
  McpListenSettings settings = const McpListenSettings(enabled: true);
  Object? loadError;
  int loads = 0;

  @override
  bool residentSupported = false;
  @override
  bool get running => isRunning;
  @override
  bool get starting => isStarting;
  @override
  Uri? get endpoint =>
      isRunning ? Uri.parse('http://127.0.0.1:$port/mcp') : null;
  @override
  bool get enabled => settings.enabled;
  @override
  bool get resident => settings.resident;
  @override
  bool get autoStartFailed => failed;
  @override
  Future<void> loadSettings() async {
    loads++;
    if (loadError case final error?) throw error;
  }

  void set(bool value) {
    isRunning = value;
    notifyListeners();
  }

  void changed() => notifyListeners();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('atermius/window_chrome_test');
  late List<MethodCall> calls;
  late bool trayAvailable;

  /// When set, the runner answers a request for the icon only once this
  /// completes (a desktop whose notification area does not respond).
  Completer<bool>? trayAnswer;
  late bool chromeEnabled;
  late int forcedShows;
  late WindowChromeController chrome;
  late ApplicationWindows windows;
  late _Mcp mcp;
  late McpBackgroundHost host;
  late _RecordingBeacon beacon;

  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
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

  McpBackgroundTexts texts() => McpBackgroundTexts(
    tooltip: 'Atermius — MCP ${mcp.port}',
    open: 'Open',
    quit: 'Quit',
    noticeTitle: 'Still running',
    notice: 'Click the icon',
  );

  /// A fresh window with its host, as at the start of the process.
  Future<void> start({
    Duration startGrace = const Duration(seconds: 60),
    Duration replyLimit = const Duration(seconds: 8),
  }) async {
    calls = [];
    chrome = WindowChromeController(channel: channel, supported: true);
    windows = ApplicationWindows(windowChrome: chrome);
    await windows.start();
    host = McpBackgroundHost(
      service: mcp,
      chrome: chrome,
      windows: windows,
      texts: texts,
      startGrace: startGrace,
      replyLimit: replyLimit,
      forceShow: () async => forcedShows++,
      beacon: beacon = _RecordingBeacon(),
    );
  }

  setUp(() async {
    trayAvailable = true;
    trayAnswer = null;
    chromeEnabled = true;
    forcedShows = 0;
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
    mcp = _Mcp();
    await start();
  });

  tearDown(() {
    host.dispose();
    chrome.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'closing with MCP running hides to the tray instead of quitting',
    () async {
      expect(beacon.up, isFalse);
      await fromNative('closeRequested');
      expect(methods(), ['showTray', 'hide']);
      expect(host.hidden, isTrue);
      // A second start of Atermius can now ask for this window.
      expect(beacon.up, isTrue);
      final tray = calls.firstWhere((call) => call.method == 'showTray');
      expect(tray.arguments, {
        'tooltip': 'Atermius — MCP 8765',
        'open': 'Open',
        'quit': 'Quit',
        'noticeTitle': 'Still running',
        'notice': 'Click the icon',
      });

      // The tray icon opens the window again.
      await fromNative('trayOpen');
      expect(methods(), ['showTray', 'hide', 'hideTray', 'show']);
      expect(host.hidden, isFalse);
      expect(beacon.up, isFalse);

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
    },
  );

  test('a window sharing another process listener closes without a tray', () async {
    mcp.ownsLocalEndpoint = false;
    await fromNative('closeRequested');
    expect(methods(), ['closeNow']);
    expect(beacon.up, isFalse);
  });

  test('Quit from the tray closes for real', () async {
    await fromNative('closeRequested');
    calls.clear();
    await fromNative('trayQuit');
    expect(methods(), ['hideTray', 'closeNow']);
  });

  test(
    'without MCP, or without a tray icon, closing quits as before',
    () async {
      mcp.isRunning = false;
      await fromNative('closeRequested');
      expect(methods(), ['closeNow']);
      expect(host.hidden, isFalse);

      // A fresh window controller: the first one is closing.
      host.dispose();
      chrome.dispose();
      mcp = _Mcp();
      trayAvailable = false;
      await start();
      await fromNative('closeRequested');
      expect(methods(), ['showTray', 'closeNow']);
      expect(host.hidden, isFalse);
    },
  );

  test('with resident mode off, closing quits although MCP runs', () async {
    mcp.settings = const McpListenSettings(enabled: true, resident: false);
    await fromNative('closeRequested');
    expect(methods(), ['closeNow']);
    expect(host.hidden, isFalse);
    expect(mcp.loads, 1, reason: 'decided on the saved setting');
  });

  test('closing while MCP is still starting keeps it in the tray', () async {
    mcp
      ..isRunning = false
      ..isStarting = true;
    await fromNative('closeRequested');
    expect(methods(), ['showTray', 'hide']);
    expect(host.hidden, isTrue);
  });

  test('when MCP stops in the background the window comes back', () async {
    await fromNative('closeRequested');
    calls.clear();
    mcp.set(false);
    await settle();
    expect(methods(), ['hideTray', 'show']);
    expect(host.hidden, isFalse);
  });

  test(
    'a quit while hidden (another window updating) stays out of sight',
    () async {
      await fromNative('closeRequested');
      calls.clear();
      var exits = 0;
      // MCP stops as the workspace closes during the quit.
      windows.registerOwnerCloser(Object(), () async => mcp.set(false));
      windows.beforeExit = () async => exits++;
      await windows.requestParentClose(quit: true);
      await settle();
      expect(methods(), isNot(contains('show')));
      expect(methods().last, 'closeNow');
      expect(exits, 1);
    },
  );

  group('a start in the background', () {
    test(
      'stays behind the tray icon while MCP is on in resident mode',
      () async {
        // The workspace is not unlocked yet: MCP is enabled, not running.
        mcp.isRunning = false;
        expect(await host.startInBackground(), isTrue);
        expect(methods(), ['showTray', 'hide']);
        expect(host.hidden, isTrue);
        // A start with the system says nothing.
        final tray = calls.firstWhere((call) => call.method == 'showTray');
        expect((tray.arguments as Map)['noticeTitle'], '');
        expect((tray.arguments as Map)['notice'], '');

        // The workspace loads; MCP is on its way. Nothing shows the window.
        calls.clear();
        mcp.changed();
        mcp
          ..isStarting = true
          ..changed();
        await settle();
        expect(methods(), isEmpty);

        // MCP listens on another port than the icon said: its text follows.
        mcp
          ..isStarting = false
          ..port = 9100
          ..set(true);
        await settle();
        expect(methods(), ['showTray']);
        expect(
          (calls.single.arguments as Map)['tooltip'],
          'Atermius — MCP 9100',
        );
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
          'Click the icon',
        );
      },
    );

    test('shows the window when no tray icon can be shown', () async {
      trayAvailable = false;
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['showTray', 'hideTray', 'show']);
      expect(host.hidden, isFalse);
      expect(forcedShows, 0, reason: 'the window controller showed it');
    });

    test('shows the window when MCP is not enabled on this device', () async {
      mcp
        ..isRunning = false
        ..settings = const McpListenSettings();
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test('shows the window when resident mode is off', () async {
      mcp.settings = const McpListenSettings(enabled: true, resident: false);
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test('shows the window when anything fails', () async {
      mcp.loadError = StateError('settings unreadable');
      expect(await host.startInBackground(), isFalse);
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test(
      'asks the runner itself when the window controller is not set up',
      () async {
        host.dispose();
        chrome.dispose();
        chromeEnabled = false;
        await start();
        expect(await host.startInBackground(), isFalse);
        // The controller sends nothing in that state, so nothing was hidden
        // and nothing it sends could show the window.
        expect(methods(), isEmpty);
        expect(forcedShows, 1);
        expect(host.hidden, isFalse);
      },
    );

    test('shows the window when MCP could not start by itself', () async {
      mcp.isRunning = false;
      await host.startInBackground();
      calls.clear();
      // The port is taken by something else.
      mcp
        ..failed = true
        ..changed();
      await settle();
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test('shows the window when MCP has not started after a while', () async {
      host.dispose();
      chrome.dispose();
      mcp.isRunning = false;
      await start(startGrace: const Duration(milliseconds: 300));
      expect(await host.startInBackground(), isTrue);
      calls.clear();
      // E.g. the workspace waits for its password.
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await settle();
      expect(methods(), ['hideTray', 'show']);
      expect(host.hidden, isFalse);
    });

    test('stays hidden after that time when MCP runs', () async {
      host.dispose();
      chrome.dispose();
      mcp.isRunning = false;
      await start(startGrace: const Duration(milliseconds: 300));
      await host.startInBackground();
      mcp.set(true);
      calls.clear();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await settle();
      expect(methods(), isEmpty);
      expect(host.hidden, isTrue);
      // And comes back when MCP stops later, as after a close.
      mcp.set(false);
      await settle();
      expect(methods(), ['hideTray', 'show']);
    });
  });

  group('a runner that does not answer', () {
    Future<void> restart() async {
      host.dispose();
      chrome.dispose();
      await start(replyLimit: const Duration(milliseconds: 400));
    }

    test('closing still quits after the limit', () async {
      await restart();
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
      await restart();
      mcp.isRunning = false;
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
        await restart();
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
      mcp.isRunning = false;
      await host.startInBackground();
      expect(host.hidden, isTrue);
      calls.clear();
      // E.g. the desktop's notification area went away meanwhile.
      trayAvailable = false;
      mcp
        ..port = 9100
        ..set(true);
      await settle();
      expect(methods(), ['showTray', 'hideTray', 'show']);
      expect(host.hidden, isFalse);
    },
  );

  group('install', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    McpBackgroundHost? install(WindowChromeController controller) =>
        McpBackgroundHost.install(
          mcp,
          texts: texts,
          chrome: controller,
          windows: ApplicationWindows(windowChrome: controller),
        );

    test('Windows and Linux main windows, where the runner has the bridge', () {
      for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
        debugDefaultTargetPlatformOverride = platform;
        mcp = _Mcp();
        final installed = install(chrome);
        expect(installed, isNotNull, reason: platform.name);
        expect(mcp.residentSupported, isTrue, reason: platform.name);
        installed!.dispose();

        // A runner without the window bridge can show no tray icon.
        mcp = _Mcp();
        final bare = WindowChromeController(channel: channel, supported: false);
        expect(install(bare), isNull, reason: platform.name);
        expect(mcp.residentSupported, isFalse, reason: platform.name);
        bare.dispose();
      }
    });

    test('nowhere else', () {
      for (final platform in [
        TargetPlatform.macOS,
        TargetPlatform.android,
        TargetPlatform.iOS,
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        mcp = _Mcp();
        expect(install(chrome), isNull, reason: platform.name);
        expect(mcp.residentSupported, isFalse, reason: platform.name);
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
