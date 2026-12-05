import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// The system logs out, restarts or shuts down: nothing may hold the app.
  private var systemPowerOff = false
  private var powerOffObserver: NSObjectProtocol?

  override func applicationWillFinishLaunching(_ notification: Notification) {
    super.applicationWillFinishLaunching(notification)
    // Started with the system (`--background`): the main window stays out
    // of sight; Dart shows it unless Background Service keeps it hidden.
    if MainFlutterWindow.launchHidden, let window = mainFlutterWindow as? MainFlutterWindow {
      window.hideForBackgroundLaunch()
    }
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    // Keep C ABI exports referenced so dead-code stripping preserves them for dart:ffi.
    _ = atermMacosRetainedCExports.count
    // FlutterAppDelegate does not implement this NSApplicationDelegate
    // method (3.47: only applicationWillFinishLaunching). An unconditional
    // super call raises "unrecognized selector", which AppKit only logs, and
    // everything below would silently never run.
    if FlutterAppDelegate.instancesRespond(
      to: #selector(NSApplicationDelegate.applicationDidFinishLaunching(_:))
    ) {
      super.applicationDidFinishLaunching(notification)
    }
    // A login item registered with SMAppService is started without
    // arguments; the launch event says where it came from.
    let atLogin = LoginItemChannel.currentLaunchIsLoginItem()
    if atLogin, let window = mainFlutterWindow as? MainFlutterWindow {
      window.hideForBackgroundLaunch()
    }
    LoginItemChannel.recordLaunch(asLoginItem: atLogin)
    powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.systemPowerOff = true
    }
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    if let window = mainFlutterWindow as? MainFlutterWindow,
       window.shouldInterceptClose || window.backgroundMode {
      // Background Service: closing the last window is not quitting.
      return false
    }
    return true
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if let window = mainFlutterWindow as? MainFlutterWindow, window.shouldInterceptClose {
      if window.backgroundMode {
        // Logging out must not wait for (or be cancelled by) an app that
        // only runs in the background.
        if systemPowerOff {
          return .terminateNow
        }
        // Quit (menu, Dock, Cmd-Q) means quit, not "hide to the menu bar".
        window.requestTrayQuit()
        return .terminateCancel
      }
      window.requestGuardedClose()
      return .terminateCancel
    }
    return .terminateNow
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag, let window = mainFlutterWindow as? MainFlutterWindow {
      if window.statusItemVisible {
        // Hidden in the background: Dart takes the status item away and
        // shows the window, as Open in its menu does.
        window.requestTrayOpen()
      }
      if NSApp.activationPolicy() != .regular {
        NSApp.setActivationPolicy(.regular)
      }
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return true
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
