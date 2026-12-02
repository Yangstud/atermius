import Foundation
import UniformTypeIdentifiers

// Dragging remote files and folders out of the file browser into another app
// (Files, Mail, a chat, the other app of Split View, Slide Over or Stage
// Manager). A drag only carries item providers: nothing is downloaded when it
// starts. When the receiving app asks for a dropped item, the first request
// asks Dart (through `produce`) to download every dragged entry into a fresh
// temporary folder, and each provider hands its local copy over. The system
// copies it for the receiver (`coordinated` is false), so nothing is opened in
// place and the temporary folder can go once the transfer is over.
//
// Foundation only, so the providers can be exercised on any Apple platform;
// the UIKit interaction is in FileDragOutInteraction.swift and the Flutter
// channel in FileDragOutChannel.swift.

/// One remote file or folder offered to other apps.
struct FileDragOutItem: Equatable {
  let name: String
  let isDirectory: Bool

  /// Type the provider advertises first: folders as `public.folder`, files by
  /// their extension, generic data when the extension is unknown.
  var contentType: UTType {
    if isDirectory { return .folder }
    let ext = (name as NSString).pathExtension
    if !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic,
       type.conforms(to: .data) {
      return type
    }
    return .data
  }
}

enum FileDragOutError: LocalizedError {
  case cancelled
  case notMaterialized(String)

  var errorDescription: String? {
    switch self {
    case .cancelled:
      return "The transfer was cancelled."
    case .notMaterialized(let name):
      return "\(name) could not be downloaded."
    }
  }
}

/// Produces the local copies of one drag's entries at most once, however many
/// representations the receivers ask for. Main queue only.
final class FileDragOutMaterializer {
  /// Calls back with the local URL of every entry, in drag order, or nil when
  /// the download failed or was cancelled (already reported to the user).
  typealias Produce = (@escaping ([URL]?) -> Void) -> Void

  private var produce: Produce?
  private var result: [URL]??
  private var waiting: [([URL]?) -> Void] = []

  init(produce: @escaping Produce) {
    self.produce = produce
  }

  /// True once a receiver asked for the entries.
  var requested: Bool { produce == nil }

  func load(_ completion: @escaping ([URL]?) -> Void) {
    dispatchPrecondition(condition: .onQueue(.main))
    if let result = result {
      completion(result)
      return
    }
    waiting.append(completion)
    guard let produce = produce else { return }
    self.produce = nil
    produce { [weak self] urls in
      let finish = {
        guard let self = self, self.result == nil else { return }
        self.result = .some(urls)
        let waiting = self.waiting
        self.waiting = []
        for completion in waiting {
          completion(urls)
        }
      }
      if Thread.isMainThread {
        finish()
      } else {
        DispatchQueue.main.async(execute: finish)
      }
    }
  }
}

/// Calls a load handler's completion exactly once, from whichever side gets
/// there first (the download, an error or the receiver's cancellation).
private final class FileDragOutOnce {
  private let lock = NSLock()
  private var completion: ((URL?, Bool, Error?) -> Void)?

  init(_ completion: @escaping (URL?, Bool, Error?) -> Void) {
    self.completion = completion
  }

  func call(_ url: URL?, _ error: Error?) {
    lock.lock()
    let completion = self.completion
    self.completion = nil
    lock.unlock()
    completion?(url, false, error)
  }
}

enum FileDragOutProviders {
  /// The provider of entry `index` of a drag. Files offer one file
  /// representation of their own type. Folders offer `public.folder` (the
  /// folder itself, for Files and other apps that take folders) and then
  /// `public.zip-archive` (made only if a receiver asks for it, for apps that
  /// take files but no folders). `queue` (serial) zips off the main queue.
  static func provider(
    for item: FileDragOutItem,
    index: Int,
    materializer: FileDragOutMaterializer,
    queue: DispatchQueue
  ) -> NSItemProvider {
    let provider = NSItemProvider()
    provider.suggestedName = item.name
    provider.registerFileRepresentation(
      forTypeIdentifier: item.contentType.identifier,
      fileOptions: [],
      visibility: .all
    ) { completion in
      deliver(item, index: index, materializer: materializer, queue: queue, zip: false, completion)
    }
    if item.isDirectory {
      provider.registerFileRepresentation(
        forTypeIdentifier: UTType.zip.identifier,
        fileOptions: [],
        visibility: .all
      ) { completion in
        deliver(item, index: index, materializer: materializer, queue: queue, zip: true, completion)
      }
    }
    return provider
  }

  private static func deliver(
    _ item: FileDragOutItem,
    index: Int,
    materializer: FileDragOutMaterializer,
    queue: DispatchQueue,
    zip: Bool,
    _ completion: @escaping (URL?, Bool, Error?) -> Void
  ) -> Progress {
    // Indeterminate: the receiver shows that something is coming; the file
    // tab's activity bar shows the download itself (and can cancel it).
    let progress = Progress(totalUnitCount: -1)
    let once = FileDragOutOnce(completion)
    progress.cancellationHandler = {
      once.call(nil, CocoaError(.userCancelled))
    }
    DispatchQueue.main.async {
      materializer.load { urls in
        guard !progress.isCancelled else { return }
        guard let urls = urls, index < urls.count else {
          once.call(nil, FileDragOutError.notMaterialized(item.name))
          return
        }
        let url = urls[index]
        guard zip else {
          progress.totalUnitCount = 1
          progress.completedUnitCount = 1
          once.call(url, nil)
          return
        }
        queue.async {
          guard !progress.isCancelled else { return }
          do {
            let archive = try zipArchive(of: url)
            progress.totalUnitCount = 1
            progress.completedUnitCount = 1
            once.call(archive, nil)
          } catch {
            once.call(nil, error)
          }
        }
      }
    }
    return progress
  }

  /// A zip archive of `folder` named "<folder>.zip", made once in its own
  /// folder next to `folder` (inside the drag's temporary folder, so it goes
  /// with it). NSFileCoordinator's upload form does the zipping.
  static func zipArchive(of folder: URL) throws -> URL {
    let fileManager = FileManager.default
    let parent = folder.deletingLastPathComponent()
    let name = folder.lastPathComponent + ".zip"
    // Never the folder's own name: ".zip-" and the hex of that name.
    let marker = ".zip-" + folder.lastPathComponent.utf8
      .map { String(format: "%02x", $0) }.joined().prefix(64)
    let holder = parent.appendingPathComponent(String(marker), isDirectory: true)
    let archive = holder.appendingPathComponent(name, isDirectory: false)
    if fileManager.fileExists(atPath: archive.path) {
      return archive
    }
    try fileManager.createDirectory(at: holder, withIntermediateDirectories: true)
    var coordinationError: NSError?
    var copyError: Error?
    NSFileCoordinator().coordinate(
      readingItemAt: folder,
      options: [.forUploading],
      error: &coordinationError
    ) { zipped in
      // The coordinator removes its own archive once this block returns.
      do {
        let partial = holder.appendingPathComponent(".partial-" + UUID().uuidString)
        try fileManager.copyItem(at: zipped, to: partial)
        try fileManager.moveItem(at: partial, to: archive)
      } catch {
        copyError = error
      }
    }
    if let error = coordinationError ?? copyError {
      throw error
    }
    return archive
  }
}
