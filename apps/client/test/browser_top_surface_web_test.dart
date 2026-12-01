// The real path from the app to the page shell, which only exists in a
// browser: `flutter test --platform chrome`. The reported top surface must
// arrive as the event web/startup-theme.js listens for, without any debug
// switch standing in for the browser.
@TestOn('browser')
library;

import 'dart:js_interop';

import 'package:aterm_client/ui/app_theme.dart';
import 'package:aterm_client/ui/wallpaper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

void main() {
  testWidgets('the page shell is sent the color along the top of the page', (
    tester,
  ) async {
    final sent = <String?>[];
    final listener = ((web.Event event) {
      sent.add(((event as web.CustomEvent).detail as JSString?)?.toDart);
    }).toJS;
    web.window.addEventListener('atermius:top-surface', listener);
    addTearDown(
      () => web.window.removeEventListener('atermius:top-surface', listener),
    );

    Widget app(Color? covering) => MaterialApp(
      theme: buildAppTheme(),
      builder: (context, child) => WallpaperWindowHost(
        controller: WallpaperController.instance,
        child: WallpaperTopSurface(child: child!),
      ),
      home: WallpaperTopSurface(
        backgroundColor: covering,
        child: const Scaffold(body: SizedBox.expand()),
      ),
    );

    // The plain canvas: the shell is told to stay on the theme background.
    await tester.pumpWidget(app(null));
    expect(sent, [null]);
    // A covering page, as `#rrggbb`.
    await tester.pumpWidget(app(const Color(0xFF14181D)));
    expect(sent, [null, '#14181d']);
    await tester.pumpWidget(app(const Color(0xFF00A0FF)));
    expect(sent, [null, '#14181d', '#00a0ff']);
    // Unchanged surfaces are not sent again.
    await tester.pumpWidget(app(const Color(0xFF00A0FF)));
    expect(sent, hasLength(3));
    await tester.pumpWidget(app(null));
    expect(sent, [null, '#14181d', '#00a0ff', null]);
  });
}
