import 'package:aterm_client/ui/file_drag_out_ios.dart';
import 'package:aterm_client/ui/file_row_hold.dart';
import 'package:aterm_client/ui/file_touch_drag_out.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// [FileRowHold] picks the hold of the platform the app runs on; what each
/// hold does is tested in file_touch_drag_out_test.dart (Android) and
/// file_drag_out_ios_test.dart (iOS).
void main() {
  Future<List<Offset>> pumpRow(WidgetTester tester) async {
    final menus = <Offset>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: FileRowHold(
            onMenu: menus.add,
            child: const ColoredBox(
              color: Colors.white,
              child: SizedBox(key: ValueKey('row'), width: 200, height: 40),
            ),
          ),
        ),
      ),
    );
    return menus;
  }

  testWidgets('Android: the long-press that can move out of the app', (
    tester,
  ) async {
    await pumpRow(tester);
    expect(find.byType(FileLongPressDragOut), findsOneWidget);
    expect(find.byType(IosFileDragOutHold), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('iOS: the touch-and-hold that UIKit can lift', (tester) async {
    await pumpRow(tester);
    expect(find.byType(IosFileDragOutHold), findsOneWidget);
    expect(find.byType(FileLongPressDragOut), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('desktops: the hold only opens the menu, at once', (
    tester,
  ) async {
    final menus = await pumpRow(tester);
    expect(find.byType(FileLongPressDragOut), findsNothing);
    expect(find.byType(IosFileDragOutHold), findsNothing);
    final at = tester.getCenter(find.byKey(const ValueKey('row')));
    final gesture = await tester.startGesture(at);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    expect(menus, [at]);
    await gesture.up();
    await tester.pump();
    expect(menus, [at]);
  }, variant: TargetPlatformVariant.desktop());
}
