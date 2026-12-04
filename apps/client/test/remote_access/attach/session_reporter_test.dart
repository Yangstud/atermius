// SessionReporter (design §7.4, protocol §8): which tabs are reported, how,
// and the sealed node label.
import 'dart:typed_data';

import 'package:aterm_client/remote_access/attach/session_reporter.dart';
import 'package:aterm_client/remote_access/attach/terminal_attach_handler.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/crypto/session_label.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support/attach_fakes.dart';

class _Host extends ChangeNotifier implements RemoteSessionReporterHost {
  _Host(this.sodium);

  @override
  final Sodium sodium;
  @override
  bool reporting = true;
  @override
  String? deviceId = 'dev-a';
  @override
  Uint8List? labelKey = Uint8List.fromList(List.generate(32, (i) => i));
  @override
  List<RemoteReportedTab> tabs = [];

  void changed() => notifyListeners();
}

RemoteReportedTab _tab(
  String id, {
  RemoteSessionProtocol protocol = RemoteSessionProtocol.ssh,
  RemoteSessionKind kind = RemoteSessionKind.host,
  RemoteSessionState state = RemoteSessionState.connected,
  String label = 'web-1',
  bool serverSync = false,
  bool moved = false,
  bool remoteView = false,
  bool ownsTransport = true,
  Object? desktop,
}) => RemoteReportedTab(
  sessionId: id,
  protocol: protocol,
  kind: kind,
  state: state,
  label: label,
  serverSync: serverSync,
  moved: moved,
  remoteView: remoteView,
  ownsTransport: ownsTransport,
  desktopSession: desktop,
  vaultId: 'vault-1',
  hostId: 'host-$id',
);

void main() {
  late SodiumSumo sodium;
  late _Host host;
  late SessionReporter reporter;
  late FakeAttachHost attachHost;
  late RemoteTerminalAttachments attachments;

  setUpAll(() async {
    sodium = await SodiumSumoInit.init();
  });

  setUp(() {
    host = _Host(sodium);
    attachHost = FakeAttachHost();
    attachments = RemoteTerminalAttachments(host: attachHost);
    reporter = SessionReporter(host, attachments: [attachments]);
  });

  tearDown(() {
    reporter.dispose();
    attachments.dispose();
  });

  RemoteSessionInfo session(String id) =>
      reporter.sessions.firstWhere((s) => s.sessionId == id);

  test('reports only sessions whose transport this process owns', () {
    host.tabs = [
      _tab('ssh'),
      _tab('moved', moved: true),
      _tab('view', remoteView: true),
    ];
    expect(reporter.sessions.map((s) => s.sessionId), ['ssh']);
  });

  test('nothing outside an account workspace with Session Sync on', () {
    host.tabs = [_tab('ssh')];
    host.reporting = false;
    expect(reporter.sessions, isEmpty);
  });

  test('Server Sync is via server and never attachable', () {
    host.tabs = [_tab('cloud', serverSync: true)];
    final entry = session('cloud');
    expect(entry.via, RemoteSessionVia.server);
    expect(entry.attachable, isFalse);
  });

  test('attachable only when connected over an owned transport', () {
    host.tabs = [
      _tab('a'),
      _tab('b', state: RemoteSessionState.reconnecting),
      _tab('c', ownsTransport: false),
    ];
    expect(session('a').attachable, isTrue);
    expect(session('b').attachable, isFalse);
    expect(session('b').state, RemoteSessionState.reconnecting);
    expect(session('c').attachable, isFalse);
  });

  test('desktops are attachable only through desktopAttachable', () {
    final engine = Object(), gateway = Object();
    host.tabs = [
      _tab('rdp', protocol: RemoteSessionProtocol.rdp, desktop: engine),
      _tab('vnc', protocol: RemoteSessionProtocol.vnc, desktop: gateway),
    ];
    expect(session('rdp').attachable, isFalse);
    reporter.desktopAttachable = (desktop) => identical(desktop, engine);
    expect(session('rdp').attachable, isTrue);
    expect(session('vnc').attachable, isFalse);
  });

  test('host ids only for Host sessions; via from the C3 hook', () {
    host.tabs = [
      _tab('h'),
      _tab('q', kind: RemoteSessionKind.quick),
      _tab(
        'c',
        kind: RemoteSessionKind.console,
        protocol: RemoteSessionProtocol.console,
      ),
    ];
    expect(session('h').hostId, 'host-h');
    expect(session('h').vaultId, 'vault-1');
    expect(session('q').hostId, isNull);
    expect(session('c').vaultId, isNull);
    reporter.viaOf = (id) => id == 'q' ? RemoteSessionVia.device : null;
    expect(session('q').via, RemoteSessionVia.device);
    expect(session('h').via, RemoteSessionVia.local);
  });

  test('the label is sealed for the account and stable while it stays the '
      'same', () {
    host.tabs = [_tab('s1', label: 'root@10.0.0.7:22')];
    final first = session('s1').labelCt!;
    expect(first, isNot(contains('10.0.0.7')));
    expect(
      RemoteSessionLabel.open(
        sodium,
        labelKey: host.labelKey!,
        deviceId: 'dev-a',
        sessionId: 's1',
        labelCt: first,
      ),
      'root@10.0.0.7:22',
    );
    expect(session('s1').labelCt, first);
    // Bound to the session id: another session cannot reuse it.
    expect(
      RemoteSessionLabel.open(
        sodium,
        labelKey: host.labelKey!,
        deviceId: 'dev-a',
        sessionId: 's2',
        labelCt: first,
      ),
      isNull,
    );
    host.tabs = [_tab('s1', label: 'renamed')];
    expect(session('s1').labelCt, isNot(first));
    host.labelKey = null;
    expect(session('s1').labelCt, isNull);
  });

  test(
    'viewers, controller and spawned_by come from the attachments',
    () async {
      attachHost.add(FakeSession('s1'));
      host.tabs = [_tab('s1')];
      final handler = TerminalAttachHandler(attachments);
      await loopOpen(handler, {
        'kind': RemoteChannelKind.attachTerminal,
        'session_id': 's1',
        'mode': 'control',
        'window': 262144,
      });
      await loopOpen(handler, {
        'kind': RemoteChannelKind.attachTerminal,
        'session_id': 's1',
        'mode': 'view',
        'window': 262144,
      }, requester: 'dev-c');
      attachments.registerSpawned('s1', 'dev-b');
      final entry = session('s1');
      expect(entry.viewers, 2);
      expect(entry.remoteController, isTrue);
      expect(entry.spawnedBy, 'dev-b');
      expect(entry.toJson().keys, containsAll(['label_ct', 'spawned_by']));
    },
  );

  test('notifies only when the reported sessions change', () {
    var notified = 0;
    reporter.addListener(() => notified++);
    host.tabs = [_tab('s1')];
    host.changed();
    expect(notified, 1);
    host.changed();
    host.changed();
    expect(notified, 1);
    host.tabs = [_tab('s1', state: RemoteSessionState.disconnected)];
    reporter.markChanged();
    expect(notified, 2);
    host.reporting = false;
    host.changed();
    expect(notified, 3);
  });

  test('started_at is when the session was first seen', () {
    host.tabs = [_tab('s1')];
    final started = session('s1').startedAt;
    expect(session('s1').startedAt, started);
  });
}
