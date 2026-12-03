import Flutter
import UIKit

/// `atermius/file_drag_out_ios`: dragging remote entries out of the file
/// browser into other apps with a touch and hold (FileDragOutInteraction).
///
/// Dart -> runner:
/// - `enable {enabled}`: a file list is on screen (or no longer); puts the drag
///   interaction on the Flutter view and turns it on or off. Returns whether
///   drags can start.
/// - `arm {id, rect: [x, y, width, height], items: [{name, directory}]}`: the
///   row a finger just touched (logical pixels of the Flutter view, which are
///   its points). Returns whether it is armed.
/// - `disarm {id}`: the finger came up without a lift.
///
/// Runner -> Dart:
/// - `lift {id}`, `began {id}`: the row lifted; the finger moved and the drag
///   runs (Flutter's touch is cancelled by UIKit).
/// - `ended {id, result: dropped|cancelled, began}`.
/// - `produce {id}` -> local paths of every entry, in order, or null: a
///   receiver asked for the data.
/// - `finished {id}`: the receiver has the data.
final class FileDragOutChannel: NSObject, FileDragOutHost {
  /// More entries than this are never armed (rows offer one).
  static let maxItems = 64

  private let channel: FlutterMethodChannel
  private let interaction = FileDragOutInteraction()

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "atermius/file_drag_out_ios", binaryMessenger: messenger)
    super.init()
    interaction.host = self
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      self.handle(call, result: result)
    }
  }

  /// The view Flutter draws the app into (the scene's root view controller).
  private func flutterView() -> UIView? {
    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
      for window in scene.windows {
        if let controller = window.rootViewController as? FlutterViewController {
          return controller.view
        }
      }
    }
    return nil
  }

  /// Attaches to the current Flutter view; false when there is none.
  private func attach() -> Bool {
    guard let view = flutterView() else { return false }
    interaction.attach(to: view)
    return true
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "enable":
      let enabled = (args?["enabled"] as? Bool) ?? false
      let attached = enabled ? attach() : interaction.isAttached
      interaction.setEnabled(enabled)
      result(enabled && attached)
    case "arm":
      guard let id = args?["id"] as? Int,
            let rect = Self.rect(args?["rect"]),
            let items = Self.items(args?["items"]),
            attach() else {
        result(false)
        return
      }
      result(interaction.arm(id: id, rect: rect, items: items))
    case "disarm":
      if let id = args?["id"] as? Int {
        interaction.disarm(id: id)
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func rect(_ value: Any?) -> CGRect? {
    guard let numbers = value as? [NSNumber], numbers.count == 4 else { return nil }
    let values = numbers.map { CGFloat(truncating: $0) }
    guard values.allSatisfy({ $0.isFinite }), values[2] > 0, values[3] > 0 else { return nil }
    return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
  }

  /// Single path components only (Dart sends validated remote basenames).
  private static func items(_ value: Any?) -> [FileDragOutItem]? {
    guard let list = value as? [[String: Any]], !list.isEmpty, list.count <= maxItems else {
      return nil
    }
    var items: [FileDragOutItem] = []
    for entry in list {
      guard let name = entry["name"] as? String,
            !name.isEmpty, name != ".", name != "..",
            !name.contains("/"), !name.contains("\u{0}") else {
        return nil
      }
      items.append(FileDragOutItem(name: name, isDirectory: (entry["directory"] as? Bool) ?? false))
    }
    return items
  }

  // MARK: - FileDragOutHost

  func fileDragLifted(_ id: Int) {
    channel.invokeMethod("lift", arguments: ["id": id])
  }

  func fileDragBegan(_ id: Int) {
    channel.invokeMethod("began", arguments: ["id": id])
  }

  func fileDragEnded(_ id: Int, dropped: Bool, began: Bool) {
    channel.invokeMethod("ended", arguments: [
      "id": id,
      "result": dropped ? "dropped" : "cancelled",
      "began": began,
    ])
  }

  func fileDragTransferred(_ id: Int) {
    channel.invokeMethod("finished", arguments: ["id": id])
  }

  func fileDragProduce(_ id: Int, completion: @escaping ([URL]?) -> Void) {
    channel.invokeMethod("produce", arguments: ["id": id]) { reply in
      guard let paths = reply as? [String], !paths.isEmpty else {
        completion(nil)
        return
      }
      var urls: [URL] = []
      for path in paths {
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
          completion(nil)
          return
        }
        urls.append(URL(fileURLWithPath: path, isDirectory: isDirectory.boolValue))
      }
      completion(urls)
    }
  }
}
