import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/l10n/l10n.dart';
import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/host_editor_panel.dart';
import 'package:aterm_client/ui/record_version_compare.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> host({
  String address = 'a.example',
  String password = 'pw-one',
  Object? group = 'g1',
  List<Object?> forwards = const [],
  Map<String, Object?>? manifest,
}) => {
  'id': 'h1',
  'type': 'host',
  'name': 'Box',
  'address': address,
  'port': 22,
  'protocol': 'ssh',
  'username': 'root',
  'auth_kind': 'password',
  'login': {'kind': 'password', 'password': password},
  'group_id': group,
  'credential_id': null,
  'jump_host_id': null,
  'color': 0,
  'tags': const ['prod'],
  'port_forward_profiles': forwards,
  'is_favorite': false,
  '_manifest': ?manifest,
};

void main() {
  late AppLocalizations l10n;
  setUpAll(() async {
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });

  String? names(String kind, String id) => switch ('$kind:$id') {
    'group:g1' => 'Office',
    'group:g2' => 'Lab',
    _ => null,
  };

  test('rows show both values, resolve references and hide secrets', () {
    final rows = recordVersionCompareRows(
      l10n: l10n,
      current: host(address: 'new.example', password: 'pw-new', group: 'g2'),
      version: host(
        group: 'gone',
        forwards: [
          {
            'id': 'f',
            'name': 'web',
            'type': 'local',
            'bind_address': '127.0.0.1',
            'bind_port': 8080,
            'destination_address': 'intranet',
            'destination_port': 80,
          },
        ],
        manifest: {
          'host_os_v1': {'display_name': 'Debian 13'},
        },
      ),
      referenceName: names,
    );
    final byField = {for (final row in rows) row.field: row};
    expect(byField['address']!.current, 'new.example');
    expect(byField['address']!.version, 'a.example');
    expect(byField['address']!.changed, isTrue);
    expect(byField['group_id']!.current, 'Lab');
    expect(byField['group_id']!.version, '(no longer exists)');
    expect(byField['login']!.changed, isTrue);
    expect(byField['login']!.version, contains('Differs (hidden)'));
    expect(byField['port_forward_profiles']!.version, 'web: L 127.0.0.1:8080 → intranet:80');
    expect(byField['port_forward_profiles']!.current, '—');
    expect(byField['_manifest.host_os_v1']!.version, 'Debian 13');
    expect(byField['name']!.changed, isFalse);
    expect(byField['tags']!.current, 'prod');
    for (final row in rows) {
      expect('${row.current} ${row.version}', isNot(contains('pw-')));
    }
    // Editor order: name, address, port … before the manifest entries.
    expect(rows.first.field, 'name');
    expect(rows.last.field, '_manifest.host_os_v1');
  });

  test('a secret inside settings maps stays hidden', () {
    final rows = recordVersionCompareRows(
      l10n: l10n,
      current: host(manifest: {'rdp_settings_v1': {'gateway_password': 'gw-secret', 'width': 1920}}),
      version: host(manifest: {'rdp_settings_v1': {'gateway_password': 'gw-other', 'width': 1280}}),
    );
    final rdp = rows.singleWhere((r) => r.field == '_manifest.rdp_settings_v1');
    expect(rdp.changed, isTrue);
    expect('${rdp.current} ${rdp.version}', isNot(contains('gw-')));
    expect(rdp.version, contains('1280'));
  });

  testWidgets('the host editor offers the version history of a saved Host', (
    tester,
  ) async {
    var opened = 0;
    Future<void> pump({HostRecord? existing, VoidCallback? onShowHistory}) =>
        tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: HostEditorPanel(
                groups: const [],
                hosts: const [],
                existing: existing,
                onShowHistory: onShowHistory,
              ),
            ),
          ),
        );
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const saved = HostRecord(id: 'h1', name: 'Box', address: 'a.example');
    await pump(existing: saved, onShowHistory: () => opened++);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('host_editor_history')));
    expect(opened, 1);
    // A new Host has no history yet.
    await pump(onShowHistory: () => opened++);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host_editor_history')), findsNothing);
    // Nor does a workspace without version history.
    await pump(existing: saved);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host_editor_history')), findsNothing);
  });
}
