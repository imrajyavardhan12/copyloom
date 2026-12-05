import CryptoKit
import Darwin
import Foundation

public enum AttachmentStoreError: Error, Equatable, Sendable {
  case emptyData
  case unsupportedUTI(String)
  case invalidPath(String)
  case symlinkNotAllowed(String)
  case notARegularFile(String)
  case missingFile(String)
  case checksumMismatch(String)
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
    let hex = hexString(digest)
    let first = hex.prefix(2)
    let second = hex.dropFirst(2).prefix(2)
    return "\(first)/\(second)/\(hex).\(fileExtension)"
  }

  private static func hexString(_ digest: Data) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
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
    // Create the temp file with 0600 permissions before writing bytes, then
    // rename atomically; stores run one at a time under the database writer.
    do {
      let descriptor = Darwin.open(
        temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
      guard descriptor >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      try handle.write(contentsOf: data)
      try handle.close()
      try fileManager.moveItem(at: temporary, to: destination)
    } catch {
      try? fileManager.removeItem(at: temporary)
      throw error
    }
    return StoredAttachment(
      sha256: digest, relativePath: relativePath, byteCount: data.count)
  }

  /// Opens `relativePath` strictly beneath `root` without following symlinks at
  /// any path component, requires a regular file, and verifies SHA-256 content
  /// integrity against `expectedSHA256` (or the content-addressed filename).
  public func data(at relativePath: String, expectedSHA256: Data? = nil) throws -> Data {
    guard let components = Self.validatedComponents(of: relativePath),
      let leaf = components.last
    else {
      throw AttachmentStoreError.invalidPath(relativePath)
    }

    let parent = try openParentDirectory(for: components, path: relativePath)
    let descriptor = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    let openCode = errno
    Darwin.close(parent)
    guard descriptor >= 0 else {
      throw Self.openFailure(openCode, path: relativePath)
    }

    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      Darwin.close(descriptor)
      throw AttachmentStoreError.missingFile(relativePath)
    }
    guard (info.st_mode & S_IFMT) == S_IFREG else {
      Darwin.close(descriptor)
      throw AttachmentStoreError.notARegularFile(relativePath)
    }

    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    let bytes = try handle.readToEnd() ?? Data()
    let actualDigest = ImageHasher.contentDigest(data: bytes)
    if let expectedSHA256 {
      guard actualDigest == expectedSHA256 else {
        throw AttachmentStoreError.checksumMismatch(relativePath)
      }
    } else if let filenameHex = Self.contentAddressedHex(from: leaf) {
      guard Self.hexString(actualDigest) == filenameHex else {
        throw AttachmentStoreError.checksumMismatch(relativePath)
      }
    }
    return bytes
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

  /// Deletes the files strictly beneath `root`, then each one's shard folders
  /// once they are empty. Invalid paths and symlinks along the way are skipped.
  public func remove(relativePaths: [String]) {
    for path in relativePaths {
      guard let components = Self.validatedComponents(of: path),
        let leaf = components.last,
        let parent = try? openParentDirectory(for: components, path: path)
      else {
        continue
      }
      unlinkat(parent, leaf, 0)
      Darwin.close(parent)
      // `rmdir` refuses a folder that isn't empty, so this stops at the
      // first one still in use, and never goes above the root.
      var folder = url(for: path).deletingLastPathComponent()
      while folder.path.count > root.path.count, rmdir(folder.path) == 0 {
        folder = folder.deletingLastPathComponent()
      }
    }
  }

  // MARK: - Path containment & safe descriptor traversal

  private static func validatedComponents(of relativePath: String) -> [String]? {
    let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(
      String.init)
    guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
      return nil
    }
    return parts
  }

  private static func contentAddressedHex(from filename: String) -> String? {
    let stem = filename.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first
    guard let stem, stem.count == 64, stem.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
      return nil
    }
    return String(stem)
  }

  private func openParentDirectory(for components: [String], path: String) throws -> Int32 {
    var directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard directory >= 0 else {
      throw Self.openFailure(errno, path: path)
    }
    for component in components.dropLast() {
      let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      let code = errno
      Darwin.close(directory)
      guard next >= 0 else {
        throw Self.openFailure(code, path: path)
      }
      directory = next
    }
    return directory
  }

  private static func openFailure(_ code: Int32, path: String) -> AttachmentStoreError {
    code == ELOOP ? .symlinkNotAllowed(path) : .missingFile(path)
  }
}
