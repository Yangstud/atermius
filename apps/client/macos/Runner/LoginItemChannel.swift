import Cocoa
import FlutterMacOS
import ServiceManagement

/// `atermius/login_item`: Auto Start on macOS (design §11).
///
/// * macOS 13 and later: the app itself is registered with
///   `SMAppService.mainApp`. macOS starts such a login item without
///   arguments, so the runner tells Dart through `launchedAtLogin` that this
///   launch came from the login (an Apple event the system sends).
/// * macOS 12: a per-user LaunchAgent in `~/Library/LaunchAgents` runs the
///   executable with `--background` at login.
///
/// Dart sends only fixed method names; the runner registers its own bundle,
/// never a path or label from Dart.
final class LoginItemChannel {
  static let channelName = "atermius/login_item"
  static let agentLabel = "com.atermius.atermClient.login"
  static let backgroundArgument = "--background"

  private let channel: FlutterMethodChannel

  private static var launchChecked = false
  private static var launchedAsLoginItem = false
  private static var waiting: [FlutterResult] = []

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "enable":
        result(Self.enable())
      case "disable":
        result(Self.disable())
      case "launchedAtLogin":
        Self.whenLaunchChecked(result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func dispose() {
    channel.setMethodCallHandler(nil)
  }

  // MARK: - Launch at login

  /// Whether the Apple event that launched the app says "as a login item".
  /// Valid while launching finishes (`applicationDidFinishLaunching`).
  static func currentLaunchIsLoginItem() -> Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
    return event.eventID == AEEventID(kAEOpenApplication)
      && event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        == OSType(keyAELaunchedAsLogInItem)
  }

  /// Called once by the app delegate when launching finished; answers the
  /// requests that came earlier.
  static func recordLaunch(asLoginItem: Bool) {
    launchedAsLoginItem = asLoginItem
    launchChecked = true
    let pending = waiting
    waiting.removeAll()
    for result in pending {
      result(asLoginItem)
    }
  }

  private static func whenLaunchChecked(_ result: @escaping FlutterResult) {
    if launchChecked {
      result(launchedAsLoginItem)
    } else {
      waiting.append(result)
    }
  }

  // MARK: - Registration

  static func enable() -> Bool {
    if #available(macOS 13.0, *) {
      let service = SMAppService.mainApp
      if service.status == .enabled {
        _ = removeLaunchAgent()
        return true
      }
      do {
        try service.register()
      } catch {
        // Falls through to the status check: the user may have to allow it.
      }
      switch service.status {
      case .enabled:
        // A LaunchAgent written by macOS 12 would start a second copy.
        _ = removeLaunchAgent()
        return true
      case .requiresApproval:
        // Registered, but macOS asks the user first (System Settings ›
        // General › Login Items). Not on until then.
        SMAppService.openSystemSettingsLoginItems()
        return false
      default:
        return false
      }
    }
    return writeLaunchAgent()
  }

  static func disable() -> Bool {
    var removed = removeLaunchAgent()
    if #available(macOS 13.0, *) {
      let service = SMAppService.mainApp
      if service.status == .enabled || service.status == .requiresApproval {
        do {
          try service.unregister()
        } catch {
          removed = false
        }
      }
    }
    return removed
  }

  // MARK: - macOS 12 LaunchAgent

  private static var agentURL: URL {
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
  }

  private static func writeLaunchAgent() -> Bool {
    guard let executable = Bundle.main.executableURL?.path else { return false }
    let plist: [String: Any] = [
      "Label": agentLabel,
      "ProgramArguments": [executable, backgroundArgument],
      "RunAtLoad": true,
      "LimitLoadToSessionType": "Aqua",
      "ProcessType": "Interactive",
    ]
    do {
      let url = agentURL
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let data = try PropertyListSerialization.data(
        fromPropertyList: plist, format: .xml, options: 0)
      try data.write(to: url, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
      return true
    } catch {
      return false
    }
  }

  private static func removeLaunchAgent() -> Bool {
    let url = agentURL
    guard FileManager.default.fileExists(atPath: url.path) else { return true }
    do {
      try FileManager.default.removeItem(at: url)
      return true
    } catch {
      return false
    }
  }
}

/// `atermius/backup_exclusion` (method `exclude`, argument the absolute
/// path): marks a device-local file or directory of this user as excluded
/// from Time Machine backups (`NSURLIsExcludedFromBackupKey`). Only paths
/// inside the user's home directory are accepted.
final class BackupExclusionChannel {
  static let channelName = "atermius/backup_exclusion"
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "exclude" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let path = (call.arguments as? String) ?? ((call.arguments as? [String: Any])?["path"] as? String)
      guard let raw = path else {
        result(FlutterError(code: "invalid_arguments", message: "Expected a path", details: nil))
        return
      }
      result(Self.exclude(raw))
    }
  }

  func dispose() {
    channel.setMethodCallHandler(nil)
  }

  static func exclude(_ raw: String) -> Bool {
    guard raw.hasPrefix("/"), raw.count <= 4096 else { return false }
    let standardized = URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath()
    let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
      .resolvingSymlinksInPath().path
    guard standardized.path.hasPrefix(home + "/") else { return false }
    var url = standardized
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    do {
      try url.setResourceValues(values)
      return true
    } catch {
      return false
    }
  }
}
