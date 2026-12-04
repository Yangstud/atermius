import Cocoa

/// The menu-bar status item of Background Service (design §11): present
/// only while the main window is hidden and Atermius keeps running. Its menu
/// has Open and Quit; both are only reported (`trayOpen` / `trayQuit` on
/// `atermius/window_chrome`) and Dart decides what happens.
///
/// While the item is shown the app leaves the Dock (accessory activation
/// policy); it returns there when the window is shown again.
final class AppStatusItem: NSObject {
  private var item: NSStatusItem?
  private let onOpen: () -> Void
  private let onQuit: () -> Void

  /// Longest text accepted from Dart for a title or tooltip.
  static let maxTextLength = 256

  init(onOpen: @escaping () -> Void, onQuit: @escaping () -> Void) {
    self.onOpen = onOpen
    self.onQuit = onQuit
    super.init()
  }

  var isVisible: Bool {
    return item != nil
  }

  /// Shows the item, or renews its texts. False when the menu bar did not
  /// take it: the window must then stay visible.
  func show(tooltip: String, open: String, quit: String) -> Bool {
    let statusItem = item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    guard let button = statusItem.button else {
      NSStatusBar.system.removeStatusItem(statusItem)
      item = nil
      return false
    }
    if item == nil {
      button.image = Self.icon()
      button.imagePosition = .imageOnly
    }
    button.toolTip = tooltip
    let menu = NSMenu()
    let openItem = NSMenuItem(title: open, action: #selector(openSelected), keyEquivalent: "")
    openItem.target = self
    menu.addItem(openItem)
    menu.addItem(NSMenuItem.separator())
    let quitItem = NSMenuItem(title: quit, action: #selector(quitSelected), keyEquivalent: "")
    quitItem.target = self
    menu.addItem(quitItem)
    statusItem.menu = menu
    item = statusItem
    return true
  }

  func hide() {
    if let statusItem = item {
      NSStatusBar.system.removeStatusItem(statusItem)
    }
    item = nil
  }

  @objc private func openSelected() {
    onOpen()
  }

  @objc private func quitSelected() {
    onQuit()
  }

  /// A template symbol, so the menu bar tints it for light and dark mode;
  /// the app icon where the symbol is missing.
  private static func icon() -> NSImage? {
    if let symbol = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Atermius") {
      symbol.isTemplate = true
      return symbol
    }
    guard let appIcon = NSApp.applicationIconImage?.copy() as? NSImage else { return nil }
    appIcon.size = NSSize(width: 18, height: 18)
    return appIcon
  }
}
