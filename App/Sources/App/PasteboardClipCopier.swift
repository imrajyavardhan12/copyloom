import AppKit
import ClipDomain
import ClipboardCapture

@MainActor
final class PasteboardClipCopier {
  typealias ImageLoader = @MainActor (UUID) async -> (data: Data, uti: String)?

  enum CopyError: Error {
    case writeFailed
    /// The image clip's file is gone; nothing was written.
    case imageUnavailable
  }

  private let pasteboard: NSPasteboard
  private let imageLoader: ImageLoader

  init(pasteboard: NSPasteboard = .general, imageLoader: @escaping ImageLoader) {
    self.pasteboard = pasteboard
    self.imageLoader = imageLoader
  }

  /// The marked item `clip` puts on the pasteboard: its text, or its image
  /// bytes. Throws `imageUnavailable` when the image file is gone, so no
  /// caller reports a copy that didn't happen. Separate from `write` so a
  /// caller can check focus after loading, with nothing to wait for between
  /// that check and the write.
  func item(for clip: ClipSummary) async throws -> NSPasteboardItem {
    let item = NSPasteboardItem()
    if clip.kind == .image {
      guard let image = await imageLoader(clip.id) else { throw CopyError.imageUnavailable }
      item.setData(image.data, forType: NSPasteboard.PasteboardType(image.uti))
    } else {
      item.setString(clip.text, forType: .string)
    }
    Self.mark(item, sourceBundleID: clip.source?.bundleIdentifier)
    return item
  }

  func write(_ item: NSPasteboardItem) throws {
    pasteboard.clearContents()
    guard pasteboard.writeObjects([item]) else {
      throw CopyError.writeFailed
    }
  }

  func copy(_ clip: ClipSummary) async throws {
    try write(await item(for: clip))
  }

  /// Writes arbitrary text (e.g. a transform result) with the same
  /// loop-suppression marker as a clip copy, so it is never re-captured.
  func copyText(_ text: String, sourceBundleID: String?) throws {
    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    Self.mark(item, sourceBundleID: sourceBundleID)
    try write(item)
  }

  private static func mark(_ item: NSPasteboardItem, sourceBundleID: String?) {
    item.setData(
      Data(),
      forType: NSPasteboard.PasteboardType(PasteboardTypeIdentifier.ownWrite)
    )
    item.setString(
      sourceBundleID ?? "",
      forType: NSPasteboard.PasteboardType(PasteboardTypeIdentifier.source)
    )
  }
}
