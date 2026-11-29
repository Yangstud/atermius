// The MCP ui_* tools against real widgets: the Flutter semantics tree is
// read and operated by McpSemanticsUi, and the tool runner decides what an
// AI client may see and do (panes of denied and read-only machines,
// protected areas, masked fields, stale refs).
import 'dart:async';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/app_localizations.dart';
import 'package:aterm_client/mcp/mcp_access_policy.dart';
import 'package:aterm_client/mcp/mcp_tools.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:aterm_client/ui/app_motion.dart';
import 'package:aterm_client/ui/dialog_frames.dart';
import 'package:aterm_client/ui/mcp_ui_protected.dart';
import 'package:aterm_client/ui/mcp_ui_scope.dart';
import 'package:aterm_client/ui/mcp_ui_semantics.dart';
import 'package:aterm_client/ui/password_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A small workspace: a button row, three panes (machines with read-write,
/// read-only and no access), a host list, a protected settings area and a
/// few fields.
class _App extends StatefulWidget {
  const _App();

  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> with DialogFrameOwner<_App> {
  @override
  late final DialogFrameController dialogFrames = DialogFrameController(
    currentFrame: () => 'home:hosts',
  );

  final log = <String>[];
  final command = TextEditingController();
  final password = TextEditingController(text: 'hunter2');
  final vaultPassword = TextEditingController(text: 'correct horse');
  final protectedFocus = FocusNode();
  bool allowEverything = false;
  bool revealed = false;
  String hostLabel = 'Connect web';
  String? submitted;

  void note(String what) => setState(() => log.add(what));
  void rename(String label) => setState(() => hostLabel = label);

  @override
  void dispose() {
    dialogFrames.dispose();
    command.dispose();
    password.dispose();
    vaultPassword.dispose();
    protectedFocus.dispose();
    super.dispose();
  }

  Widget _pane(String id) => Expanded(
    child: DialogFrame(
      id: id,
      child: Column(
        children: [
          Text('output of $id'),
          TextButton(onPressed: () => note('run $id'), child: Text('Run $id')),
          if (id == 'pane-a') ...[
            TextField(
              controller: command,
              decoration: const InputDecoration(labelText: 'Command'),
              onSubmitted: (text) => setState(() => submitted = text),
            ),
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showAppDialog<void>(
                  context: context,
                  builder: (dialog) => AlertDialog(
                    title: const Text('Close pane-a?'),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialog),
                        child: const Text('Keep'),
                      ),
                      TextButton(
                        onPressed: () {
                          note('closed pane-a');
                          Navigator.pop(dialog);
                        },
                        child: const Text('Close it'),
                      ),
                    ],
                  ),
                ),
                child: const Text('Ask in pane'),
              ),
            ),
          ],
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => DialogFrameLayer(
    controller: dialogFrames,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            TextButton(
              onPressed: () => note('settings'),
              child: const Text('Settings'),
            ),
            TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (dialog) => AlertDialog(
                  title: const Text('Delete everything?'),
                  content: const Text('This cannot be undone.'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialog),
                      child: const Text('Cancel'),
                    ),
                    TextButton(
                      onPressed: () {
                        note('deleted');
                        Navigator.pop(dialog);
                      },
                      child: const Text('Delete'),
                    ),
                  ],
                ),
              ),
              child: const Text('Open dialog'),
            ),
            GestureDetector(
              onSecondaryTapDown: (_) => note('context menu'),
              onDoubleTap: () => note('double'),
              child: const Padding(
                padding: EdgeInsets.all(8),
                child: Text('Right-click me'),
              ),
            ),
            McpUiScope.host(
              'h-web',
              child: TextButton(
                onPressed: () => note(hostLabel),
                child: Text(hostLabel),
              ),
            ),
            McpUiScope.host(
              'h-db',
              child: TextButton(
                onPressed: () => note('connect db'),
                child: const Text('Connect secret-db'),
              ),
            ),
          ],
        ),
        SizedBox(
          height: 230,
          child: Row(children: [_pane('pane-a'), _pane('pane-b'), _pane('pane-c')]),
        ),
        McpUiProtected(
          child: Row(
            children: [
              const Text('AI default access'),
              Switch(
                value: allowEverything,
                onChanged: (value) => setState(() => allowEverything = value),
              ),
              PopupMenuButton<String>(
                tooltip: 'Access menu',
                onSelected: note,
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'granted', child: Text('Read & write')),
                ],
              ),
              MenuAnchor(
                menuChildren: [
                  MenuItemButton(
                    onPressed: () => note('anchored grant'),
                    child: const Text('Grant from anchor'),
                  ),
                ],
                builder: (context, controller, _) => TextButton(
                  onPressed: controller.open,
                  child: const Text('More access'),
                ),
              ),
              SizedBox(
                width: 120,
                child: TextField(
                  focusNode: protectedFocus,
                  decoration: const InputDecoration(labelText: 'Token'),
                ),
              ),
              Builder(
                builder: (context) => TextButton(
                  onPressed: () => showAppDialog<void>(
                    context: context,
                    builder: (dialog) => AlertDialog(
                      title: const Text('Reset the token?'),
                      actions: [
                        TextButton(
                          autofocus: true,
                          onPressed: () {
                            note('token reset');
                            Navigator.pop(dialog);
                          },
                          child: const Text('Reset now'),
                        ),
                      ],
                    ),
                  ),
                  child: const Text('Reset token'),
                ),
              ),
              DropdownButton<String>(
                value: 'Deny',
                onChanged: (value) => note('dropdown $value'),
                items: const [
                  DropdownMenuItem(value: 'Deny', child: Text('Deny')),
                  DropdownMenuItem(value: 'Allow all', child: Text('Allow all')),
                ],
              ),
            ],
          ),
        ),
        Row(
          children: [
            SizedBox(
              width: 200,
              child: TextField(
                controller: password,
                obscureText: !revealed,
                decoration: InputDecoration(
                  labelText: 'Password',
                  suffixIcon: IconButton(
                    tooltip: 'Show it',
                    onPressed: () => setState(() => revealed = !revealed),
                    icon: const Icon(Icons.visibility),
                  ),
                ),
              ),
            ),
            SizedBox(
              width: 240,
              child: PasswordField(
                fieldKey: const ValueKey('vault_password'),
                controller: vaultPassword,
                decoration: const InputDecoration(labelText: 'Vault password'),
              ),
            ),
          ],
        ),
        Expanded(
          child: ListView.builder(
            itemCount: 200,
            itemExtent: 40,
            itemBuilder: (context, index) => ListTile(
              title: Text('Row $index'),
              onTap: () => note('row $index'),
            ),
          ),
        ),
      ],
    ),
  );
}

const _hosts = [
  HostRecord(id: 'h-web', name: 'web-1', address: 'web1.example'),
  HostRecord(id: 'h-log', name: 'logs', address: 'logs.example'),
  HostRecord(id: 'h-db', name: 'secret-db', address: 'db.internal'),
];

class _Harness {
  _Harness(this.tester, this.state);

  final WidgetTester tester;
  final _AppState state;
  var defaultAccess = McpAccessMode.readWrite;
  var hosts = <String, McpAccessMode>{
    'h-web': McpAccessMode.readWrite,
    'h-log': McpAccessMode.readOnly,
    'h-db': McpAccessMode.denied,
  };
  int generation = 0;

  static McpSession _session(String id, String hostId) => McpSession(
    id: id,
    name: id,
    kind: 'ssh',
    hostId: hostId,
    state: 'connected',
    isAlive: () => true,
    focus: () {},
    close: () async {},
    input: (_) {},
  );

  late final workspace = McpWorkspace(
    scope: () => 'fixture',
    describe: () => const {},
    hosts: () => _hosts,
    sessions: () => [
      _session('pane-a', 'h-web'),
      _session('pane-b', 'h-log'),
      _session('pane-c', 'h-db'),
    ],
    connect: (_) async {},
    openConsole: () async {},
    ui: McpSemanticsUi.instance,
  );

  /// Runs a tool like a client would, pumping frames until it returns.
  Future<Map<String, Object?>> call(
    String name, [
    Map<String, dynamic> args = const {},
  ]) async {
    mcpTools.firstWhere((t) => t.name == name).validate(args);
    Map<String, Object?>? result;
    Object? error;
    var done = false;
    unawaited(
      McpToolRunner(
            workspace,
            access: (id) => id == null
                ? McpAccessMode.denied
                : id == mcpAppUiAccessId
                ? defaultAccess
                : hosts[id] ?? defaultAccess,
          )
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

  Future<List<Map>> rows([Map<String, dynamic> args = const {}]) async =>
      ((await call('ui_snapshot', args))['elements'] as List).cast<Map>();

  /// The ref of the element with [label] (and [role]) in a new snapshot.
  Future<String> ref(String label, {String? role}) async {
    final found = (await rows()).where(
      (row) => row['label'] == label && (role == null || row['role'] == role),
    );
    expect(found, hasLength(1), reason: label);
    return found.single['ref'] as String;
  }
}

Future<_Harness> _pump(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1000, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(McpSemanticsUi.instance.release);
  addTearDown(McpUiGuard.reset);
  McpUiRefs.clear();
  await tester.pumpWidget(
    const MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: _App()),
    ),
  );
  await tester.pumpAndSettle();
  return _Harness(tester, tester.state<_AppState>(find.byType(_App)));
}

/// A widget test that gives the UI tools' semantics back before the
/// harness checks that nothing still holds them.
void _uiTest(
  String description,
  Future<void> Function(WidgetTester tester) body, {
  bool semanticsEnabled = true,
}) => testWidgets(description, (tester) async {
  try {
    await body(tester);
  } finally {
    McpSemanticsUi.instance.release();
  }
}, semanticsEnabled: semanticsEnabled);

void main() {
  _uiTest('semantics are on only while the tools are in use', (
    tester,
  ) async {
    final h = await _pump(tester);
    expect(tester.binding.semanticsEnabled, isFalse);
    expect(McpSemanticsUi.instance.holdsSemantics, isFalse);
    await h.rows();
    expect(tester.binding.semanticsEnabled, isTrue);
    expect(McpSemanticsUi.instance.holdsSemantics, isTrue);
    // Given back after a while without calls.
    await tester.pump(McpSemanticsUi.idleRelease + const Duration(seconds: 1));
    expect(McpSemanticsUi.instance.holdsSemantics, isFalse);
    expect(tester.binding.semanticsEnabled, isFalse);
    // The harness itself keeps semantics off in this test.
  }, semanticsEnabled: false);

  _uiTest('a snapshot describes the elements and where they belong', (
    tester,
  ) async {
    final h = await _pump(tester);
    final result = await h.call('ui_snapshot');
    expect(result['window'], {'width': 1000, 'height': 800});
    final rows = (result['elements'] as List).cast<Map>();
    Map row(String label) => rows.singleWhere((r) => r['label'] == label);

    final settings = row('Settings');
    expect(settings['role'], 'button');
    expect(settings['actions'], contains('click'));
    expect(settings.containsKey('session_id'), isFalse);
    // Window pixels, as the user sees them.
    final rect = tester.getRect(find.widgetWithText(TextButton, 'Settings'));
    expect(settings['bounds'], [
      rect.left.round(),
      rect.top.round(),
      rect.width.round(),
      rect.height.round(),
    ]);

    // Panes: read-write, read-only, denied.
    expect(row('Run pane-a')['session_id'], 'pane-a');
    expect(row('Run pane-a')['actions'], contains('click'));
    expect(row('output of pane-a')['role'], 'text');
    expect(row('Run pane-b')['access'], 'read_only');
    expect(row('Run pane-b').containsKey('actions'), isFalse);
    final labels = rows.map((r) => r['label']).toSet();
    expect(labels, isNot(contains('Run pane-c')));
    expect(labels, isNot(contains('output of pane-c')));
    // Host cards follow their host.
    expect(row('Connect web')['host_id'], 'h-web');
    expect(labels, isNot(contains('Connect secret-db')));
    // The protected area does not exist.
    for (final hidden in [
      'AI default access',
      'Access menu',
      'More access',
      'Token',
      'Reset token',
      'Deny',
    ]) {
      expect(labels, isNot(contains(hidden)), reason: hidden);
    }
    expect(rows.where((r) => r['role'] == 'switch'), isEmpty);

    // Fields: text is shown, hidden text never.
    final field = row('Command');
    expect(field['role'], 'textbox');
    expect(field['actions'], containsAll(['click', 'set_text']));
    for (final secret in ['Password', 'Vault password']) {
      expect(row(secret)['obscured'], isTrue, reason: secret);
      expect(row(secret)['value'], '••••••', reason: secret);
    }
    expect('$result', isNot(contains('hunter2')));
    expect('$result', isNot(contains('correct horse')));
    // The show button of a PasswordField is not offered at all.
    expect(labels, isNot(contains('Show password')));

    // Lists only hold what is near the screen.
    expect(labels, contains('Row 0'));
    expect(labels, isNot(contains('Row 150')));

    final pane = await h.rows({'session_id': 'pane-a'});
    expect(pane.map((r) => r['label']), [
      'output of pane-a',
      'Run pane-a',
      'Command',
      'Ask in pane',
    ]);
  });

  _uiTest('click, type and submit', (tester) async {
    final h = await _pump(tester);
    final clicked = await h.call('ui_click', {'ref': await h.ref('Run pane-a')});
    expect(clicked['method'], 'pointer');
    expect(h.state.log, ['run pane-a']);

    final typed = await h.call('ui_set_text', {
      'ref': await h.ref('Command'),
      'text': 'uptime',
    });
    expect(typed['characters'], 6);
    expect(h.state.command.text, 'uptime');
    expect(h.state.submitted, isNull);

    await h.call('ui_set_text', {
      'ref': await h.ref('Command'),
      'text': 'df -h',
      'submit': true,
    });
    expect(h.state.submitted, 'df -h');
    expect((await h.rows({'role': 'textbox', 'query': 'df -h'})).single['label'], 'Command');

    // Into a field that hides its text: typed, never read back.
    final secret = await h.call('ui_set_text', {
      'ref': await h.ref('Password'),
      'text': 'new-secret',
      'snapshot': true,
    });
    expect(h.state.password.text, 'new-secret');
    expect(secret['secret'], isTrue);
    expect('$secret', isNot(contains('new-secret')));

    // Read-only and denied panes.
    expect(await h.code('ui_click', {'ref': await h.ref('Run pane-b')}), 'read_only');
    expect(h.state.log, ['run pane-a']);
  });

  _uiTest('a dialog is read and answered; Escape closes one', (
    tester,
  ) async {
    final h = await _pump(tester);
    await h.call('ui_click', {'ref': await h.ref('Open dialog')});
    var rows = await h.rows();
    var labels = rows.map((r) => r['label']).toList();
    expect(labels, containsAll(['Delete everything?', 'This cannot be undone.', 'Cancel', 'Delete']));
    expect(rows.any((r) => r['role'] == 'dialog'), isTrue);
    // What is under the dialog cannot be used meanwhile.
    expect(labels, isNot(contains('Settings')));

    await h.call('ui_click', {'ref': await h.ref('Delete')});
    expect(h.state.log, ['deleted']);
    expect(find.text('Delete everything?'), findsNothing);

    await h.call('ui_click', {'ref': await h.ref('Open dialog')});
    expect(find.text('Delete everything?'), findsOneWidget);
    final pressed = await h.call('ui_press_key', {'keys': ['escape']});
    expect(pressed['handled'], 1);
    expect(find.text('Delete everything?'), findsNothing);
    expect(h.state.log, ['deleted']);
  });

  _uiTest('a dialog of a pane belongs to that pane', (tester) async {
    final h = await _pump(tester);
    await h.call('ui_click', {'ref': await h.ref('Ask in pane')});
    expect(find.text('Close pane-a?'), findsOneWidget);
    expect(DialogFrames.hasOpenDialog('pane-a'), isTrue);
    expect(DialogFrames.hasOpenDialog('pane-b'), isFalse);

    final dialog = await h.rows({'session_id': 'pane-a'});
    expect(dialog.map((r) => r['label']), containsAll(['Close pane-a?', 'Keep', 'Close it']));
    expect(dialog.every((r) => r['session_id'] == 'pane-a'), isTrue);
    // The rest of the window stays usable, as for the user.
    expect((await h.rows()).map((r) => r['label']), contains('Settings'));

    // The machine becomes read-only: its dialog cannot be answered.
    final close = await h.ref('Close it');
    h.hosts['h-web'] = McpAccessMode.readOnly;
    expect(await h.code('ui_click', {'ref': close}), 'read_only');
    // Denied: the dialog does not exist.
    h.hosts['h-web'] = McpAccessMode.denied;
    expect((await h.rows()).map((r) => r['label']), isNot(contains('Close it')));
    expect(await h.code('ui_click', {'ref': close}), 'stale_ref');
    expect(h.state.log, isEmpty);

    h.hosts['h-web'] = McpAccessMode.readWrite;
    await h.call('ui_click', {'ref': await h.ref('Close it')});
    expect(h.state.log, ['closed pane-a']);
    expect(find.text('Close pane-a?'), findsNothing);
  });

  _uiTest('a ref does not outlive what it named', (tester) async {
    final h = await _pump(tester);
    final connect = await h.ref('Connect web');
    final settings = await h.ref('Settings');
    // The same button now stands for something else.
    h.state.rename('Delete web');
    await tester.pump();
    expect(await h.code('ui_click', {'ref': connect}), 'stale_ref');
    expect(h.state.log, isEmpty);
    await h.call('ui_click', {'ref': await h.ref('Delete web')});
    expect(h.state.log, ['Delete web']);

    // An element that did not change keeps its ref for a few snapshots…
    await h.call('ui_click', {'ref': settings});
    expect(h.state.log.last, 'settings');
    // …but not forever.
    for (var i = 0; i < McpSemanticsUi.keptGenerations; i++) {
      await h.rows();
    }
    expect(await h.code('ui_click', {'ref': settings}), 'stale_ref');
    expect(await h.code('ui_click', {'ref': 's1e999999'}), 'stale_ref');
    expect(await h.code('ui_click', {'ref': 'nonsense'}), 'stale_ref');
  });

  _uiTest('scrolling a list brings later rows', (tester) async {
    final h = await _pump(tester);
    final first = await h.ref('Row 1');
    final scrolled = await h.call('ui_scroll', {'ref': first, 'direction': 'down'});
    expect(scrolled['method'], 'accessibility');
    final labels = (await h.rows()).map((r) => r['label']).toSet();
    expect(labels, isNot(contains('Row 0')));
    await h.call('ui_scroll', {'ref': await h.ref(labels.firstWhere((l) => '$l'.startsWith('Row ')) as String), 'direction': 'up'});
    expect((await h.rows()).map((r) => r['label']), contains('Row 0'));
    await h.call('ui_click', {'ref': await h.ref('Row 2')});
    expect(h.state.log, ['row 2']);
  });

  _uiTest('gestures without an accessibility action use a pointer', (
    tester,
  ) async {
    final h = await _pump(tester);
    final target = await h.ref('Right-click me');
    final clicked = await h.call('ui_click', {'ref': target, 'gesture': 'right_click'});
    expect(clicked['method'], 'pointer');
    expect(h.state.log, ['context menu']);
    await h.call('ui_click', {
      'ref': await h.ref('Right-click me'),
      'gesture': 'double_click',
    });
    expect(h.state.log, ['context menu', 'double']);
  });

  _uiTest('the protected area cannot be reached by any route', (
    tester,
  ) async {
    final h = await _pump(tester);
    // The user opens a menu inside the protected area: its items float
    // above the page, yet stay out of reach.
    await tester.tap(find.byTooltip('Access menu'));
    await tester.pumpAndSettle();
    expect(find.text('Read & write'), findsOneWidget);
    var labels = (await h.rows()).map((r) => r['label']).toSet();
    expect(labels, isNot(contains('Read & write')));
    await tester.tapAt(const Offset(5, 795));
    await tester.pumpAndSettle();

    // A menu anchored in the protected area (an overlay child).
    await tester.tap(find.text('More access'));
    await tester.pumpAndSettle();
    expect(find.text('Grant from anchor'), findsOneWidget);
    labels = (await h.rows()).map((r) => r['label']).toSet();
    expect(labels, isNot(contains('Grant from anchor')));
    expect(labels, contains('Settings'));
    await tester.tapAt(const Offset(5, 795));
    await tester.pumpAndSettle();

    // A dropdown of the protected area (a route above the page).
    await tester.tap(find.text('Deny'));
    await tester.pumpAndSettle();
    expect(find.text('Allow all'), findsOneWidget);
    labels = (await h.rows()).map((r) => r['label']).toSet();
    expect(labels, isNot(contains('Allow all')));
    expect(labels, isNot(contains('Deny')));
    expect(await h.code('ui_press_key', {'keys': ['arrow_down', 'enter']}), 'ui_denied');
    await tester.tapAt(const Offset(5, 795));
    await tester.pumpAndSettle();

    // A confirmation dialog the protected area opens: nothing of it is
    // shown, and keys do not reach it although it has the focus.
    await tester.tap(find.text('Reset token'));
    await tester.pumpAndSettle();
    expect(find.text('Reset the token?'), findsOneWidget);
    final behind = await h.rows();
    expect(behind.map((r) => r['label']), isNot(contains('Reset now')));
    expect(behind.map((r) => r['label']), isNot(contains('Reset the token?')));
    expect(await h.code('ui_press_key', {'keys': ['enter']}), 'ui_denied');
    expect(await h.code('ui_press_key', {'keys': ['space']}), 'ui_denied');
    expect(h.state.log, isNot(contains('token reset')));
    expect(find.text('Reset the token?'), findsOneWidget);
    await tester.tap(find.text('Reset now'));
    await tester.pumpAndSettle();
    h.state.log.clear();

    // Keys go to the keyboard focus: not while it is in the protected area.
    h.state.protectedFocus.requestFocus();
    await tester.pump();
    expect(await h.code('ui_press_key', {'keys': ['space']}), 'ui_denied');
    expect(await h.code('ui_press_key', {'keys': ['tab']}), 'ui_denied');

    // No ref ever named the switch; a guessed one is like any unknown ref.
    expect(h.state.allowEverything, isFalse);
    for (var node = 0; node < 400; node++) {
      final code = await h.code('ui_click', {'ref': 's${h.generation}e$node'});
      if (code != 'ok') expect(code, isIn(['stale_ref', 'read_only', 'ui_action_unavailable']));
    }
    expect(h.state.allowEverything, isFalse);
    expect(h.state.log, isNot(contains('granted')));
    expect(h.state.log, isNot(contains('anchored grant')));
    expect(h.state.log, isNot(contains('connect db')));
  });

  _uiTest('a field stays masked after the user shows its text', (
    tester,
  ) async {
    final h = await _pump(tester);
    Future<Map> field(String label) async =>
        (await h.rows({'role': 'textbox'})).singleWhere((r) => r['label'] == label);
    expect((await field('Password'))['obscured'], isTrue);

    // The user presses the eye buttons.
    await tester.tap(find.byTooltip('Show it'));
    await tester.tap(find.byKey(passwordRevealKey('vault_password')));
    await tester.pump();
    expect(h.state.revealed, isTrue);
    final snapshot = await h.call('ui_snapshot');
    expect('$snapshot', isNot(contains('hunter2')));
    expect('$snapshot', isNot(contains('correct horse')));
    expect((await field('Password'))['value'], '••••••');
    expect((await field('Vault password'))['value'], '••••••');
    expect(await h.rows({'query': 'hunter2'}), isEmpty);

    // An AI client's own click never shows a PasswordField's text.
    await tester.tap(find.byKey(passwordRevealKey('vault_password')));
    await tester.pump();
    final reveal = tester.widget<IconButton>(
      find.byKey(passwordRevealKey('vault_password')),
    );
    McpUiGuard.run(() => reveal.onPressed!());
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('vault_password'))).obscureText,
      isTrue,
    );
  });

  _uiTest('default access gates the window outside panes', (tester) async {
    final h = await _pump(tester);
    h.defaultAccess = McpAccessMode.readOnly;
    final settings = await h.ref('Settings');
    expect(await h.code('ui_click', {'ref': settings}), 'ui_denied');
    expect(await h.code('ui_press_key', {'keys': ['escape']}), 'ui_denied');
    // A pane of a read-write machine still works.
    await h.call('ui_click', {'ref': await h.ref('Run pane-a')});
    expect(h.state.log, ['run pane-a']);

    h.defaultAccess = McpAccessMode.denied;
    final labels = (await h.rows()).map((r) => r['label']).toSet();
    expect(labels, containsAll(['Run pane-a', 'Run pane-b', 'Connect web']));
    expect(labels, isNot(contains('Settings')));
    expect(labels, isNot(contains('Row 0')));
    expect(await h.code('ui_click', {'ref': settings}), 'stale_ref');
  });

  _uiTest('keys follow the pane that has the focus', (tester) async {
    final h = await _pump(tester);
    final keys = <LogicalKeyboardKey>[];
    final paneFocus = FocusNode();
    addTearDown(paneFocus.dispose);
    // A focusable thing inside the read-only pane's scope.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: McpUiScope.frame(
            'pane-b',
            child: Focus(
              focusNode: paneFocus,
              onKeyEvent: (_, event) {
                if (event is KeyDownEvent) keys.add(event.logicalKey);
                return KeyEventResult.handled;
              },
              child: const Text('terminal of pane-b'),
            ),
          ),
        ),
      ),
    );
    paneFocus.requestFocus();
    await tester.pump();
    expect(await h.code('ui_press_key', {'keys': ['ctrl+c']}), 'read_only');
    expect(keys, isEmpty);

    h.hosts['h-log'] = McpAccessMode.readWrite;
    final pressed = await h.call('ui_press_key', {
      'keys': ['ctrl+c', 'f5', 'arrow_up'],
    });
    expect(pressed['handled'], 3);
    expect(keys, [
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.keyC,
      LogicalKeyboardKey.f5,
      LogicalKeyboardKey.arrowUp,
    ]);
    expect(HardwareKeyboard.instance.logicalKeysPressed, isEmpty);
    expect(await h.code('ui_press_key', {'keys': ['hyper+q']}), 'invalid_arguments');
  });
}
