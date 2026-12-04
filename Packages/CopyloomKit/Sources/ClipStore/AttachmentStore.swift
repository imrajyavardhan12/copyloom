import CryptoKit
import Foundation

public enum AttachmentStoreError: Error, Equatable, Sendable {
  case emptyData
  case unsupportedUTI(String)
}

public struct StoredAttachment: Equatable, Sendable {
  public let sha256: Data
  public let relativePath: String
  public let byteCount: Int

  public init(sha256: Data, relativePath: String, byteCount: Int) {
    self.sha256 = sha256
    self.relativePath = relativePath
    self.byteCount = byteCount
  }
}

/// Content-addressed image file store rooted at `Attachments/v1`.
///
/// Paths embed the layout version (`v1/` is the store root itself), so a
/// future layout migrates by version prefix instead of a directory walk.
/// Writes are atomic (private temp file + rename); duplicate bytes reuse the
/// existing file. Metadata lives in SQLite; this type only moves bytes.
public struct AttachmentStore: @unchecked Sendable {
  private static let fileExtensionsByUTI = [
    "public.png": "png",
    "public.tiff": "tiff",
    "public.jpeg": "jpg",
  ]

  public static var supportedUTIs: Set<String> {
    Set(fileExtensionsByUTI.keys)
  }

  public static func fileExtension(forUTI uti: String) -> String? {
    fileExtensionsByUTI[uti.lowercased()]
  }

  public static func relativePath(digest: Data, fileExtension: String) -> String {
    let hex = digest.map { String(format: "%02x", $0) }.joined()
    let first = hex.prefix(2)
    let second = hex.dropFirst(2).prefix(2)
    return "\(first)/\(second)/\(hex).\(fileExtension)"
  }

  private let root: URL
  private let fileManager: FileManager

  public init(root: URL, fileManager: FileManager = .default) {
    self.root = root
    self.fileManager = fileManager
  }

  public func prepare() throws {
    try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
  }

  public func url(for relativePath: String) -> URL {
    root.appending(path: relativePath)
  }

  @discardableResult
  public func store(data: Data, uti: String) throws -> StoredAttachment {
    guard !data.isEmpty else { throw AttachmentStoreError.emptyData }
    guard let fileExtension = Self.fileExtension(forUTI: uti) else {
      throw AttachmentStoreError.unsupportedUTI(uti)
    }
    let digest = ImageHasher.contentDigest(data: data)
    let relativePath = Self.relativePath(digest: digest, fileExtension: fileExtension)
    let destination = url(for: relativePath)
    if fileManager.fileExists(atPath: destination.path) {
      return StoredAttachment(
        sha256: digest, relativePath: relativePath, byteCount: data.count)
    }

    try fileManager.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    let temporary = root.appending(path: "tmp-\(UUID().uuidString)", directoryHint: .notDirectory)
    // The rename makes it atomic; stores run one at a time, under the
    // database writer, so nothing else can create `destination` meanwhile.
    do {
      try data.write(to: temporary)
      try fileManager.moveItem(at: temporary, to: destination)
    } catch {
      try? fileManager.removeItem(at: temporary)
      throw error
    }
    return StoredAttachment(
      sha256: digest, relativePath: relativePath, byteCount: data.count)
  }

  public func data(at relativePath: String) throws -> Data {
    try Data(contentsOf: url(for: relativePath))
  }

  /// Relative paths of every file in the store, leftover temp files
  /// included. Relative, so symlinked parents (`/var` → `/private/var`)
  /// can't break a match against database paths.
  public func files() -> [String] {
    (fileManager.subpaths(atPath: root.path) ?? []).filter {
      (try? root.appending(path: $0).resourceValues(forKeys: [.isRegularFileKey]))?
        .isRegularFile == true
    }
  }

  /// Deletes the files, then each one's shard folders once they are empty.
  public func remove(relativePaths: [String]) {
    for path in relativePaths {
      let file = url(for: path)
      try? fileManager.removeItem(at: file)
      // `rmdir` refuses a folder that isn't empty, so this stops at the
      // first one still in use, and never goes above the root.
      var folder = file.deletingLastPathComponent()
      while folder.path.count > root.path.count, rmdir(folder.path) == 0 {
        folder = folder.deletingLastPathComponent()
      }
    }
  }
}
