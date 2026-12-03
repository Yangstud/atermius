import 'dart:convert';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/l10n/app_localizations.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:aterm_client/ui/device_code_login_panel.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sodium/sodium_sumo.dart';

void main() {
  testWidgets('device code approval requires an explicit confirmation', (
    tester,
  ) async {
    const loginId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
    var approvals = 0;
    var deviceLoginEnabled = true;
    var networkBlocked = false;
    final database = ClientDatabase.forTesting(NativeDatabase.memory());
    final app =
        AppController(
            sodium: await SodiumSumoInit.init(),
            database: database,
            secureStore: ClientSecureStore(),
          )
          ..stage = ClientStage.workspace
          ..authenticatedUsernameForTesting = 'operator@example.test'
          ..session = const AuthSession(
            accountId: 'account-id',
            accessToken: 'gui-bearer',
            expiresIn: 600,
            refreshToken: 'gui-refresh',
            deviceId: 'gui-device',
            vaults: [],
          )
          ..api = (ApiClient(
            baseUrl: 'https://atermius.example.test',
            client: MockClient((request) async {
              expect(request.headers['authorization'], 'Bearer gui-bearer');
              switch (request.url.pathSegments.last) {
                case 'sessions':
                  return http.Response(
                    jsonEncode({
                      'sessions': [],
                      if (!deviceLoginEnabled)
                        'device_code_login_enabled': false,
                    }),
                    200,
                  );
                case 'inspect':
                  expect(jsonDecode(request.body), {'user_code': 'ABCDE346'});
                  if (networkBlocked) {
                    return http.Response(
                      '{"error":{"code":"NETWORK_BLOCKED"}}',
                      429,
                      headers: {'retry-after': '42'},
                    );
                  }
                  return http.Response(
                    jsonEncode({
                      'login_id': loginId,
                      'device_name': 'Build terminal',
                    }),
                    200,
                  );
                case 'approve':
                  approvals++;
                  expect(jsonDecode(request.body), {
                    'login_id': loginId,
                    'user_code': 'ABCDE346',
                  });
                  return http.Response('', 204);
                default:
                  fail('Unexpected device login request');
              }
            }),
          )..accessToken = 'gui-bearer');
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
          body: SingleChildScrollView(child: DeviceCodeLoginPanel(app: app)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'abcd-e346');
    await tester.tap(find.text('Review request'));
    await tester.pumpAndSettle();

    expect(
      find.text('Build terminal will sign in as operator@example.test.'),
      findsOneWidget,
    );
    expect(approvals, 0);
    await tester.tap(find.text('Approve sign-in'));
    await tester.pumpAndSettle();
    expect(approvals, 1);
    expect(find.text('Sign-in approved'), findsOneWidget);

    expect(find.byType(TextField), findsNothing);
    expect(find.text('Back'), findsOneWidget);
    expect(find.text('Approve another device'), findsOneWidget);
    await tester.tap(find.text('Approve another device'));
    await tester.pumpAndSettle();
    expect(approvals, 1);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    await tester.enterText(find.byType(TextField), 'ＡＢＣＤ-Ｅ３４６extra');
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'ABCDE346',
    );
    networkBlocked = true;
    await tester.enterText(find.byType(TextField), 'abcd-e346');
    await tester.tap(find.text('Review request'));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Access from this network is blocked. Try again in 42 seconds.',
      ),
      findsOneWidget,
    );

    deviceLoginEnabled = false;
    await tester.tap(find.byTooltip('Refresh account sessions'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(
      find.text(
        'An instance administrator has turned off device code sign-in.',
      ),
      findsOneWidget,
    );
    expect(find.text('No active terminal sessions.'), findsOneWidget);

    // A restored account can approve from the direct browser route while
    // ordinary account actions still require the unlocked workspace.
    app.workspaceLocked = true;
    networkBlocked = false;
    deviceLoginEnabled = true;
    await expectLater(
      app.withActiveAccountRequest((_) async {}),
      throwsStateError,
    );
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: DeviceCodeLoginPanel(
            key: const ValueKey('direct-device-approval'),
            app: app,
            showSessions: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Refresh account sessions'), findsNothing);
    await tester.enterText(find.byType(TextField), 'abcd-e346');
    await tester.tap(find.text('Review request'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Approve sign-in'));
    await tester.pumpAndSettle();
    expect(approvals, 2);
    expect(app.workspaceLocked, isTrue);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(app.page, WorkspacePage.hosts);
  });
}
