import 'package:aterm_client/platform/window_chrome.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// The Linux runner answers the own-window bridge (linux/runner/
// window_chrome.cc) and keeps the system title bar: Dart gets the close
// guard, hide/show and the status-area icon, but draws no caption buttons.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('atermius/window_chrome_linux_test');

  test('on by default on Linux, with the system frame kept', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final calls = <String>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      return switch (call.method) {
        // What the runner reports.
        'enable' => {
          'enabled': true,
          'customFrame': false,
          'maximized': false,
          'minimized': false,
          'focused': true,
        },
        'showTray' => true,
        _ => null,
      };
    });
    final chrome = WindowChromeController(channel: channel);
    try {
      expect(chrome.supported, isTrue);
      var closes = 0;
      await chrome.setCloseGuard(() async => closes++);
      expect(chrome.state.enabled, isTrue);
      expect(chrome.state.customFrame, isFalse);
      expect(chrome.state.leadingInset, 0);
      expect(chrome.state.nativeMaximizeButton, isFalse);
      expect(calls, ['enable', 'enableCloseGuard']);

      await binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('closeRequested'),
        ),
        (_) {},
      );
      expect(closes, 1);

      expect(
        await chrome.showTray(tooltip: 'Atermius', open: 'Open', quit: 'Quit'),
        isTrue,
      );
      await chrome.hide();
      expect(calls.sublist(2), ['showTray', 'hide']);
    } finally {
      chrome.dispose();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
