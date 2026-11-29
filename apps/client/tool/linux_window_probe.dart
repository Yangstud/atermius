import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/platform/window_chrome.dart';
import 'package:flutter/material.dart';

// Drives the Linux runner's own-window bridge (linux/runner/window_chrome.cc,
// tray_icon.cc) through the real WindowChromeController, without the app:
//
//   flutter build linux --release -t tool/linux_window_probe.dart
//
// Closing the window puts an icon in the status area and hides the window,
// or really closes it where nothing displays such an icon; the icon's Open
// shows the window again and its Quit ends the process. `--background`
// starts the same way a hidden start of the app does. Every event is a line
// on stdout, and a line on stdin is a command: state, close, closeNow, hide,
// show, minimize, toggleMaximize, showTray [notice], hideTray, guardOff,
// noops.
Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  final chrome = WindowChromeController.instance;
  var closes = 0;
  // Frames keep being asked for by the spinner below; the count shows
  // whether a hidden window still draws them.
  var frames = 0;
  WidgetsBinding.instance.addPersistentFrameCallback((_) => frames++);

  void say(String line) => stdout.writeln('probe: $line');
  String state() {
    final s = chrome.state;
    return 'enabled=${s.enabled} customFrame=${s.customFrame} '
        'maximized=${s.maximized} minimized=${s.minimized} '
        'focused=${s.focused} '
        'lifecycle=${WidgetsBinding.instance.lifecycleState?.name} '
        'frames=$frames';
  }

  Future<bool> showTray({String notice = ''}) => chrome.showTray(
    tooltip: 'Probe tooltip',
    open: 'Open Probe',
    quit: 'Quit_Probe',
    noticeTitle: notice.isEmpty ? '' : 'Probe notice',
    notice: notice,
  );

  say('args=$arguments supported=${chrome.supported}');
  await chrome.start();
  say('started ${state()}');
  chrome.addListener(() => say('state ${state()}'));
  chrome.trayEvents.listen((event) async {
    say('tray ${event.name}');
    await chrome.hideTray();
    if (event == WindowTrayEvent.open) {
      await chrome.show();
      say('shown');
    } else {
      say('closing');
      await chrome.closeNow();
    }
  });
  await chrome.setCloseGuard(() async {
    closes++;
    final shown = await showTray(notice: closes == 1 ? 'Still running' : '');
    say('closeRequested tray=$shown');
    if (shown) {
      await chrome.hide();
      say('hidden');
    } else {
      say('closing');
      await chrome.closeNow();
    }
  });
  say('guarded');

  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Atermius window probe'),
              SizedBox(height: 16),
              CircularProgressIndicator(),
            ],
          ),
        ),
      ),
    ),
  );

  if (arguments.contains('--background')) {
    final shown = await showTray();
    say('background tray=$shown');
    if (!shown) {
      await chrome.show();
      say('shown');
    }
  }

  stdin.transform(utf8.decoder).transform(const LineSplitter()).listen((
    line,
  ) async {
    final words = line.trim().split(' ');
    switch (words.first) {
      case 'state':
        await chrome.refresh();
        say('state ${state()}');
      case 'close':
        await chrome.close();
      case 'closeNow':
        await chrome.closeNow();
      case 'hide':
        await chrome.hide();
        say('hidden');
      case 'show':
        await chrome.show();
        say('shown');
      case 'minimize':
        await chrome.minimize();
      case 'toggleMaximize':
        await chrome.toggleMaximize();
      case 'showTray':
        final shown = await showTray(notice: words.skip(1).join(' '));
        say('showTray=$shown');
      case 'hideTray':
        await chrome.hideTray();
        say('trayHidden');
      case 'guardOff':
        await chrome.setCloseGuard(null);
        say('unguarded');
      case 'noops':
        await chrome.beginDrag();
        await chrome.showSystemMenu();
        await chrome.setMaximizeButton(
          chrome,
          rightInset: 1,
          top: 2,
          width: 3,
          height: 4,
        );
        say('noops ok');
    }
  });
}
