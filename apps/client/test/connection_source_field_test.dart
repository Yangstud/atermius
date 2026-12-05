// The Host editor's Connection Source field (design §13.2): items per
// capability and device status, live directory updates, and every option
// saved and restored for every protocol.
import 'package:aterm_client/domain/connection_source.dart';
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/ui/connection_source_field.dart';
import 'package:aterm_client/ui/host_editor_panel.dart';
import 'package:aterm_client/ui/ios_native/ios_form.dart';
import 'package:aterm_client/ui/ios_native/ios_mode.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/l10n_fixture.dart';

const _self = '11111111-1111-4111-8111-111111111111';
const _office = '22222222-2222-4222-8222-222222222222';
const _laptop = '33333333-3333-4333-8333-333333333333';
const _off = '44444444-4444-4444-8444-444444444444';
const _locked = '55555555-5555-4555-8555-555555555555';
const _pinLocked = '66666666-6666-4666-8666-666666666666';
const _browser = '77777777-7777-4777-8777-777777777777';
const _gone = '88888888-8888-4888-8888-888888888888';

RemoteDeviceView _view(
  String id,
  String name, {
  bool online = true,
  bool remoteAccessEnabled = true,
  bool locked = false,
  bool pinLocked = false,
  bool isSelf = false,
  String platform = 'linux',
}) => RemoteDeviceView(
  deviceId: id,
  name: name,
  platform: platform,
  online: online,
  remoteAccessEnabled: remoteAccessEnabled,
  locked: locked,
  sessionSync: true,
  pinRequired: false,
  pinLocked: pinLocked,
  features: const {RemoteFeature.egress},
  sessions: const [],
  isSelf: isSelf,
  keyFingerprint: 'SHA256:$name',
);

class _Directory extends ChangeNotifier implements RemoteDirectory {
  _Directory([Iterable<RemoteDeviceView> views = const []]) {
    for (final view in views) {
      this.views[view.deviceId] = view;
    }
  }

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

_Directory _account() => _Directory([
  _view(_self, 'Desk', isSelf: true),
  _view(_office, 'Office PC'),
  _view(_laptop, 'Laptop', online: false, platform: 'macos'),
  _view(_off, 'Old PC', remoteAccessEnabled: false, platform: 'windows'),
  _view(_locked, 'Tablet', locked: true, platform: 'android'),
  _view(_pinLocked, 'Studio', pinLocked: true),
  _view(_browser, 'Browser', platform: 'web'),
]);

ConnectionSourceOptions _options(
  RemoteDirectory directory, {
  bool server = true,
  bool sshDefaultServer = false,
  bool web = false,
}) => ConnectionSourceOptions(
  remoteDirectory: directory,
  selfDeviceId: _self,
  serverAvailable: (_) => server,
  sshDefaultServer: sshDefaultServer,
  web: web,
);

HostRecord _host(HostProtocol protocol, [HostConnectionSource? source]) {
  final host = HostRecord(
    id: 'host-${protocol.name}',
    name: '${protocol.label} host',
    address: '${protocol.name}.example.test',
    port: protocol.defaultPort,
    protocol: protocol,
    username: protocol == HostProtocol.ssh || protocol == HostProtocol.rdp
        ? 'tester'
        : '',
    manifest: const {'custom': 'keep'},
  );
  return source == null ? host : HostConnectionSource.write(host, source);
}

Finder _field() => find.byKey(const ValueKey('host_editor_connection_source'));
Finder _item(String value) =>
    find.byKey(ValueKey('connection_source_item_$value')).last;

void main() {
  useAppLocaleFixture('en');

  group('entries', () {
    final l10n = lookupAppLocalizations(const Locale('en'));
    List<ConnectionSourceEntry> entries(
      ConnectionSourceOptions options, {
      HostProtocol protocol = HostProtocol.ssh,
      HostConnectionSource? current,
    }) => connectionSourceEntries(
      l10n: l10n,
      options: options,
      protocol: protocol,
      current: current,
    );

    test('Local, Server, then other clients by name; never this device', () {
      final list = entries(_options(_account()));
      expect(list.map((e) => e.value), [
        '',
        'local',
        'server',
        'device:$_laptop',
        'device:$_office',
        'device:$_off',
        'device:$_pinLocked',
        'device:$_locked',
      ]);
      expect(list.first.label, 'Local (default)');
      expect(list.any((e) => e.label.contains('this device')), isFalse);
      // A browser is never a source; it cannot reach anything.
      expect(list.any((e) => e.value == 'device:$_browser'), isFalse);
    });

    test('a synced device:<this device> stays shown as this device', () {
      final list = entries(
        _options(_account()),
        current: HostConnectionSource.device(_self),
      );
      final self = list.singleWhere((e) => e.value == 'device:$_self');
      expect(self.label, 'Desk (this device)');
      expect(self.enabled, isTrue);
      expect(self.warning, isFalse);
      expect(self.helper, l10n.connectionSourceHelperLocal);
      expect(list.indexOf(self), 3);
    });

    test('status, warning and selectability follow availability (I27)', () {
      final list = {for (final e in entries(_options(_account()))) e.value: e};
      final online = list['device:$_office']!;
      expect(online.status, ConnectionSourceStatus.online);
      expect(online.enabled && !online.warning, isTrue);
      expect(online.subtitle, 'Online · SHA256:Office PC');
      expect(online.helper, l10n.connectionSourceHelperDevice('Office PC'));

      final offline = list['device:$_laptop']!;
      expect(offline.enabled, isTrue);
      expect(offline.warning, isTrue);
      expect(offline.helper, l10n.connectionSourceWarningOffline('Laptop'));

      final raOff = list['device:$_off']!;
      expect(raOff.enabled, isFalse);
      expect(raOff.status, ConnectionSourceStatus.remoteAccessOff);

      final locked = list['device:$_locked']!;
      expect(locked.enabled && locked.warning, isTrue);
      expect(locked.helper, l10n.connectionSourceWarningLocked('Tablet'));

      final pin = list['device:$_pinLocked']!;
      expect(pin.enabled && pin.warning, isTrue);
      expect(pin.helper, l10n.connectionSourceWarningPinLocked('Studio'));
    });

    test('a saved device that turned remote access off stays shown', () {
      final list = entries(
        _options(_account()),
        current: HostConnectionSource.device(_off),
      );
      final raOff = list.singleWhere((e) => e.value == 'device:$_off');
      expect(raOff.enabled, isTrue, reason: 'the stored value stays visible');
      expect(raOff.warning, isTrue);
    });

    test('an unknown saved device is kept with a warning', () {
      final list = entries(
        _options(_account()),
        current: HostConnectionSource.device(_gone),
      );
      final gone = list.singleWhere((e) => e.value == 'device:$_gone');
      expect(gone.label, l10n.connectionSourceUnknownDevice);
      expect(gone.warning, isTrue);
      expect(gone.helper, l10n.connectionSourceWarningUnknown);
    });

    test('Server is disabled without the capability unless saved', () {
      final list = entries(_options(_account(), server: false));
      final server = list.singleWhere((e) => e.value == 'server');
      expect(server.enabled, isFalse);
      expect(server.subtitle, l10n.connectionSourceServerUnavailable);
      final saved = entries(
        _options(_account(), server: false),
        current: HostConnectionSource.server,
      ).singleWhere((e) => e.value == 'server');
      expect(saved.enabled, isTrue);
      expect(saved.warning, isTrue);
    });

    test('the unset item names the default per protocol and client', () {
      expect(
        entries(_options(_account(), sshDefaultServer: true)).first.label,
        'Server (default)',
      );
      expect(
        entries(
          _options(_account(), sshDefaultServer: true),
          protocol: HostProtocol.telnet,
        ).first.label,
        'Local (default)',
      );
      final web = entries(_options(_account(), web: true));
      expect(web.first.label, l10n.connectionSourceLocalWebDefault);
      expect(web[1].label, l10n.connectionSourceLocalWeb);
      // A desktop through a remote client runs on the server's bridge.
      final desktop = entries(
        _options(_account(), web: true),
        protocol: HostProtocol.rdp,
      ).singleWhere((e) => e.value == 'device:$_office');
      expect(
        desktop.helper,
        l10n.connectionSourceHelperDesktopBridge('Office PC'),
      );
    });

    test('a server without remote access lists no devices', () {
      final directory = _account()..supported = false;
      final list = entries(_options(directory));
      expect(list.map((e) => e.value), ['', 'local', 'server']);
      final saved = entries(
        _options(directory),
        current: HostConnectionSource.device(_office),
      ).last;
      expect(saved.value, 'device:$_office');
      expect(saved.warning, isTrue);
    });
  });

  Future<HostRecord?> edit(
    WidgetTester tester,
    HostRecord original,
    ConnectionSourceOptions options, {
    Future<void> Function()? interact,
  }) async {
    HostRecord? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                saved = await showHostEditorPanel(
                  context,
                  existing: original,
                  groups: [],
                  hosts: [],
                  connectionSources: options,
                );
              },
              child: const Text('Edit'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await interact?.call();
    await tester.tap(find.text('Save encrypted host'));
    await tester.pumpAndSettle();
    return saved;
  }

  String? shown(WidgetTester tester) =>
      tester.widget<DropdownButtonFormField<String>>(_field()).initialValue;

  Future<void> choose(WidgetTester tester, String value) async {
    await tester.ensureVisible(_field());
    await tester.tap(_field());
    await tester.pumpAndSettle();
    await tester.tap(_item(value));
    await tester.pumpAndSettle();
  }

  for (final protocol in HostProtocol.values) {
    testWidgets('the editor saves and restores every option for '
        '${protocol.name}', (tester) async {
      tester.view.physicalSize = const Size(1400, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final directory = _account();
      for (final source in [
        HostConnectionSource.server,
        HostConnectionSource.device(_office),
        HostConnectionSource.local,
        HostConnectionSource.device(_laptop),
      ]) {
        final saved = await edit(
          tester,
          _host(protocol),
          _options(directory),
          interact: () async {
            expect(shown(tester), '', reason: 'unset shows the default');
            await choose(tester, source.storageValue);
            expect(shown(tester), source.storageValue);
          },
        );
        expect(saved!.connectionSource, source);
        expect(saved.manifest?['custom'], 'keep');
        expect(
          saved.manifest?[HostConnectionSource.manifestKey],
          source.storageValue,
        );
        expect(
          saved.manifest?[HostConnectionSource.legacySshKey],
          protocol == HostProtocol.ssh ? source.legacyValue : isNull,
          reason: 'the legacy key is SSH only (§13.1)',
        );
        // Restored as saved when the editor opens again.
        final again = await edit(
          tester,
          saved,
          _options(directory),
          interact: () async {
            expect(shown(tester), source.storageValue);
          },
        );
        expect(again!.manifest, saved.manifest, reason: 'untouched: no change');
      }
      // Back to unset: both keys are removed.
      final unset = await edit(
        tester,
        _host(protocol, HostConnectionSource.server),
        _options(directory),
        interact: () async {
          // A Host that has a source has no unset item; Local is explicit.
          expect(
            find.byKey(const ValueKey('connection_source_item_')),
            findsNothing,
          );
        },
      );
      expect(unset!.connectionSource, HostConnectionSource.server);
    });
  }

  testWidgets('an unset Host saved untouched stays unset', (tester) async {
    final saved = await edit(
      tester,
      _host(HostProtocol.ssh),
      _options(_account()),
    );
    expect(saved!.connectionSource, isNull);
    expect(saved.manifest, {'custom': 'keep'});
  });

  testWidgets('choosing the default item again clears the source', (
    tester,
  ) async {
    final saved = await edit(
      tester,
      _host(HostProtocol.ssh),
      _options(_account()),
      interact: () async {
        await choose(tester, 'server');
        await choose(tester, '');
      },
    );
    expect(saved!.connectionSource, isNull);
    expect(saved.manifest, {'custom': 'keep'});
  });

  testWidgets('a remote-access-off device cannot be chosen', (tester) async {
    final saved = await edit(
      tester,
      _host(HostProtocol.ssh),
      _options(_account()),
      interact: () async {
        await tester.ensureVisible(_field());
        await tester.tap(_field());
        await tester.pumpAndSettle();
        final item = tester.widget<DropdownMenuItem<String>>(
          _item('device:$_off'),
        );
        expect(item.enabled, isFalse);
        expect(
          find.text('Remote access is off · SHA256:Old PC'),
          findsOneWidget,
        );
        await tester.tap(_item('device:$_off'), warnIfMissed: false);
        await tester.pumpAndSettle();
        // The menu is still open or closed without a change.
        if (find.byType(DropdownMenuItem<String>).evaluate().length > 1) {
          await tester.tapAt(const Offset(5, 5));
          await tester.pumpAndSettle();
        }
        expect(shown(tester), '');
      },
    );
    expect(saved!.connectionSource, isNull);
  });

  testWidgets('an offline device is selectable and warns', (tester) async {
    final saved = await edit(
      tester,
      _host(HostProtocol.ssh),
      _options(_account()),
      interact: () async {
        await choose(tester, 'device:$_laptop');
        expect(
          find.text('Laptop is offline: connecting fails until it is back'),
          findsOneWidget,
        );
      },
    );
    expect(saved!.connectionSource, HostConnectionSource.device(_laptop));
  });

  testWidgets('the current device shows as "(this device)"', (tester) async {
    await edit(
      tester,
      _host(HostProtocol.ssh, HostConnectionSource.device(_self)),
      _options(_account()),
      interact: () async {
        expect(find.text('Desk (this device)'), findsOneWidget);
        expect(find.text('Connects from this device'), findsOneWidget);
      },
    );
  });

  testWidgets('the device list updates live while the editor is open', (
    tester,
  ) async {
    final directory = _account();
    await edit(
      tester,
      _host(HostProtocol.ssh, HostConnectionSource.device(_laptop)),
      _options(directory),
      interact: () async {
        expect(directory.subscriptions, 1);
        expect(
          find.text('Laptop is offline: connecting fails until it is back'),
          findsOneWidget,
        );
        directory.put(_view(_laptop, 'Laptop', platform: 'macos'));
        await tester.pump();
        expect(
          find.text('End-to-end encrypted between this device and Laptop'),
          findsOneWidget,
        );
        directory.put(_view(_gone, 'New phone', platform: 'android'));
        await tester.pump();
        await tester.tap(_field());
        await tester.pumpAndSettle();
        expect(_item('device:$_gone'), findsOneWidget);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
      },
    );
    expect(directory.cancelled, 1, reason: 'unsubscribed when closed');
  });

  testWidgets('a stale directory is refreshed when the field opens', (
    tester,
  ) async {
    final directory = _account()
      ..fetchedAt = DateTime.now().subtract(const Duration(minutes: 1));
    await edit(tester, _host(HostProtocol.telnet), _options(directory));
    expect(directory.refreshes, 1);
  });

  testWidgets('the iPhone picker lists sources with status and skips '
      'what cannot be chosen', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    HostRecord? result;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizationSetup.delegates,
        supportedLocales: AppLocalizationSetup.locales,
        theme: ThemeData(platform: TargetPlatform.iOS),
        home: IosNativeScope(
          enabled: true,
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showHostEditorPanel(
                    context,
                    existing: _host(HostProtocol.ssh),
                    groups: [],
                    hosts: [],
                    connectionSources: _options(_account()),
                  );
                },
                child: const Text('Open editor'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open editor'));
    await tester.pumpAndSettle();
    final row = _field();
    expect(
      tester
          .widget<IosPickerRow<String>>(
            find.ancestor(of: row, matching: find.byType(IosPickerRow<String>)),
          )
          .value,
      '',
    );
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('ios_selection_device:$_off')),
      findsNothing,
    );
    expect(find.text('Desk (this device)'), findsNothing);
    expect(
      find.text('Laptop is offline: connecting fails until it is back'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey('ios_selection_device:$_office')),
    );
    await tester.pumpAndSettle();
    final save = find.byKey(const ValueKey('host_editor_save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(result?.connectionSource, HostConnectionSource.device(_office));
    expect(result?.manifest?[HostConnectionSource.legacySshKey], 'device');
  });
}
