// Authorization of the MCP ui_* tools: what an AI client may see and do in
// the interface follows the per-machine policy (session panes, host cards,
// tabs) and the default access (everything else); protected areas and
// secrets are never reachable. The interface itself is a fake here; the
// real one is covered by mcp_ui_semantics_test.dart.
import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/mcp/mcp_access_policy.dart';
import 'package:aterm_client/mcp/mcp_call_summary.dart';
import 'package:aterm_client/mcp/mcp_tools.dart';
import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/mcp/mcp_workspace.dart';
import 'package:flutter_test/flutter_test.dart';

McpUiElement _el(
  int node,
  String role,
  String label, {
  List<McpUiTag> tags = const [],
  Set<String> actions = const {'click'},
  String value = '',
  bool textField = false,
  bool obscured = false,
  bool? enabled,
}) => McpUiElement(
  node: node,
  role: role,
  label: label,
  value: value,
  tags: tags,
  depth: 0,
  x: 10.0 * node,
  y: 20,
  width: 80,
  height: 30,
  actions: textField ? {...actions, 'set_text'} : actions,
  textField: textField,
  obscured: obscured,
  enabled: enabled,
  fingerprint: '$role:$label',
);

class _FakeUi implements McpUiDriver {
  _FakeUi(this.elements);

  List<McpUiElement> elements;
  int generation = 0;
  final log = <String>[];

  /// What a pointer or the keyboard focus would really reach.
  List<McpUiTag> reached = const [];

  @override
  Future<McpUiTree> snapshot(McpCallContext context) async => McpUiTree(
    generation: ++generation,
    width: 800,
    height: 600,
    elements: elements,
  );

  @override
  Future<McpUiElement> resolve(
    McpCallContext context, {
    required int generation,
    required int node,
  }) async {
    final element = generation == this.generation
        ? elements.where((e) => e.node == node).firstOrNull
        : null;
    return element ?? (throw mcpUiStaleRef);
  }

  @override
  Future<String> click(
    McpCallContext context,
    McpUiElement element,
    McpUiGesture gesture, {
    required McpUiAuthorize authorize,
  }) async {
    if (gesture != McpUiGesture.click) authorize(reached);
    log.add('${gesture.name} ${element.label}');
    return gesture == McpUiGesture.click ? 'accessibility' : 'pointer';
  }

  @override
  Future<void> setText(
    McpCallContext context,
    McpUiElement element,
    String text, {
    required bool submit,
    required McpUiAuthorize authorize,
  }) async => log.add('type ${element.label}=$text${submit ? ' ⏎' : ''}');

  @override
  Future<String> scroll(
    McpCallContext context,
    McpUiElement element,
    McpUiScroll direction, {
    required McpUiAuthorize authorize,
  }) async {
    log.add('scroll ${direction.name} ${element.label}');
    return 'accessibility';
  }

  @override
  Future<int> pressKeys(
    McpCallContext context,
    List<String> chords, {
    McpUiElement? element,
    required McpUiAuthorize authorize,
  }) async {
    authorize(element?.tags ?? reached);
    log.add('keys ${chords.join(' ')}');
    return chords.length;
  }

  @override
  Future<void> settle(McpCallContext context) async {}
}

const _web = HostRecord(id: 'h-web', name: 'web-1', address: 'web1.example');
const _db = HostRecord(id: 'h-db', name: 'secret-db', address: '10.9.8.7');
const _log = HostRecord(id: 'h-log', name: 'logs', address: 'logs.example');

class _Fixture {
  _Fixture() {
    McpUiRefs.clear();
  }

  var defaultAccess = McpAccessMode.readWrite;
  var hosts = <String, McpAccessMode>{
    'h-web': McpAccessMode.readWrite,
    'h-db': McpAccessMode.denied,
    'h-log': McpAccessMode.readOnly,
  };

  late final ui = _FakeUi([
    // The application's own interface.
    _el(1, 'button', 'Settings'),
    _el(2, 'text', 'Hosts', actions: const {}),
    // Host cards.
    _el(10, 'button', 'web-1', tags: const [McpUiTag.host('h-web')]),
    _el(11, 'button', 'secret-db', tags: const [McpUiTag.host('h-db')]),
    _el(12, 'button', 'logs', tags: const [McpUiTag.host('h-log')]),
    // Tabs and panes of three sessions.
    _el(20, 'tab', 'web-1 tab', tags: const [McpUiTag.frame('s-web')]),
    _el(21, 'button', 'Reconnect', tags: const [McpUiTag.frame('s-web')]),
    _el(22, 'tab', 'tab 2', tags: const [McpUiTag.frame('s-db')]),
    _el(23, 'button', 'Reconnect', tags: const [McpUiTag.frame('s-db')]),
    _el(24, 'button', 'Reconnect', tags: const [McpUiTag.frame('s-log')]),
    // A dialog in the web pane that lists hosts (a jump host picker).
    _el(
      30,
      'button',
      'secret-db',
      tags: const [McpUiTag.frame('s-web'), McpUiTag.host('h-db')],
    ),
    // A file manager pane of the read-only host and an unknown frame.
    _el(40, 'button', 'Delete file', tags: const [McpUiTag.frame('files-log')]),
    _el(41, 'button', 'Mystery', tags: const [McpUiTag.frame('nobody')]),
    // The Home area's own frame belongs to no machine.
    _el(42, 'button', 'Add host', tags: const [McpUiTag.frame('home:hosts')]),
    // The AI / MCP settings.
    _el(50, 'switch', 'Default access: Read & write', tags: const [
      McpUiTag.protected(),
    ]),
    // Fields.
    _el(60, 'textbox', 'Username', value: 'deploy', textField: true),
    _el(61, 'textbox', 'Password', textField: true, obscured: true),
    _el(
      62,
      'textbox',
      'Passphrase',
      value: 'revealed-by-the-user',
      textField: true,
      tags: const [McpUiTag.secret()],
    ),
    _el(63, 'button', 'Show password', tags: const [McpUiTag.secret()]),
    // Unmarked places that name machines.
    _el(70, 'button', 'Connect to secret-db'),
    _el(71, 'text', 'Last seen 10.9.8.7 yesterday', actions: const {}),
    _el(72, 'button', 'Open logs'),
    _el(73, 'button', 'Catalogs'),
    _el(74, 'button', 'Disabled thing', enabled: false),
  ]);

  McpSession _session(String id, String? hostId, {String kind = 'ssh'}) =>
      McpSession(
        id: id,
        name: id,
        kind: kind,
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
    hosts: () => const [_web, _db, _log],
    sessions: () => [
      _session('s-web', 'h-web'),
      _session('s-db', 'h-db'),
      _session('s-log', 'h-log'),
    ],
    connect: (_) async {},
    openConsole: () async {},
    ui: ui,
    uiFrame: (id) =>
        id == 'files-log' ? 'h-log' : mcpDefaultUiFrame(id),
  );

  McpAccessMode access(String? id) => id == null
      ? McpAccessMode.denied
      : id == mcpAppUiAccessId
      ? defaultAccess
      : hosts[id] ?? defaultAccess;

  Future<Map<String, Object?>> call(
    String name, [
    Map<String, dynamic> args = const {},
  ]) {
    mcpTools.firstWhere((t) => t.name == name).validate(args);
    return McpToolRunner(
      workspace,
      access: access,
    ).call(name, args, McpCallContext(() {}));
  }

  Future<Map<String, Map>> snapshot([
    Map<String, dynamic> args = const {},
  ]) async {
    final result = await call('ui_snapshot', args);
    return {
      for (final row in (result['elements'] as List).cast<Map>())
        '${row['role']} ${row['label']}'
                '${row['session_id'] == null ? '' : ' @${row['session_id']}'}':
            row,
    };
  }

  /// The ref of node [node] in the latest snapshot.
  String ref(int node) => 's${ui.generation}e$node';
}

Future<McpToolException?> _error(Future<Object?> call) async {
  try {
    await call;
  } on McpToolException catch (error) {
    return error;
  }
  return null;
}

void main() {
  test('a snapshot shows what the policy allows and nothing else', () async {
    final f = _Fixture();
    final result = await f.call('ui_snapshot');
    expect(result['app_ui_access'], 'read_write');
    expect(result['window'], {'width': 800, 'height': 600});
    final rows = await f.snapshot();
    final labels = rows.values.map((r) => r['label']).toSet();

    // The denied machine: its card, tab, pane, picker row and every
    // unmarked element that names it or its address.
    expect(labels, isNot(contains('secret-db')));
    expect(labels, isNot(contains('tab 2')));
    expect(labels, isNot(contains('Connect to secret-db')));
    expect(labels, isNot(contains('Last seen 10.9.8.7 yesterday')));
    expect(rows.keys, isNot(contains('button Reconnect @s-db')));
    // A frame nobody can attribute, the protected settings, a show button.
    expect(labels, isNot(contains('Mystery')));
    expect(labels, isNot(contains('Default access: Read & write')));
    expect(labels, isNot(contains('Show password')));
    final all = result.toString();
    expect(all, isNot(contains('s-db')));
    expect(all, isNot(contains('h-db')));

    // Everything else, with where it belongs.
    expect(rows['button Settings']!['actions'], ['click']);
    expect(rows['button web-1']!['host_id'], 'h-web');
    expect(rows['button Reconnect @s-web']!['session_id'], 's-web');
    expect(rows['button Add host']!.containsKey('session_id'), isFalse);
    expect(rows['button Catalogs']!['actions'], ['click']);

    // The read-only machine is visible but offers nothing to do.
    for (final key in [
      'button logs',
      'button Reconnect @s-log',
      'button Delete file',
      'button Open logs',
    ]) {
      expect(rows[key]!['access'], 'read_only', reason: key);
      expect(rows[key]!.containsKey('actions'), isFalse, reason: key);
    }

    // Fields that hide their text never show it.
    expect(rows['textbox Username']!['value'], 'deploy');
    for (final key in ['textbox Password', 'textbox Passphrase']) {
      expect(rows[key]!['obscured'], isTrue);
      expect(rows[key]!['value'], '••••••');
    }
    expect(all, isNot(contains('revealed-by-the-user')));
    expect(rows['button Disabled thing']!['enabled'], isFalse);
  });

  test('filters, paging and the pane of one session', () async {
    final f = _Fixture();
    final pane = await f.snapshot({'session_id': 's-web'});
    expect(pane.keys, ['tab web-1 tab @s-web', 'button Reconnect @s-web']);

    expect(
      (await f.snapshot({'query': 'RECONNECT'})).keys,
      ['button Reconnect @s-web', 'button Reconnect @s-log'],
    );
    expect(
      (await f.snapshot({'role': 'textbox'})).length,
      3,
    );
    // A query never matches what a field hides.
    expect(await f.snapshot({'query': 'revealed'}), isEmpty);
    final texts = await f.snapshot({'interactive_only': true});
    expect(texts.keys, isNot(contains('text Hosts')));

    final first = await f.call('ui_snapshot', {'limit': 2});
    expect((first['elements'] as List).length, 2);
    expect(first['next_offset'], 2);
    final rest = await f.call('ui_snapshot', {'offset': 2, 'limit': 300});
    expect(
      (rest['elements'] as List).length,
      (first['total'] as int) - 2,
    );
    expect(rest.containsKey('next_offset'), isFalse);

    // A pane the caller may not see does not exist.
    expect(
      (await _error(f.call('ui_snapshot', {'session_id': 's-db'})))!.code,
      'session_unavailable',
    );
    final missing = await f.call('ui_snapshot', {
      'query': 'no such thing',
      'wait_seconds': 1,
    });
    expect(missing['timed_out'], isTrue);
    expect(missing['elements'], isEmpty);
  });

  test('acting follows the machine of the pane, card or tab', () async {
    final f = _Fixture();
    await f.snapshot();

    final clicked = await f.call('ui_click', {'ref': f.ref(21)});
    expect(clicked['clicked'], isTrue);
    expect(clicked['method'], 'accessibility');
    expect(clicked['element'], {'role': 'button', 'label': 'Reconnect'});
    await f.call('ui_click', {'ref': f.ref(10)});
    await f.call('ui_click', {'ref': f.ref(20), 'gesture': 'right_click'});
    expect(f.ui.log, ['click Reconnect', 'click web-1', 'rightClick web-1 tab']);
    f.ui.log.clear();

    // Read-only: in its pane, on its card, in its file manager, and where
    // an unmarked element names it.
    for (final node in [24, 12, 40, 72]) {
      expect(
        (await _error(f.call('ui_click', {'ref': f.ref(node)})))!.code,
        'read_only',
        reason: '$node',
      );
    }
    // Denied, unattributable, protected and the show button: no such ref,
    // exactly like one that was never issued.
    for (final node in [11, 22, 23, 30, 41, 50, 63, 70, 999]) {
      for (final tool in ['ui_click', 'ui_scroll', 'ui_press_key']) {
        final error = await _error(
          f.call(tool, {
            'ref': f.ref(node),
            if (tool == 'ui_scroll') 'direction': 'down',
            if (tool == 'ui_press_key') 'keys': ['enter'],
          }),
        );
        expect(error!.code, 'stale_ref', reason: '$tool $node');
      }
    }
    expect(
      (await _error(
        f.call('ui_set_text', {'ref': f.ref(50), 'text': 'x'}),
      ))!.code,
      'stale_ref',
    );
    expect(f.ui.log, isEmpty);

    expect(
      (await _error(f.call('ui_click', {'ref': f.ref(74)})))!.code,
      'ui_action_unavailable',
    );
    expect(
      (await _error(
        f.call('ui_set_text', {'ref': f.ref(1), 'text': 'x'}),
      ))!.code,
      'ui_action_unavailable',
    );
    expect((await _error(f.call('ui_click', {'ref': 'bogus'})))!.code, 'stale_ref');
    // A ref of an earlier snapshot.
    final old = f.ref(1);
    await f.snapshot();
    expect((await _error(f.call('ui_click', {'ref': old})))!.code, 'stale_ref');
  });

  test('the interface outside panes follows the default access', () async {
    final f = _Fixture()..defaultAccess = McpAccessMode.readOnly;
    var rows = await f.snapshot();
    expect((await f.call('ui_snapshot'))['app_ui_access'], 'read_only');
    expect(rows['button Settings']!['access'], 'read_only');
    expect(rows['button Add host']!['access'], 'read_only');
    // Machines with their own setting keep it.
    expect(rows['button Reconnect @s-web']!['actions'], ['click']);
    await f.call('ui_click', {'ref': f.ref(21)});

    final refused = await _error(f.call('ui_click', {'ref': f.ref(1)}));
    expect(refused!.code, 'ui_denied');
    expect(refused.message, contains('Settings › AI / MCP'));
    expect(refused.message, contains('Read & write'));
    expect(refused.message, contains('Only the user'));
    expect(
      (await _error(
        f.call('ui_set_text', {'ref': f.ref(60), 'text': 'root'}),
      ))!.code,
      'ui_denied',
    );
    // Keys go where the focus is: outside every pane here.
    expect(
      (await _error(f.call('ui_press_key', {'keys': ['escape']})))!.code,
      'ui_denied',
    );
    expect(f.ui.log, ['click Reconnect']);

    f.defaultAccess = McpAccessMode.denied;
    rows = await f.snapshot();
    expect(rows.keys, [
      'button web-1',
      'button logs',
      'tab web-1 tab @s-web',
      'button Reconnect @s-web',
      'button Reconnect @s-log',
      'button Delete file',
    ]);
    expect((await f.call('ui_snapshot'))['app_ui_access'], 'denied');
    expect((await _error(f.call('ui_click', {'ref': f.ref(1)})))!.code, 'stale_ref');

    // Nothing at all to show: say what the user has to change.
    f.hosts = {
      'h-web': McpAccessMode.denied,
      'h-db': McpAccessMode.denied,
      'h-log': McpAccessMode.denied,
    };
    final denied = await _error(f.call('ui_snapshot'));
    expect(denied!.code, 'ui_denied');
    expect(denied.message, contains('Settings › AI / MCP'));
  });

  test('a pointer or key that would land elsewhere is refused', () async {
    final f = _Fixture();
    await f.snapshot();
    // A right-click is a real pointer: what is under it counts.
    f.ui.reached = const [McpUiTag.protected()];
    expect(
      (await _error(
        f.call('ui_click', {'ref': f.ref(1), 'gesture': 'right_click'}),
      ))!.code,
      'ui_obscured',
    );
    f.ui.reached = const [McpUiTag.frame('s-db')];
    expect(
      (await _error(
        f.call('ui_click', {'ref': f.ref(1), 'gesture': 'right_click'}),
      ))!.code,
      'ui_obscured',
    );
    f.ui.reached = const [McpUiTag.frame('s-log')];
    expect(
      (await _error(
        f.call('ui_click', {'ref': f.ref(1), 'gesture': 'right_click'}),
      ))!.code,
      'read_only',
    );

    // The keyboard focus inside the AI / MCP settings, a denied pane, a
    // read-only pane.
    for (final (tags, code) in [
      (const [McpUiTag.protected()], 'ui_denied'),
      (const [McpUiTag.frame('s-db')], 'ui_denied'),
      (const [McpUiTag.frame('s-log')], 'read_only'),
    ]) {
      f.ui.reached = tags;
      expect(
        (await _error(f.call('ui_press_key', {'keys': ['space']})))!.code,
        code,
        reason: '$tags',
      );
    }
    expect(f.ui.log, isEmpty);
    f.ui.reached = const [McpUiTag.frame('s-web')];
    final pressed = await f.call('ui_press_key', {'keys': ['ctrl+w', 'escape']});
    expect(pressed['handled'], 2);
    expect(f.ui.log, ['keys ctrl+w escape']);
  });

  test('typed secrets are never echoed', () async {
    final f = _Fixture();
    await f.snapshot();

    final plain = {'ref': f.ref(60), 'text': 'alice', 'submit': true};
    expect(
      summarizeArguments('ui_set_text', plain),
      'type "alice" into "Username" + Enter',
    );
    final typed = await f.call('ui_set_text', plain);
    expect(typed['characters'], 5);
    expect(typed['submitted'], isTrue);
    expect(typed.containsKey('secret'), isFalse);

    for (final node in [61, 62]) {
      final args = {'ref': f.ref(node), 'text': 'hunter2!'};
      final summary = summarizeArguments('ui_set_text', args);
      expect(summary, startsWith('type 8 hidden characters into '));
      expect(summary, isNot(contains('hunter2')));
      final result = await f.call('ui_set_text', args);
      expect(result['secret'], isTrue);
      expect(result.toString(), isNot(contains('hunter2')));
      expect(summarizeResult('ui_set_text', result), 'typed');
    }
    // A ref the client was never shown: nothing is known about the field.
    expect(
      summarizeArguments('ui_set_text', {'ref': 's9e9', 'text': 'hunter2!'}),
      'type 8 hidden characters into s9e9',
    );
    expect(f.ui.log, [
      'type Username=alice ⏎',
      'type Password=hunter2!',
      'type Passphrase=hunter2!',
    ]);
  });

  test('summaries name the element, not the ref', () async {
    final f = _Fixture();
    await f.snapshot();
    expect(summarizeArguments('ui_click', {'ref': f.ref(1)}), 'click "Settings"');
    expect(
      summarizeArguments('ui_click', {
        'ref': f.ref(20),
        'gesture': 'right_click',
      }),
      'right-click "web-1 tab"',
    );
    expect(
      summarizeArguments('ui_scroll', {'ref': f.ref(2), 'direction': 'down'}),
      'scroll down in "Hosts"',
    );
    expect(
      summarizeArguments('ui_press_key', {
        'keys': ['ctrl+shift+t', 'escape'],
      }),
      'press ctrl+shift+t, escape',
    );
    // What the client was not shown has no name here either.
    expect(summarizeArguments('ui_click', {'ref': f.ref(50)}), 'click ${f.ref(50)}');
    expect(
      summarizeResult('ui_snapshot', await f.call('ui_snapshot', {'limit': 3})),
      startsWith('3 of '),
    );
    expect(
      summarizeResult('ui_click', await f.call('ui_click', {'ref': f.ref(1)})),
      'clicked',
    );
  });

  test('without an interface the tools say so', () async {
    final workspace = McpWorkspace(
      scope: () => 'fixture',
      describe: () => const {},
      hosts: () => const [],
      sessions: () => const [],
      connect: (_) async {},
      openConsole: () async {},
    );
    final error = await _error(
      McpToolRunner(
        workspace,
        access: (_) => McpAccessMode.readWrite,
      ).call('ui_snapshot', const {}, McpCallContext(() {})),
    );
    expect(error!.code, 'ui_unavailable');
  });

  test('the default access is what the policy says, never an override', () {
    final policy = McpAccessPolicy(
      defaultAccess: McpAccessMode.readOnly,
      overrides: const {'h1': McpAccessMode.readWrite},
    );
    expect(policy.effective(mcpAppUiAccessId), McpAccessMode.readOnly);
    expect(
      policy.withDefault(McpAccessMode.readWrite).effective(mcpAppUiAccessId),
      McpAccessMode.readWrite,
    );
    expect(McpAccessPolicy.closed.effective(mcpAppUiAccessId), McpAccessMode.denied);
    expect(
      () => policy.withHost(mcpAppUiAccessId, McpAccessMode.readWrite),
      throwsArgumentError,
    );
    // A stored override for the reserved identity is never honoured.
    final forged = McpAccessPolicy(
      defaultAccess: McpAccessMode.denied,
      overrides: const {mcpAppUiAccessId: McpAccessMode.readWrite},
    );
    expect(forged.effective(mcpAppUiAccessId), McpAccessMode.denied);
  });

  test('marks survive the trip through a semantics identifier', () {
    const tags = [
      McpUiTag.frame('tab;1=a b'),
      McpUiTag.host('h/ö'),
      McpUiTag.secret(),
    ];
    expect(McpUiTag.decode(McpUiTag.encode(tags)), tags);
    expect(McpUiTag.decode('ssh-host-1'), isNull);
    // One of ours that cannot be read is protected, never ignored.
    expect(McpUiTag.decode('${McpUiTag.prefix}weird=1'), const [
      McpUiTag.protected(),
    ]);
  });
}
