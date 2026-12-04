import Foundation
import Testing

@testable import ClipStore

@Suite("Attachment store")
struct AttachmentStoreTests {
  static let pngData = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
  )!

  private func isolatedStore() throws -> (AttachmentStore, URL) {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let root = directory.appending(path: "Attachments/v1", directoryHint: .isDirectory)
    let store = AttachmentStore(root: root)
    try store.prepare()
    return (store, directory)
  }

  @Test("round-trips bytes through a content-addressed path")
  func roundTrips() throws {
    let (store, directory) = try isolatedStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    let stored = try store.store(data: Self.pngData, uti: "public.png")

    #expect(stored.byteCount == Self.pngData.count)
    #expect(stored.relativePath.hasSuffix(".png"))
    #expect(try store.data(at: stored.relativePath) == Self.pngData)
    #expect(
      FileManager.default.fileExists(
        atPath: store.url(for: stored.relativePath).path))
  }

  @Test("deduplicates identical bytes to the same path")
  func deduplicates() throws {
    let (store, directory) = try isolatedStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    let first = try store.store(data: Self.pngData, uti: "public.png")
    let second = try store.store(data: Self.pngData, uti: "public.png")

    #expect(first == second)
  }

  @Test("rejects empty data and unknown flavors")
  func rejectsInvalidInput() throws {
    let (store, directory) = try isolatedStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    #expect(throws: AttachmentStoreError.emptyData) {
      try store.store(data: Data(), uti: "public.png")
    }
    #expect(throws: AttachmentStoreError.unsupportedUTI("com.example.weird")) {
      try store.store(data: Self.pngData, uti: "com.example.weird")
    }
  }
}
