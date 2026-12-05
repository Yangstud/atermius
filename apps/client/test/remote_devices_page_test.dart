// The Remote devices page (design §7.7, §7.8, I33, I36): devices with
// status and key fingerprints, their sessions with View / Control and
// Files, console and serial sessions started there.
import 'dart:async';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/remote_access/attach/remote_tab_binding.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/ui/remote_devices_page.dart';
import 'package:aterm_client/ui/workspace_controls.dart';
import 'package:aterm_client/ui/workspace_tab_bar.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/l10n_fixture.dart';

const _self = '11111111-1111-4111-8111-111111111111';
const _office = '22222222-2222-4222-8222-222222222222';
const _laptop = '33333333-3333-4333-8333-333333333333';
const _off = '44444444-4444-4444-8444-444444444444';
const _browser = '55555555-5555-4555-8555-555555555555';
const _quiet = '66666666-6666-4666-8666-666666666666';
const _vault = '77777777-7777-4777-8777-777777777777';

const _hostA = HostRecord(
  id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  name: 'Build box',
  address: 'build.example.test',
);

RemoteSessionInfo _session(
  String id, {
  RemoteSessionProtocol protocol = RemoteSessionProtocol.ssh,
  bool attachable = true,
  RemoteSessionVia via = RemoteSessionVia.local,
  String? hostId,
  String? vaultId,
  String? label,
  bool controlled = false,
  int viewers = 0,
}) => RemoteSessionInfo(
  sessionId: id,
  protocol: protocol,
  kind: RemoteSessionKind.host,
  state: RemoteSessionState.connected,
  attachable: attachable,
  via: via,
  startedAt: DateTime.utc(2026, 12, 4),
  instanceId: 'instance-$id',
  vaultId: vaultId,
  hostId: hostId,
  label: label,
  remoteController: controlled,
  viewers: viewers,
);

RemoteDeviceView _view(
  String id,
  String name, {
  bool online = true,
  bool remoteAccessEnabled = true,
  bool sessionSync = true,
  bool isSelf = false,
  String platform = 'linux',
  Set<String> features = const {
    RemoteFeature.egress,
    RemoteFeature.console,
    RemoteFeature.serial,
    RemoteFeature.attachTerminal,
    RemoteFeature.attachDesktop,
  },
  List<RemoteSessionInfo> sessions = const [],
}) => RemoteDeviceView(
  deviceId: id,
  name: name,
  platform: platform,
  online: online,
  remoteAccessEnabled: remoteAccessEnabled,
  locked: false,
  sessionSync: sessionSync,
  pinRequired: false,
  pinLocked: false,
  features: features,
  sessions: sessions,
  isSelf: isSelf,
  keyFingerprint: 'SHA256:$name',
);

class _Directory extends ChangeNotifier implements RemoteDirectory {
  final Map<String, RemoteDeviceView> views = {};
  bool supported = true;
  int subscriptions = 0;
  int cancelled = 0;
  int refreshes = 0;
  @override
  DateTime? fetchedAt = DateTime.now();

  @override
  bool get serverSupported => supported;
  @override
  List<RemoteDeviceView> get devices => views.values.toList();
  @override
  RemoteDeviceView? device(String deviceId) => views[deviceId];
  @override
  Future<void> refresh() async {
    refreshes++;
    fetchedAt = DateTime.now();
  }

  @override
  RemoteDirectorySubscription subscribe() {
    subscriptions++;
    return _Subscription(this);
  }

  void put(RemoteDeviceView view) {
    views[view.deviceId] = view;
    notifyListeners();
  }
}

class _Subscription implements RemoteDirectorySubscription {
  _Subscription(this.directory);
  final _Directory directory;
  @override
  void cancel() => directory.cancelled++;
}

class _Host implements RemoteDevicesHost {
  _Host(this.directory);

  @override
  final _Directory directory;
  final calls = <String>[];
  bool desktops = false;
  Object? failure;
  List<RemoteSerialPort> ports = const [
    RemoteSerialPort('/dev/ttyUSB0', 'USB serial'),
    RemoteSerialPort('/dev/ttyS0', 'COM1', busy: true),
    RemoteSerialPort('/dev/ttyACM0', 'Modem', available: false),
  ];

  @override
  String? get selfDeviceId => _self;
  @override
  String get selfKeyFingerprint => 'SHA256:mine';
  @override
  bool get desktopAttachAvailable => desktops;

  @override
  HostRecord? hostOf(RemoteSessionInfo session) =>
      session.hostId == _hostA.id && session.vaultId == _vault ? _hostA : null;

  Future<void> _call(String what) async {
    calls.add(what);
    if (failure case final error?) throw error;
  }

  @override
  Future<void> openSession(
    RemoteTargetRef target,
    RemoteSessionInfo session, {
    required bool control,
    bool takeover = false,
  }) => _call(
    '${control ? 'control' : 'view'}:${target.deviceId}:${session.sessionId}'
    ':${target.instanceId}${takeover ? ':takeover' : ''}',
  );

  @override
  Future<void> openConsole(
    String deviceId, {
    String? serialPort,
    int baudRate = 115200,
  }) => _call(
    serialPort == null
        ? 'console:$deviceId'
        : 'serial:$deviceId:$serialPort:$baudRate',
  );

  @override
  Future<List<RemoteSerialPort>> listSerialPorts(String deviceId) async {
    await _call('ports:$deviceId');
    return ports;
  }

  @override
  Future<void> openFiles(HostRecord host, String deviceId) =>
      _call('files:${host.id}:$deviceId');

  @override
  String errorText(Object error, {String? deviceName}) =>
      'failed on $deviceName: ${error is RemoteAccessException ? error.code : error}';
}

_Directory _account() {
  final directory = _Directory();
  for (final view in [
    _view(_self, 'Desk', isSelf: true),
    _view(
      _office,
      'Office PC',
      sessions: [
        _session('s-build', hostId: _hostA.id, vaultId: _vault),
        _session('s-quick', label: 'root@10.0.0.9', controlled: true),
        _session('s-sync', via: RemoteSessionVia.server, label: 'Synced'),
        _session('s-rdp', protocol: RemoteSessionProtocol.rdp, label: 'Win'),
        _session('s-other-vault', hostId: _hostA.id, vaultId: 'elsewhere'),
      ],
    ),
    _view(_laptop, 'Laptop', online: false, platform: 'macos'),
    _view(_off, 'Old PC', remoteAccessEnabled: false, platform: 'windows'),
    _view(_browser, 'Browser', platform: 'web'),
    _view(
      _quiet,
      'Phone',
      platform: 'android',
      sessionSync: false,
      features: const {RemoteFeature.egress},
    ),
  ]) {
    directory.views[view.deviceId] = view;
  }
  return directory;
}

Future<_Host> _pump(
  WidgetTester tester, {
  _Directory? directory,
  bool consoleOnly = false,
}) async {
  await tester.binding.setSurfaceSize(const Size(900, 1400));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final host = _Host(directory ?? _account());
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizationSetup.delegates,
      supportedLocales: AppLocalizationSetup.locales,
      home: Scaffold(
        body: RemoteDevicesPage(
          host: host,
          consoleOnly: consoleOnly,
          embedded: true,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return host;
}

Finder _key(String key) => find.byKey(ValueKey(key));

Finder _in(String device, Finder finder) =>
    find.descendant(of: _key('remote_device_$device'), matching: finder);

void main() {
  useAppLocaleFixture('en');

  testWidgets('lists this device first, then clients with status and keys', (
    tester,
  ) async {
    final host = await _pump(tester);
    expect(find.text('Desk (this device)'), findsOneWidget);
    expect(find.text('Key SHA256:mine'), findsOneWidget);
    expect(
      tester.getTopLeft(_key('remote_devices_self')).dy,
      lessThan(tester.getTopLeft(_key('remote_device_$_office')).dy),
    );
    // This device and browsers are not targets.
    expect(_key('remote_device_$_self'), findsNothing);
    expect(_key('remote_device_$_browser'), findsNothing);
    expect(
      tester.widget<Text>(_key('remote_device_status_$_office')).data,
      'Online',
    );
    expect(
      tester.widget<Text>(_key('remote_device_status_$_laptop')).data,
      'Offline',
    );
    expect(
      tester.widget<Text>(_key('remote_device_status_$_off')).data,
      'Remote access is off',
    );
    expect(_in(_office, find.text('Key SHA256:Office PC')), findsOneWidget);
    expect(host.directory.subscriptions, 1);
  });

  testWidgets('sessions offer View and Control where attachable', (
    tester,
  ) async {
    final host = await _pump(tester);
    expect(_key('remote_session_view_s-build'), findsOneWidget);
    expect(_key('remote_session_control_s-build'), findsOneWidget);
    // Server Sync sessions and desktops without an opener are listed only.
    expect(find.text('Synced'), findsOneWidget);
    expect(_key('remote_session_view_s-sync'), findsNothing);
    expect(_key('remote_session_view_s-rdp'), findsNothing);
    // A device with session sync off shows that instead of sessions.
    expect(_in(_quiet, find.text('Session sync is off')), findsOneWidget);
    // A host of this Vault is named by its record, others by their label.
    expect(_in(_office, find.text('Build box')), findsOneWidget);
    expect(_in(_office, find.text('root@10.0.0.9')), findsOneWidget);

    await tester.tap(_key('remote_session_view_s-build'));
    await tester.pumpAndSettle();
    expect(host.calls, ['view:$_office:s-build:instance-s-build']);
    await tester.tap(_key('remote_session_control_s-build'));
    await tester.pumpAndSettle();
    expect(host.calls.last, 'control:$_office:s-build:instance-s-build');
  });

  testWidgets('desktop sessions are offered once desktops can attach', (
    tester,
  ) async {
    final directory = _account();
    final host = _Host(directory)..desktops = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: RemoteDevicesPage(host: host, embedded: true)),
      ),
    );
    await tester.pumpAndSettle();
    expect(_key('remote_session_view_s-rdp'), findsOneWidget);
  });

  testWidgets('taking control from another device asks first', (tester) async {
    final host = await _pump(tester);
    final control = _key('remote_session_control_s-quick');
    expect(
      find.descendant(of: control, matching: find.text('Take control')),
      findsOneWidget,
    );
    await tester.tap(control);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(host.calls, isEmpty);
    await tester.tap(control);
    await tester.pumpAndSettle();
    await tester.tap(_key('remote_devices_takeover_confirm'));
    await tester.pumpAndSettle();
    expect(host.calls, ['control:$_office:s-quick:instance-s-quick:takeover']);
  });

  testWidgets('Files opens a Host of this Vault through that device (I33)', (
    tester,
  ) async {
    final host = await _pump(tester);
    expect(_key('remote_session_files_s-build'), findsOneWidget);
    // Not for a quick connection or a Host of another Vault.
    expect(_key('remote_session_files_s-quick'), findsNothing);
    expect(_key('remote_session_files_s-other-vault'), findsNothing);
    await tester.tap(_key('remote_session_files_s-build'));
    await tester.pumpAndSettle();
    expect(host.calls, ['files:${_hostA.id}:$_office']);
  });

  testWidgets('New console starts a shell on the device', (tester) async {
    final host = await _pump(tester);
    await tester.tap(_key('remote_device_console_$_office'));
    await tester.pumpAndSettle();
    expect(host.calls, ['console:$_office']);
  });

  testWidgets('offline and remote-access-off devices cannot be used', (
    tester,
  ) async {
    await _pump(tester);
    for (final id in [_laptop, _off]) {
      expect(
        tester
            .widget<OutlinedButton>(_key('remote_device_console_$id'))
            .onPressed,
        isNull,
      );
    }
    expect(_key('remote_device_console_$_quiet'), findsNothing);
  });

  testWidgets('Serial port lists the ports and opens the chosen one', (
    tester,
  ) async {
    final host = await _pump(tester);
    await tester.tap(_key('remote_device_serial_$_office'));
    await tester.pumpAndSettle();
    expect(host.calls, ['ports:$_office']);
    expect(find.text('Serial port on Office PC'), findsOneWidget);
    // Busy and unusable ports are shown but cannot be chosen.
    expect(
      tester
          .widget<RadioListTile<String>>(_key('remote_serial_/dev/ttyS0'))
          .enabled,
      isFalse,
    );
    expect(
      tester
          .widget<RadioListTile<String>>(_key('remote_serial_/dev/ttyACM0'))
          .enabled,
      isFalse,
    );
    await tester.tap(_key('remote_serial_baud'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('9600').last);
    await tester.pumpAndSettle();
    await tester.tap(_key('remote_serial_open'));
    await tester.pumpAndSettle();
    expect(host.calls, ['ports:$_office', 'serial:$_office:/dev/ttyUSB0:9600']);
  });

  testWidgets('errors are shown as notices with the device name', (
    tester,
  ) async {
    final host = await _pump(tester);
    host.failure = const RemoteAccessException(RemoteErrorCode.targetOffline);
    await tester.tap(_key('remote_device_console_$_office'));
    await tester.pumpAndSettle();
    expect(
      find.text('failed on Office PC: REMOTE_TARGET_OFFLINE'),
      findsOneWidget,
    );
    expect(host.calls, ['console:$_office']);
    // The page stays usable.
    host.failure = null;
    await tester.tap(_key('remote_device_console_$_office'));
    await tester.pump();
    expect(host.calls, ['console:$_office', 'console:$_office']);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('Console on another device lists only devices that can', (
    tester,
  ) async {
    await _pump(tester, consoleOnly: true);
    expect(_key('remote_device_$_office'), findsOneWidget);
    expect(_key('remote_device_$_quiet'), findsNothing);
    expect(_key('remote_session_view_s-build'), findsNothing);
  });

  testWidgets('the list follows the directory live and refreshes on demand', (
    tester,
  ) async {
    final directory = _account();
    final host = await _pump(tester, directory: directory);
    directory.put(_view(_laptop, 'Laptop', platform: 'macos'));
    await tester.pump();
    expect(
      tester.widget<Text>(_key('remote_device_status_$_laptop')).data,
      'Online',
    );
    await tester.tap(_key('remote_devices_refresh'));
    await tester.pumpAndSettle();
    expect(directory.refreshes, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(host.directory.cancelled, 1);
  });

  testWidgets('a server without remote access says so', (tester) async {
    final directory = _account()..supported = false;
    await _pump(tester, directory: directory);
    expect(
      find.text("Remote access isn't available on this server"),
      findsOneWidget,
    );
    expect(_key('remote_device_$_office'), findsNothing);
    expect(directory.subscriptions, 0);
  });

  testWidgets('opens as a side sheet and closes', (tester) async {
    final host = _Host(_account());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(showRemoteDevicesPage(context, host)),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Remote devices'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.text('Remote devices'), findsNothing);
  });

  testWidgets('a remote tab shows the device badge and its actions', (
    tester,
  ) async {
    final calls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkspaceTabBar(
            tabs: [
              const WorkspaceTab(id: 'home', title: 'Hosts', isHome: true),
              WorkspaceTab(
                id: 'attached',
                title: 'Console · Office PC',
                isConnected: true,
                remoteDevice: 'Office PC',
                remoteActions: [
                  WorkspaceAction(
                    'take_control',
                    'Take control',
                    Icons.keyboard_outlined,
                    () => calls.add('take'),
                  ),
                  WorkspaceAction(
                    'end_on_device',
                    'End on Office PC',
                    Icons.stop_circle_outlined,
                    () => calls.add('end'),
                    destructive: true,
                  ),
                ],
              ),
              const WorkspaceTab(id: 'plain', title: 'Local'),
            ],
            selectedId: 'attached',
            onSelect: (_) {},
            onClose: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(_key('workspace-tab-remote-badge-attached'), findsOneWidget);
    expect(_key('workspace-tab-remote-badge-plain'), findsNothing);
    final click = await tester.startGesture(
      tester.getCenter(_key('workspace-tab-attached')),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await click.up();
    await tester.pumpAndSettle();
    expect(find.text('End on Office PC'), findsOneWidget);
    await tester.tap(find.text('Take control'));
    await tester.pumpAndSettle();
    expect(calls, ['take']);
  });

  // Phones show the tab list instead of the strip: each row's menu button
  // and a long press on the tab reach the same remote actions (End on
  // <device> included), so a session spawned from a phone can be ended there.
  testWidgets(
    'on a phone the tab list and a long press offer the remote actions',
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final calls = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                WorkspaceTabBar(
                  tabs: [
                    const WorkspaceTab(
                      id: 'home',
                      title: 'Hosts',
                      isHome: true,
                    ),
                    WorkspaceTab(
                      id: 'attached',
                      title: 'Console · Office PC',
                      isConnected: true,
                      remoteDevice: 'Office PC',
                      remoteActions: [
                        WorkspaceAction(
                          'detach',
                          'Detach',
                          Icons.link_off_rounded,
                          () => calls.add('detach'),
                        ),
                        WorkspaceAction(
                          'end_on_device',
                          'End on Office PC',
                          Icons.stop_circle_outlined,
                          () => calls.add('end'),
                          destructive: true,
                        ),
                      ],
                    ),
                    const WorkspaceTab(id: 'plain', title: 'Local'),
                  ],
                  selectedId: 'attached',
                  onSelect: (_) {},
                  onClose: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final list = _key('workspace-tab-list-button');
      expect(list, findsOneWidget, reason: 'the phone tab switcher');
      await tester.tap(list);
      await tester.pumpAndSettle();
      final rows = _key('workspace-tab-list');
      expect(rows, findsOneWidget);
      await tester.tap(
        find
            .descendant(of: rows, matching: find.byIcon(Icons.more_horiz))
            .first,
      );
      await tester.pumpAndSettle();
      expect(_key('tab_remote_detach'), findsOneWidget);
      await tester.tap(_key('tab_remote_end_on_device'));
      await tester.pumpAndSettle();
      expect(calls, ['end']);
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        // iOS can switch the list back to its strip of tabs.
        if (rows.evaluate().isEmpty) {
          await tester.tap(list);
          await tester.pumpAndSettle();
        }
        await tester.tap(_key('workspace-show-tab-strip'));
        await tester.pumpAndSettle();
        await tester.longPress(_key('workspace-tab-attached'));
        await tester.pumpAndSettle();
        await tester.tap(_key('tab_remote_detach'));
        await tester.pumpAndSettle();
        expect(calls, ['end', 'detach']);
      }
    },
  );
}
