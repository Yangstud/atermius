// The MCP ui_* tools on the Remote devices page (design I29): starting a
// console or a serial session and taking control are the user's own
// actions. They are not in a snapshot, guessed refs do not reach them, and
// their handlers refuse while an AI action runs. Viewing stays reachable.
import 'dart:async';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/mcp/mcp_access_policy.dart';
import 'package:aterm_client/mcp/mcp_tools.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:aterm_client/remote_access/attach/remote_tab_binding.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/ui/mcp_ui_semantics.dart';
import 'package:aterm_client/ui/remote_devices_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/l10n_fixture.dart';

const _self = '11111111-1111-4111-8111-111111111111';
const _office = '22222222-2222-4222-8222-222222222222';
const _vault = '77777777-7777-4777-8777-777777777777';
const _hostA = HostRecord(
  id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  name: 'Build box',
  address: 'build.example.test',
);

RemoteSessionInfo _session(String id, {bool controlled = false}) =>
    RemoteSessionInfo(
      sessionId: id,
      protocol: RemoteSessionProtocol.ssh,
      kind: RemoteSessionKind.host,
      state: RemoteSessionState.connected,
      attachable: true,
      via: RemoteSessionVia.local,
      startedAt: DateTime.utc(2026, 12, 4),
      hostId: _hostA.id,
      vaultId: _vault,
      label: 'Session $id',
      remoteController: controlled,
    );

class _Directory extends ChangeNotifier implements RemoteDirectory {
  final views = <String, RemoteDeviceView>{
    _self: const RemoteDeviceView(
      deviceId: _self,
      name: 'Desk',
      platform: 'linux',
      online: true,
      remoteAccessEnabled: true,
      locked: false,
      sessionSync: true,
      pinRequired: false,
      pinLocked: false,
      features: {},
      sessions: [],
      isSelf: true,
      keyFingerprint: 'SHA256:mine',
    ),
    _office: RemoteDeviceView(
      deviceId: _office,
      name: 'Office PC',
      platform: 'windows',
      online: true,
      remoteAccessEnabled: true,
      locked: false,
      sessionSync: true,
      pinRequired: false,
      pinLocked: false,
      features: const {
        RemoteFeature.egress,
        RemoteFeature.console,
        RemoteFeature.serial,
        RemoteFeature.attachTerminal,
      },
      sessions: [_session('one'), _session('two', controlled: true)],
      isSelf: false,
      keyFingerprint: 'SHA256:office',
    ),
  };
  @override
  DateTime? fetchedAt = DateTime.now();
  @override
  bool get serverSupported => true;
  @override
  List<RemoteDeviceView> get devices => views.values.toList();
  @override
  RemoteDeviceView? device(String deviceId) => views[deviceId];
  @override
  Future<void> refresh() async {}
  @override
  RemoteDirectorySubscription subscribe() => _Subscription();
}

class _Subscription implements RemoteDirectorySubscription {
  @override
  void cancel() {}
}

class _Host implements RemoteDevicesHost {
  @override
  final directory = _Directory();
  final calls = <String>[];

  @override
  String? get selfDeviceId => _self;
  @override
  String get selfKeyFingerprint => 'SHA256:mine';
  @override
  bool get desktopAttachAvailable => false;
  @override
  HostRecord? hostOf(RemoteSessionInfo session) =>
      session.hostId == _hostA.id ? _hostA : null;
  @override
  Future<void> openSession(
    RemoteTargetRef target,
    RemoteSessionInfo session, {
    required bool control,
    bool takeover = false,
  }) async => calls.add(
    '${control ? 'control' : 'view'}:${session.sessionId}'
    '${takeover ? ':takeover' : ''}',
  );
  @override
  Future<void> openConsole(
    String deviceId, {
    String? serialPort,
    int baudRate = 115200,
  }) async => calls.add(serialPort == null ? 'console' : 'serial:$serialPort');
  @override
  Future<List<RemoteSerialPort>> listSerialPorts(String deviceId) async {
    calls.add('ports');
    return const [RemoteSerialPort('COM3', 'USB serial')];
  }

  @override
  Future<void> openFiles(HostRecord host, String deviceId) async =>
      calls.add('files:${host.id}');
  @override
  String errorText(Object error, {String? deviceName}) => '$error';
}

class _Harness {
  _Harness(this.tester, this.host);

  final WidgetTester tester;
  final _Host host;
  int generation = 0;

  late final workspace = McpWorkspace(
    scope: () => 'fixture',
    describe: () => const {},
    hosts: () => const [],
    sessions: () => const [],
    connect: (_) async {},
    openConsole: () async {},
    ui: McpSemanticsUi.instance,
  );

  Future<Map<String, Object?>> call(
    String name, [
    Map<String, dynamic> args = const {},
  ]) async {
    mcpTools.firstWhere((t) => t.name == name).validate(args);
    Map<String, Object?>? result;
    Object? error;
    var done = false;
    unawaited(
      McpToolRunner(workspace, access: (_) => McpAccessMode.readWrite)
          .call(name, args, McpCallContext(() {}))
          .then<void>(
            (value) {
              result = value;
              done = true;
            },
            onError: (Object e) {
              error = e;
              done = true;
            },
          ),
    );
    for (var i = 0; i < 400 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    if (!done) fail('$name did not return');
    if (error != null) throw error!;
    if (result!['snapshot'] case final int number) generation = number;
    return result!;
  }

  Future<String> code(String name, Map<String, dynamic> args) async {
    try {
      await call(name, args);
    } on McpToolException catch (error) {
      return error.code;
    }
    return 'ok';
  }

  Future<List<Map>> rows() async =>
      ((await call('ui_snapshot'))['elements'] as List).cast<Map>();
}

Future<_Harness> _pump(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(900, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(McpSemanticsUi.instance.release);
  addTearDown(McpUiGuard.reset);
  McpUiRefs.clear();
  final host = _Host();
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizationSetup.delegates,
      supportedLocales: AppLocalizationSetup.locales,
      home: Scaffold(body: RemoteDevicesPage(host: host, embedded: true)),
    ),
  );
  await tester.pumpAndSettle();
  return _Harness(tester, host);
}

void _uiTest(String description, Future<void> Function(WidgetTester) body) =>
    testWidgets(description, (tester) async {
      try {
        await body(tester);
      } finally {
        McpSemanticsUi.instance.release();
      }
    });

Finder _key(String key) => find.byKey(ValueKey(key));

void main() {
  useAppLocaleFixture('en');

  _uiTest('spawn and control are not in a snapshot; View and Files are', (
    tester,
  ) async {
    final h = await _pump(tester);
    final labels = (await h.rows()).map((row) => row['label']).toSet();
    for (final hidden in [
      'New console',
      'Serial port…',
      'Control',
      'Take control',
    ]) {
      expect(labels, isNot(contains(hidden)), reason: hidden);
    }
    expect(labels, contains('View'));
    expect(labels, contains('Files'));
    // The user sees them.
    expect(find.text('New console'), findsOneWidget);
    expect(find.text('Control'), findsOneWidget);
    expect(find.text('Take control'), findsOneWidget);
  });

  _uiTest('View stays reachable for an AI client', (tester) async {
    final h = await _pump(tester);
    final view = (await h.rows()).firstWhere((row) => row['label'] == 'View');
    expect(await h.code('ui_click', {'ref': view['ref']}), 'ok');
    await tester.pumpAndSettle();
    expect(h.host.calls, ['view:one']);
  });

  _uiTest('ui_click on New console, Serial port and Control is refused', (
    tester,
  ) async {
    final h = await _pump(tester);
    await h.rows();
    // No ref ever named them; any guessed ref is refused like an unknown one.
    for (var node = 0; node < 300; node++) {
      final code = await h.code('ui_click', {'ref': 's${h.generation}e$node'});
      if (code != 'ok') {
        expect(code, isIn(['stale_ref', 'read_only', 'ui_action_unavailable']));
      }
      await tester.pumpAndSettle();
      // A guessed ref may only reach View or Files: close what they opened.
      h.host.calls.removeWhere(
        (call) => call.startsWith('view:') || call.startsWith('files:'),
      );
      expect(h.host.calls, isEmpty, reason: 'ref s${h.generation}e$node');
    }
  });

  _uiTest('the handlers refuse while an AI action runs', (tester) async {
    final h = await _pump(tester);
    final console = _key('remote_device_console_$_office');
    final serial = _key('remote_device_serial_$_office');
    final control = _key('remote_session_control_one');
    final takeover = _key('remote_session_control_two');
    McpUiGuard.run(() => tester.widget<OutlinedButton>(console).onPressed!());
    McpUiGuard.run(() => tester.widget<OutlinedButton>(serial).onPressed!());
    McpUiGuard.run(() => tester.widget<TextButton>(control).onPressed!());
    McpUiGuard.run(() => tester.widget<TextButton>(takeover).onPressed!());
    await tester.pumpAndSettle();
    expect(h.host.calls, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    // The user's own clicks work once the AI action is over.
    await tester.pump(McpUiGuard.linger + const Duration(milliseconds: 100));
    McpUiGuard.reset();
    await tester.tap(console);
    await tester.pumpAndSettle();
    await tester.tap(control);
    await tester.pumpAndSettle();
    expect(h.host.calls, ['console', 'control:one']);
  });

  _uiTest('the take-over confirmation is out of reach too', (tester) async {
    final h = await _pump(tester);
    await tester.tap(_key('remote_session_control_two'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    final labels = (await h.rows()).map((row) => row['label']).toSet();
    expect(labels, isNot(contains('Take over')));
    // Keys reach the dialog only through the focus, which the protected
    // dialog keeps from the tools: Enter does not confirm it.
    expect(
      await h.code('ui_press_key', {
        'keys': ['enter'],
      }),
      isIn(['ok', 'ui_denied']),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(h.host.calls, isEmpty);
    // The user confirms once the AI action is over.
    await tester.pump(McpUiGuard.linger + const Duration(milliseconds: 100));
    await tester.tap(_key('remote_devices_takeover_confirm'));
    await tester.pumpAndSettle();
    expect(h.host.calls, ['control:two:takeover']);
  });
}
