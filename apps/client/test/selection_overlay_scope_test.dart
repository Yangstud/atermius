import 'dart:ui' as ui;

import 'package:aterm_client/ui/mcp_ui_scope.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show BrowserContextMenu, SystemChannels;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (kIsWeb) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    setUpAll(() async {
      // main() disables the browser menu so the app's Copy toolbar appears.
      messenger.setMockMethodCallHandler(
        SystemChannels.contextMenu,
        (_) async => null,
      );
      await BrowserContextMenu.disableContextMenu();
    });
    tearDownAll(() async {
      await BrowserContextMenu.enableContextMenu();
      messenger.setMockMethodCallHandler(SystemChannels.contextMenu, null);
    });
  }
  for (final kind in ['Material', 'Cupertino', 'selectable', 'region']) {
    testWidgets(
      '$kind selection keeps the overlay within its painted bounds',
      variant: TargetPlatformVariant.only(
        kind == 'Cupertino' ? TargetPlatform.iOS : TargetPlatform.android,
      ),
      (tester) async {
        final controller = TextEditingController(
          text: 'one two three four five six',
        );
        addTearDown(controller.dispose);
        const screen = ValueKey('repaint');
        const field = ValueKey('field');
        String? selected;
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) =>
                RepaintBoundary(key: screen, child: child),
            home: Scaffold(
              backgroundColor: const Color(0xff191e29),
              body: Center(
                child: McpUiScope.frame(
                  'pane',
                  child: McpUiScope.secret(
                    child: SizedBox(
                      width: 280,
                      child: switch (kind) {
                        'Material' => TextField(
                          key: field,
                          controller: controller,
                        ),
                        'Cupertino' => CupertinoTextField(
                          key: field,
                          controller: controller,
                        ),
                        'selectable' => SelectableText(
                          controller.text,
                          key: field,
                        ),
                        _ => SelectionArea(
                          onSelectionChanged: (content) =>
                              selected = content?.plainText,
                          child: Text(controller.text, key: field),
                        ),
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final rect = tester.getRect(find.byKey(field));
        final gesture = await tester.startGesture(
          Offset(rect.left + 16, rect.center.dy),
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 60));
        await gesture.moveBy(const Offset(62, 0));
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);
        final lens = find.byType(RawMagnifier);
        if (kind == 'region') {
          // SelectionArea shows a lens when dragging a handle, not during its
          // initial word selection. Its toolbar is still an overlay entry.
          expect(selected, isNotEmpty);
        } else {
          expect(lens, findsOneWidget);
          final lensRect = tester.getRect(lens);
          expect(lensRect.width, lessThan(180));
          expect(lensRect.height, lessThan(100));
          expect(lensRect.center.dx, closeTo(rect.left + 78, 100));
          expect(lensRect.bottom, greaterThan(rect.top - 100));
        }

        Future<void> expectClearCorners() async {
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(screen),
          );
          final rgba = await tester.runAsync(() async {
            final image = await boundary.toImage();
            try {
              return await image.toByteData(format: ui.ImageByteFormat.rawRgba);
            } finally {
              image.dispose();
            }
          });
          final width = boundary.size.width.toInt();
          final height = boundary.size.height.toInt();
          for (final y in [12, height - 12]) {
            for (final x in [10, width - 10]) {
              expect(rgba!.getUint32((y * width + x) * 4), 0x191e29ff);
            }
          }
        }

        await expectClearCorners();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(lens, findsNothing);
        expect(find.text('Copy'), findsOneWidget);
        await expectClearCorners();
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
