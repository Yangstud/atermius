import 'dart:convert';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/l10n/app_localizations.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/ui/admin_security_panel.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sodium/sodium_sumo.dart';

void main() {
  testWidgets(
    'administrators review policy conflicts and can unblock a network',
    (tester) async {
      const policyPath = '/api/v1/admin/security-policy';
      const network = '2001:db8:1234::/48';
      var enabled = true;
      var expiresIn = 600;
      var revision = 0;
      var saves = 0;
      var unblocked = false;
      http.Response policy() => http.Response(
        jsonEncode({
          'cli_device_login_enabled': enabled,
          'device_code_ttl_seconds': expiresIn,
          'network_protection_enabled': true,
          'failure_threshold': 30,
          'ban_duration_seconds': 900,
          'failure_window_seconds': 900,
          'revision': revision,
        }),
        200,
      );
      final client = ApiClient(
        baseUrl: 'https://atermius.example.test',
        client: MockClient((request) async {
          expect(request.headers['authorization'], 'Bearer admin-bearer');
          switch ((request.method, request.url.path)) {
            case ('GET', policyPath):
              return policy();
            case ('GET', '$policyPath/bans'):
              return http.Response(
                jsonEncode({
                  'bans': [
                    if (!unblocked)
                      {
                        'network': network,
                        'failures': 30,
                        'blocked_until': 1783612800,
                      },
                  ],
                  'truncated': false,
                }),
                200,
              );
            case ('PUT', policyPath):
              final body = jsonDecode(request.body) as Map<String, dynamic>;
              expect(body['expected_revision'], revision);
              expect(body['network_protection_enabled'], true);
              expect(body['failure_threshold'], 30);
              expect(body['ban_duration_seconds'], 900);
              expect(body['cli_device_login_enabled'], false);
              saves++;
              revision++;
              if (saves == 1) {
                expect(body['device_code_ttl_seconds'], 120);
                expiresIn = 300;
                return http.Response(
                  '{"error":{"code":"SECURITY_POLICY_CONFLICT"}}',
                  409,
                );
              }
              expect(body['device_code_ttl_seconds'], 300);
              enabled = false;
              return policy();
            case ('POST', '$policyPath/bans/unblock'):
              expect(jsonDecode(request.body), {'network': network});
              unblocked = true;
              return http.Response('', 204);
            default:
              fail('Unexpected security policy request');
          }
        }),
      )..accessToken = 'admin-bearer';
      final database = ClientDatabase.forTesting(NativeDatabase.memory());
      final app =
          AppController(
              sodium: await SodiumSumoInit.init(),
              database: database,
              secureStore: ClientSecureStore(),
            )
            ..stage = ClientStage.workspace
            ..api = client
            ..account = const AccountProfile(
              accountId: 'admin',
              deviceId: 'admin-device',
              accountKeyEnvelopeVersion: 1,
              accountKeyEnvelope: {},
              policy: {'instance_admin': true},
            )
            ..session = const AuthSession(
              accountId: 'admin',
              accessToken: 'admin-bearer',
              expiresIn: 600,
              refreshToken: 'admin-refresh',
              deviceId: 'admin-device',
              vaults: [],
            );
      addTearDown(() async {
        app.dispose();
        await database.close();
      });
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: InstanceAdminSecurityPanel(app: app),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final codeTtl = find.byType(TextFormField).first;
      final deviceLogin = find.byType(SwitchListTile).first;
      final save = find.widgetWithText(FilledButton, 'Save');
      await tester.tap(deviceLogin);
      await tester.enterText(codeTtl, '120');
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(saves, 1);
      expect(tester.widget<SwitchListTile>(deviceLogin).value, true);
      expect(find.text('300'), findsOneWidget);
      expect(
        find.textContaining('Another administrator changed'),
        findsOneWidget,
      );

      await tester.ensureVisible(deviceLogin);
      await tester.tap(deviceLogin);
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(saves, 2);
      expect(tester.widget<SwitchListTile>(deviceLogin).value, false);
      expect(find.text('Security policy saved.'), findsOneWidget);

      expect(find.text(network), findsOneWidget);
      final unblock = find.byTooltip('Unblock network');
      await tester.ensureVisible(unblock);
      await tester.tap(unblock);
      await tester.pumpAndSettle();
      expect(unblocked, false);
      await tester.tap(find.widgetWithText(FilledButton, 'Unblock network'));
      await tester.pumpAndSettle();
      expect(unblocked, true);
      expect(find.text(network), findsNothing);
      expect(find.text('No active network bans.'), findsOneWidget);
      app.session = null;
    },
  );
}
