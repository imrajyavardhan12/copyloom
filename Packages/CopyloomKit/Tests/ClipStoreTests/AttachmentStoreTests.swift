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

  @Test("stores files with owner-only 0600 permissions")
  func storesWithPrivatePermissions() throws {
    let (store, directory) = try isolatedStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    let stored = try store.store(data: Self.pngData, uti: "public.png")
    let attributes = try FileManager.default.attributesOfItem(
      atPath: store.url(for: stored.relativePath).path)
    let permissions = attributes[.posixPermissions] as? Int
    #expect(permissions == 0o600)
  }

  @Test("rejects traversal paths, symlinks, and tampered attachment bytes (T7)")
  func enforcesContainmentAndIntegrity() throws {
    let (store, directory) = try isolatedStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    let outside = directory.appending(path: "outside.txt")
    try Data("outside".utf8).write(to: outside)

    // Path traversal is rejected on read and ignored on remove.
    #expect(throws: AttachmentStoreError.invalidPath("../../outside.txt")) {
      try store.data(at: "../../outside.txt")
    }
    store.remove(relativePaths: ["../../outside.txt"])
    #expect(FileManager.default.fileExists(atPath: outside.path))

    // Symlinked attachment leaf is rejected via O_NOFOLLOW.
    let stored = try store.store(data: Self.pngData, uti: "public.png")
    let fileURL = store.url(for: stored.relativePath)
    try FileManager.default.removeItem(at: fileURL)
    try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: outside)
    #expect(throws: AttachmentStoreError.symlinkNotAllowed(stored.relativePath)) {
      try store.data(at: stored.relativePath, expectedSHA256: stored.sha256)
    }

    // Tampered bytes fail SHA-256 verification both with and without explicit digest,
    // and re-storing the valid bytes self-heals the file atomically.
    try FileManager.default.removeItem(at: fileURL)
    try Data("tampered".utf8).write(to: fileURL)
    #expect(throws: AttachmentStoreError.checksumMismatch(stored.relativePath)) {
      try store.data(at: stored.relativePath)
    }
    #expect(throws: AttachmentStoreError.checksumMismatch(stored.relativePath)) {
      try store.data(at: stored.relativePath, expectedSHA256: stored.sha256)
    }
    let healed = try store.store(data: Self.pngData, uti: "public.png")
    #expect(healed == stored)
    #expect(try store.data(at: stored.relativePath, expectedSHA256: stored.sha256) == Self.pngData)

    // Dedupe hit on a symlinked leaf fails closed rather than silently succeeding.
    try FileManager.default.removeItem(at: fileURL)
    try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: outside)
    #expect(throws: AttachmentStoreError.symlinkNotAllowed(stored.relativePath)) {
      try store.store(data: Self.pngData, uti: "public.png")
    }
  }

  @Test("store rejects symlinked intermediate shard directory (T7)")
  func storeRejectsSymlinkedShardDirectory() throws {
    let (store, directory) = try isolatedStore()
    defer { try? FileManager.default.removeItem(at: directory) }

    let exfil = directory.appending(path: "exfil", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: exfil, withIntermediateDirectories: true)

    let digest = ImageHasher.contentDigest(data: Self.pngData)
    let relative = AttachmentStore.relativePath(digest: digest, fileExtension: "png")
    let firstShard = String(relative.prefix(2))
    let shardURL = store.url(for: firstShard)
    try FileManager.default.createSymbolicLink(at: shardURL, withDestinationURL: exfil)

    #expect(throws: AttachmentStoreError.symlinkNotAllowed(relative)) {
      try store.store(data: Self.pngData, uti: "public.png")
    }
    #expect((try FileManager.default.contentsOfDirectory(atPath: exfil.path)).isEmpty)
  }
}
