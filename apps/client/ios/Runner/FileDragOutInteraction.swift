import UIKit
import UniformTypeIdentifiers

// The UIKit side of dragging remote entries out of the file browser.
//
// UIKit cannot start a drag from code: a UIDragInteraction on the Flutter view
// recognizes the touch-and-hold itself and asks its delegate for the items
// right away, on the main thread, with no way to wait for Dart. So Dart arms
// the row under a finger as soon as it touches down (`arm`: the row's rect in
// the view and its entries); when the interaction asks, the delegate answers
// with items only if the touch is inside the armed row, and with none
// anywhere else, which lets every other touch and hold go to Flutter as
// before. The interaction is enabled only while a file list is on screen.
//
// Lift, drag and end are reported to the host (Dart decides whether a hold
// that ends without a drag opens the entry menu). UIKit gives no delegate call
// when a lift ends without the finger moving: a cancel animation, the lift
// animator ending at its start or, at the latest, the session releasing its
// local context reports it.
//
// No Flutter here, so it can be exercised on its own; FileDragOutChannel.swift
// connects it to Dart.

protocol FileDragOutHost: AnyObject {
  /// The armed row lifted under the finger (items were handed to UIKit).
  func fileDragLifted(_ id: Int)
  /// The finger moved: the drag session runs and Flutter's touch is over.
  func fileDragBegan(_ id: Int)
  /// The drag is over: dropped on another app, or cancelled (including a
  /// lift that ended without the finger moving, when `began` is false).
  func fileDragEnded(_ id: Int, dropped: Bool, began: Bool)
  /// The receiver reported that it has the data.
  func fileDragTransferred(_ id: Int)
  /// Download every entry of drag `id` now; nil when that failed.
  func fileDragProduce(_ id: Int, completion: @escaping ([URL]?) -> Void)
}

/// Which drag and entry a UIDragItem stands for.
private final class FileDragOutItemTag: NSObject {
  let id: Int
  let index: Int

  init(id: Int, index: Int) {
    self.id = id
    self.index = index
  }
}

/// Lives as long as UIKit keeps the drag session (its local context).
private final class FileDragOutSessionToken: NSObject {
  let id: Int
  private let released: (Int) -> Void

  init(id: Int, released: @escaping (Int) -> Void) {
    self.id = id
    self.released = released
  }

  deinit {
    let id = self.id
    let released = self.released
    DispatchQueue.main.async { released(id) }
  }
}

final class FileDragOutInteraction: NSObject, UIDragInteractionDelegate {
  /// A row Dart armed: where it is in the view and what it offers.
  struct Arming {
    let id: Int
    let rect: CGRect
    let items: [FileDragOutItem]
    let expires: Date
  }

  private final class Drag {
    let id: Int
    let rect: CGRect
    let items: [FileDragOutItem]
    let materializer: FileDragOutMaterializer
    var began = false
    var ended = false

    init(id: Int, rect: CGRect, items: [FileDragOutItem], materializer: FileDragOutMaterializer) {
      self.id = id
      self.rect = rect
      self.items = items
      self.materializer = materializer
    }
  }

  /// An arming that was never lifted stops counting after this long (Dart
  /// disarms when the finger goes up; this only covers a lost message).
  static let armingLifetime: TimeInterval = 30

  weak var host: FileDragOutHost?
  private(set) weak var view: UIView?
  private var interaction: UIDragInteraction?
  private var enabled = false
  private(set) var arming: Arming?
  private var drags: [Int: Drag] = [:]
  private let queue = DispatchQueue(label: "com.atermius.file_drag_out")

  /// Puts the interaction on `view` (once; a different view moves it).
  func attach(to view: UIView) {
    if self.view === view, interaction != nil { return }
    if let interaction = interaction {
      interaction.view?.removeInteraction(interaction)
    }
    let interaction = UIDragInteraction(delegate: self)
    // Off by default on iPhone; drags between apps work there since iOS 15.
    interaction.isEnabled = enabled
    view.addInteraction(interaction)
    self.interaction = interaction
    self.view = view
  }

  var isAttached: Bool { interaction != nil && view != nil }

  func setEnabled(_ enabled: Bool) {
    self.enabled = enabled
    interaction?.isEnabled = enabled
    if !enabled { arming = nil }
  }

  /// Arms a row: `rect` in the view's coordinates. Replaces any other arming.
  func arm(id: Int, rect: CGRect, items: [FileDragOutItem], now: Date = Date()) -> Bool {
    guard isAttached, enabled, !items.isEmpty, !rect.isEmpty else {
      arming = nil
      return false
    }
    arming = Arming(id: id, rect: rect, items: items, expires: now.addingTimeInterval(Self.armingLifetime))
    return true
  }

  func disarm(id: Int) {
    if arming?.id == id { arming = nil }
  }

  /// The armed row at `location`, if any (taken: one lift per arming).
  func takeArming(at location: CGPoint, now: Date = Date()) -> Arming? {
    guard let arming = arming else { return nil }
    guard now < arming.expires else {
      self.arming = nil
      return nil
    }
    guard arming.rect.contains(location) else { return nil }
    self.arming = nil
    return arming
  }

  // MARK: - Items

  /// Items for a drag that begins at `location`: none outside the armed row.
  func items(at location: CGPoint, session: UIDragSession) -> [UIDragItem] {
    guard let arming = takeArming(at: location) else { return [] }
    let id = arming.id
    let materializer = FileDragOutMaterializer { [weak self] completion in
      guard let host = self?.host else {
        completion(nil)
        return
      }
      host.fileDragProduce(id, completion: completion)
    }
    let drag = Drag(id: id, rect: arming.rect, items: arming.items, materializer: materializer)
    drags[id] = drag
    session.localContext = FileDragOutSessionToken(id: id) { [weak self] id in
      self?.end(id, dropped: false)
    }
    var items: [UIDragItem] = []
    for (index, item) in arming.items.enumerated() {
      let provider = FileDragOutProviders.provider(
        for: item,
        index: index,
        materializer: materializer,
        queue: queue
      )
      let dragItem = UIDragItem(itemProvider: provider)
      dragItem.localObject = FileDragOutItemTag(id: id, index: index)
      items.append(dragItem)
    }
    host?.fileDragLifted(id)
    return items
  }

  private func findDrag(for session: UIDragSession) -> Drag? {
    guard let token = session.localContext as? FileDragOutSessionToken else { return nil }
    return drags[token.id]
  }

  private func findDrag(for item: UIDragItem) -> (drag: Drag, index: Int)? {
    guard let tag = item.localObject as? FileDragOutItemTag,
          let drag = drags[tag.id],
          drag.items.indices.contains(tag.index) else { return nil }
    return (drag, tag.index)
  }

  /// Reports the end once. The providers keep the materializer, so a
  /// receiver can still ask for the files after the drag is over.
  private func end(_ id: Int, dropped: Bool) {
    guard let drag = drags[id], !drag.ended else { return }
    drag.ended = true
    drags[id] = nil
    host?.fileDragEnded(id, dropped: dropped, began: drag.began)
  }

  // MARK: - Lift preview

  /// The lifted row: an icon and the name on a rounded card where the row is
  /// (the Flutter view itself would lift as a whole otherwise).
  func preview(for item: UIDragItem) -> UITargetedDragPreview? {
    // A preview target must be in a window (the Flutter view always is).
    guard let view = view, view.window != nil, let found = findDrag(for: item) else { return nil }
    let drag = found.drag
    let entry = drag.items[found.index]
    let height = min(max(drag.rect.height, 44), 64)
    let width = min(max(drag.rect.width, 160), 320)
    let card = UIView(frame: CGRect(x: 0, y: 0, width: width, height: height))
    card.backgroundColor = .secondarySystemBackground
    let icon = UIImageView(image: UIImage(systemName: entry.isDirectory ? "folder.fill" : "doc.fill"))
    icon.tintColor = entry.isDirectory ? .systemBlue : .secondaryLabel
    icon.contentMode = .scaleAspectFit
    icon.frame = CGRect(x: 14, y: (height - 22) / 2, width: 22, height: 22)
    card.addSubview(icon)
    let label = UILabel(frame: CGRect(x: 46, y: 0, width: width - 60, height: height))
    label.text = entry.name
    label.font = .preferredFont(forTextStyle: .body)
    label.textColor = .label
    label.lineBreakMode = .byTruncatingMiddle
    card.addSubview(label)
    let parameters = UIDragPreviewParameters()
    parameters.visiblePath = UIBezierPath(roundedRect: card.bounds, cornerRadius: 12)
    let center = CGPoint(x: drag.rect.minX + width / 2, y: drag.rect.midY)
    return UITargetedDragPreview(
      view: card,
      parameters: parameters,
      target: UIDragPreviewTarget(container: view, center: center)
    )
  }

  // MARK: - UIDragInteractionDelegate

  func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
    guard let view = view else { return [] }
    return items(at: session.location(in: view), session: session)
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    previewForLifting item: UIDragItem,
    session: UIDragSession
  ) -> UITargetedDragPreview? {
    preview(for: item)
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    willAnimateLiftWith animator: UIDragAnimating,
    session: UIDragSession
  ) {
    guard let id = findDrag(for: session)?.id else { return }
    animator.addCompletion { [weak self] position in
      // Back at the start: the finger came up before the lift completed.
      guard position == .start, let drag = self?.drags[id], !drag.began else { return }
      self?.end(id, dropped: false)
    }
  }

  func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: UIDragSession) {
    guard let drag = findDrag(for: session), !drag.began else { return }
    drag.began = true
    host?.fileDragBegan(drag.id)
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    item: UIDragItem,
    willAnimateCancelWith animator: UIDragAnimating
  ) {
    // A lift that ends without a drag only gets this cancel animation.
    guard let drag = findDrag(for: item)?.drag, !drag.began else { return }
    end(drag.id, dropped: false)
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    session: UIDragSession,
    didEndWith operation: UIDropOperation
  ) {
    guard let drag = findDrag(for: session) else { return }
    end(drag.id, dropped: operation == .copy || operation == .move)
  }

  func dragInteraction(_ interaction: UIDragInteraction, sessionDidTransferItems session: UIDragSession) {
    guard let token = session.localContext as? FileDragOutSessionToken else { return }
    host?.fileDragTransferred(token.id)
  }

  func dragInteraction(_ interaction: UIDragInteraction, sessionAllowsMoveOperation session: UIDragSession) -> Bool {
    false
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    sessionIsRestrictedToDraggingApplication session: UIDragSession
  ) -> Bool {
    false
  }

  func dragInteraction(
    _ interaction: UIDragInteraction,
    itemsForAddingTo session: UIDragSession,
    withTouchAt point: CGPoint
  ) -> [UIDragItem] {
    []
  }
}
