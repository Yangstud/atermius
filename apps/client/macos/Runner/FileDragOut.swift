import AppKit
import Darwin
import UniformTypeIdentifiers

// Dragging remote files and folders out of the file browser to Finder or the
// desktop as file promises: nothing is downloaded when the drag starts. At drop
// time the receiving app asks for each promised item in the folder under the
// mouse; the first request asks Dart (through `materialize`) to download every
// dragged entry into a fresh temporary folder, and each item is then moved from
// there to the destination the receiver chose.
//
// This file only uses AppKit so it can be compiled and exercised on its own; the
// Flutter channel glue lives in FileDragOutChannel.swift.

/// One remote file or folder offered as a file promise.
struct FileDragOutItem: Equatable {
  let name: String
  let isDirectory: Bool

  /// Uniform type the promise advertises: folders as `public.folder`, files by
  /// their extension, generic data when the extension is unknown.
  var fileType: String {
    if isDirectory { return UTType.folder.identifier }
    let ext = (name as NSString).pathExtension
    if !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic {
      return type.identifier
    }
    return UTType.data.identifier
  }

  /// Name proposed to the receiver. Remote names are a single path component
  /// already; this only guards against names no local file can carry.
  var promisedName: String {
    var name = self.name.replacingOccurrences(of: "/", with: ":")
    name = name.replacingOccurrences(of: "\u{0}", with: "")
    if name.isEmpty || name == "." || name == ".." {
      name = isDirectory ? "Folder" : "File"
    }
    return name
  }
}

enum FileDragOutError: LocalizedError {
  case cancelled
  case unknownItem
  case notMaterialized(String)
  case materializeFailed(String)

  var errorDescription: String? {
    switch self {
    case .cancelled:
      return "The drag was cancelled."
    case .unknownItem:
      return "The dragged item is unknown."
    case .notMaterialized(let name):
      return "\(name) could not be downloaded."
    case .materializeFailed(let message):
      return message
    }
  }
}

/// Places a downloaded item at a promised destination without ever replacing
/// what is already there.
enum FilePromisePlacement {
  /// True when anything (including a dangling symbolic link) exists at `url`.
  static func itemExists(at url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  /// `destination` when nothing is there, otherwise the first free
  /// "name 2.ext", "name 3.ext", ... next to it (folders keep dots in their
  /// name and get the number at the end, like Finder's own copies).
  static func freeURL(for destination: URL, isDirectory: Bool) -> URL {
    if !itemExists(at: destination) { return destination }
    let folder = destination.deletingLastPathComponent()
    let name = destination.lastPathComponent
    let ext = isDirectory ? "" : (name as NSString).pathExtension
    let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
    var number = 2
    while true {
      let candidate = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
      let url = folder.appendingPathComponent(candidate, isDirectory: isDirectory)
      if !itemExists(at: url) { return url }
      number += 1
    }
  }

  /// Moves `source` to `destination`, or to a free sibling name when that is
  /// taken. Same-volume moves are an exclusive rename; across volumes the item
  /// is copied (which also refuses to replace) and the source removed.
  /// Returns where the item ended up.
  @discardableResult
  static func place(_ source: URL, at destination: URL, isDirectory: Bool) throws -> URL {
    let fileManager = FileManager.default
    for _ in 0..<64 {
      let target = freeURL(for: destination, isDirectory: isDirectory)
      if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 {
        return target
      }
      let code = errno
      if code == EEXIST {
        continue
      }
      guard code == EXDEV else {
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
      }
      do {
        try fileManager.copyItem(at: source, to: target)
      } catch let error as CocoaError where error.code == .fileWriteFileExists {
        continue
      }
      try? fileManager.removeItem(at: source)
      return target
    }
    throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination])
  }
}

/// What a finished drag reports back.
struct FileDragOutResult {
  /// False when the drag ended without a drop that accepted the promises.
  let dropped: Bool
  /// Where delivered items ended up, in delivery order.
  let delivered: [String]
  /// Messages of promises that could not be fulfilled.
  let errors: [String]
  /// Whether Dart was asked to download anything.
  let materialized: Bool

  var dictionary: [String: Any] {
    return [
      "dropped": dropped,
      "delivered": delivered,
      "errors": errors,
      "materialized": materialized,
    ]
  }
}

/// One outgoing drag: its dragging source and the delegate of every file
/// promise in it. Keep it alive until `onFinished` ran (promise providers only
/// hold their delegate weakly).
final class FileDragOutSession: NSObject, NSDraggingSource, NSFilePromiseProviderDelegate {
  /// Asks for every item downloaded into a fresh temporary folder; called at
  /// most once per drag, on the main thread. Completes with one local URL per
  /// item in item order (or with URLs whose last component is the item name).
  typealias Materialize = (_ done: @escaping (Result<[URL], Error>) -> Void) -> Void

  let items: [FileDragOutItem]
  /// Seconds to keep waiting for promise requests after a drop that has not
  /// asked for every item yet.
  var requestGrace: TimeInterval = 30
  /// Called on the main thread when the session left the source area of the
  /// drag, with the screen point (bottom-left origin).
  var onEnded: ((NSPoint, NSDragOperation) -> Void)?
  var onMoved: ((NSPoint) -> Void)?
  /// False while the app itself has the drag again (nothing may drop then).
  var offersCopy = true

  private let materialize: Materialize
  private let onFinished: (FileDragOutResult) -> Void
  private let lock = NSLock()
  private let writeQueue: OperationQueue
  private var providers: [NSFilePromiseProvider] = []
  private var icons: [NSImage] = []

  private var materializeRequested = false
  private var materialized: Result<[URL], Error>?
  private var materializeWaiters: [(Result<[URL], Error>) -> Void] = []
  private var ended = false
  private var dropOperation: NSDragOperation = []
  private var writesInFlight = 0
  private var writesDone = 0
  private var delivered: [String] = []
  private var errors: [String] = []
  private var finished = false
  private var graceGeneration = 0

  init(items: [FileDragOutItem], materialize: @escaping Materialize, onFinished: @escaping (FileDragOutResult) -> Void) {
    self.items = items
    self.materialize = materialize
    self.onFinished = onFinished
    let queue = OperationQueue()
    queue.name = "Atermius file drag-out"
    queue.qualityOfService = .userInitiated
    // One promise at a time: the first waits for the download of all of them,
    // the rest are then just moves.
    queue.maxConcurrentOperationCount = 1
    self.writeQueue = queue
    super.init()
  }

  /// Dragging items for `items`, stacked around `point` in `view` coordinates.
  func makeDraggingItems(around point: NSPoint, in view: NSView) -> [NSDraggingItem] {
    let size = NSSize(width: 48, height: 48)
    providers = items.enumerated().map { index, item in
      let provider = NSFilePromiseProvider(fileType: item.fileType, delegate: self)
      provider.userInfo = index
      return provider
    }
    icons = items.map { item in
      let icon = NSWorkspace.shared.icon(for: UTType(item.fileType) ?? .data)
      icon.size = size
      return icon
    }
    return providers.enumerated().map { index, provider in
      let draggingItem = NSDraggingItem(pasteboardWriter: provider)
      let icon = icons[index]
      let step = CGFloat(min(index, 4)) * 6
      let origin = NSPoint(
        x: point.x - size.width / 2 + step,
        y: point.y - size.height / 2 + (view.isFlipped ? step : -step)
      )
      draggingItem.setDraggingFrame(NSRect(origin: origin, size: size), contents: icon)
      return draggingItem
    }
  }

  /// Hides the drag images (while the app draws the drag itself) or shows them again.
  func setImagesHidden(_ hidden: Bool, in session: NSDraggingSession) {
    let icons = self.icons
    session.enumerateDraggingItems(options: [], for: nil, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, index, _ in
      if hidden {
        item.imageComponentsProvider = { [] }
      } else if icons.indices.contains(index) {
        item.setDraggingFrame(item.draggingFrame, contents: icons[index])
      }
    }
  }

  // MARK: NSDraggingSource

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    // Inside the app the file browser's own drag handles drops; promises only
    // go to other apps (Finder, the desktop), always as a copy.
    return context == .outsideApplication && offersCopy ? .copy : []
  }

  func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
    return true
  }

  func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
    onMoved?(screenPoint)
  }

  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    onEnded?(screenPoint, operation)
    sessionEnded(operation: operation)
  }

  /// Records the end of the drag (separate from the AppKit callback so it can be
  /// exercised without a real dragging session).
  func sessionEnded(operation: NSDragOperation) {
    lock.lock()
    ended = true
    dropOperation = operation
    let result = finishIfDoneLocked()
    lock.unlock()
    deliver(result)
  }

  // MARK: NSFilePromiseProviderDelegate

  func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
    guard let index = provider.userInfo as? Int, items.indices.contains(index) else {
      return "File"
    }
    return items[index].promisedName
  }

  func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue {
    return writeQueue
  }

  /// Runs on `writeQueue` (never the main thread) when the receiver wants the
  /// promised item at `url`, in the folder under the mouse.
  func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
    guard let index = provider.userInfo as? Int, items.indices.contains(index) else {
      completionHandler(FileDragOutError.unknownItem)
      return
    }
    if Thread.isMainThread {
      // Never block the main thread: the download is answered there.
      writeQueue.addOperation { [self] in
        completionHandler(self.writePromise(index: index, to: url))
      }
      return
    }
    completionHandler(writePromise(index: index, to: url))
  }

  /// Delivers item `index` to `url`, blocking until it is downloaded. Returns the
  /// error to hand to the receiver, nil on success.
  func writePromise(index: Int, to url: URL) -> Error? {
    lock.lock()
    if finished {
      lock.unlock()
      return FileDragOutError.cancelled
    }
    writesInFlight += 1
    graceGeneration += 1
    lock.unlock()

    let item = items[index]
    var error: Error?
    let ready = DispatchSemaphore(value: 0)
    var outcome: Result<[URL], Error> = .failure(FileDragOutError.cancelled)
    requestMaterialized { result in
      outcome = result
      ready.signal()
    }
    ready.wait()

    var placedAt: URL?
    switch outcome {
    case .success(let urls):
      if let source = Self.source(for: index, item: item, in: urls, count: items.count) {
        do {
          placedAt = try FilePromisePlacement.place(source, at: url, isDirectory: item.isDirectory)
        } catch let placeError {
          error = placeError
        }
      } else {
        error = FileDragOutError.notMaterialized(item.name)
      }
    case .failure(let materializeError):
      error = materializeError
    }

    lock.lock()
    writesInFlight -= 1
    writesDone += 1
    if let placedAt = placedAt {
      delivered.append(placedAt.path)
    }
    if let error = error {
      errors.append("\(item.name): \(error.localizedDescription)")
    }
    let result = finishIfDoneLocked()
    lock.unlock()
    deliver(result)
    return error
  }

  /// Fails every waiting promise and finishes now (the window is going away).
  func abandon() {
    lock.lock()
    let waiters = materializeWaiters
    materializeWaiters = []
    if materialized == nil {
      materialized = .failure(FileDragOutError.cancelled)
    }
    ended = true
    let result = finishLocked()
    lock.unlock()
    waiters.forEach { $0(.failure(FileDragOutError.cancelled)) }
    deliver(result)
  }

  // MARK: Internals

  static func source(for index: Int, item: FileDragOutItem, in urls: [URL], count: Int) -> URL? {
    if urls.count == count, urls.indices.contains(index) {
      return urls[index]
    }
    return urls.first { $0.lastPathComponent == item.name }
      ?? urls.first { $0.lastPathComponent == item.promisedName }
  }

  private func requestMaterialized(_ done: @escaping (Result<[URL], Error>) -> Void) {
    lock.lock()
    if let ready = materialized {
      lock.unlock()
      done(ready)
      return
    }
    materializeWaiters.append(done)
    let start = !materializeRequested
    materializeRequested = true
    lock.unlock()
    guard start else { return }
    DispatchQueue.main.async {
      self.materialize { result in
        self.lock.lock()
        if self.materialized == nil {
          self.materialized = result
        }
        let settled = self.materialized!
        let waiters = self.materializeWaiters
        self.materializeWaiters = []
        self.lock.unlock()
        waiters.forEach { $0(settled) }
      }
    }
  }

  /// Must hold `lock`. Finishes when the drag ended and no promise is being
  /// written, unless a drop was accepted and some items were not asked for
  /// yet: then waits up to `requestGrace` seconds for more requests.
  private func finishIfDoneLocked() -> FileDragOutResult? {
    guard ended, !finished, writesInFlight == 0 else { return nil }
    if dropOperation.isEmpty || writesDone >= items.count {
      return finishLocked()
    }
    let generation = graceGeneration
    DispatchQueue.main.asyncAfter(deadline: .now() + requestGrace) { [weak self] in
      guard let self = self else { return }
      self.lock.lock()
      let result = (self.graceGeneration == generation && self.writesInFlight == 0) ? self.finishLocked() : nil
      self.lock.unlock()
      self.deliver(result)
    }
    return nil
  }

  private func finishLocked() -> FileDragOutResult? {
    guard !finished else { return nil }
    finished = true
    return FileDragOutResult(
      dropped: !dropOperation.isEmpty || writesDone > 0,
      delivered: delivered,
      errors: errors,
      materialized: materializeRequested
    )
  }

  private func deliver(_ result: FileDragOutResult?) {
    guard let result = result else { return }
    if Thread.isMainThread {
      onFinished(result)
    } else {
      DispatchQueue.main.async { self.onFinished(result) }
    }
  }
}
