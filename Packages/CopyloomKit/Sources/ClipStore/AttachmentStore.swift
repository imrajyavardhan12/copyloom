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
/// All reads, writes, and removals traverse strictly from `root` via
/// `openat(..., O_NOFOLLOW)` descriptors (T7), write private `0600` temp files
/// with atomic `renameat`, and verify SHA-256 integrity on read and reuse.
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
    try fileManager.createDirectory(
      at: root,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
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
    guard let components = Self.validatedComponents(of: relativePath),
      let leaf = components.last
    else {
      throw AttachmentStoreError.invalidPath(relativePath)
    }

    let chain = try openDirectoryChain(
      for: components, createMissing: true, path: relativePath)
    defer { Self.closeAll(chain) }
    let rootFD = chain[0]
    let shardFD = chain[chain.count - 1]

    // Dedupe hit: verify the existing destination via O_NOFOLLOW + S_IFREG + SHA-256.
    // Symlinks fail closed; tampered bytes fall through and are replaced atomically.
    let existingFD = openat(shardFD, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    if existingFD >= 0 {
      var info = stat()
      let isRegular = fstat(existingFD, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
      let handle = FileHandle(fileDescriptor: existingFD, closeOnDealloc: true)
      if isRegular, let existingBytes = try? handle.readToEnd(),
        ImageHasher.contentDigest(data: existingBytes) == digest
      {
        return StoredAttachment(
          sha256: digest, relativePath: relativePath, byteCount: data.count)
      }
      if !isRegular {
        throw AttachmentStoreError.notARegularFile(relativePath)
      }
    } else if errno == ELOOP {
      throw AttachmentStoreError.symlinkNotAllowed(relativePath)
    }

    let tempName = "tmp-\(UUID().uuidString)"
    let tempFD = openat(
      rootFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard tempFD >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    do {
      let handle = FileHandle(fileDescriptor: tempFD, closeOnDealloc: true)
      try handle.write(contentsOf: data)
      try handle.close()
      guard renameat(rootFD, tempName, shardFD, leaf) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    } catch {
      unlinkat(rootFD, tempName, 0)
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

    let chain = try openDirectoryChain(
      for: components, createMissing: false, path: relativePath)
    defer { Self.closeAll(chain) }
    let parentFD = chain[chain.count - 1]
    let descriptor = openat(parentFD, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else {
      throw Self.openFailure(errno, path: relativePath)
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

  /// Deletes the files strictly beneath `root`, then prunes empty shard folders
  /// via the already-validated parent descriptors (`unlinkat(..., AT_REMOVEDIR)`).
  /// Invalid paths and symlinks along the way are skipped.
  public func remove(relativePaths: [String]) {
    for path in relativePaths {
      guard let components = Self.validatedComponents(of: path),
        let leaf = components.last,
        let chain = try? openDirectoryChain(for: components, createMissing: false, path: path)
      else {
        continue
      }
      defer { Self.closeAll(chain) }
      unlinkat(chain[chain.count - 1], leaf, 0)
      // Prune empty shard directories strictly inside `root` without path-based rmdir.
      for depth in stride(from: components.count - 2, through: 0, by: -1) {
        if unlinkat(chain[depth], components[depth], AT_REMOVEDIR) != 0 {
          break
        }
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

  /// Opens `root` and every directory component preceding the leaf with
  /// `O_RDONLY | O_DIRECTORY | O_NOFOLLOW`. Returns `[rootFD, shard1FD, ...]`.
  private func openDirectoryChain(
    for components: [String], createMissing: Bool, path: String
  ) throws -> [Int32] {
    let rootFD = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard rootFD >= 0 else {
      throw Self.openFailure(errno, path: path)
    }
    var fds: [Int32] = [rootFD]
    do {
      for component in components.dropLast() {
        let parent = fds[fds.count - 1]
        if createMissing {
          if mkdirat(parent, component, mode_t(0o700)) != 0, errno != EEXIST {
            throw Self.openFailure(errno, path: path)
          }
        }
        let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard next >= 0 else {
          let code = errno
          if code == ELOOP || Self.isSymlink(in: parent, name: component) {
            throw AttachmentStoreError.symlinkNotAllowed(path)
          }
          throw Self.openFailure(code, path: path)
        }
        fds.append(next)
      }
      return fds
    } catch {
      Self.closeAll(fds)
      throw error
    }
  }

  private static func closeAll(_ fds: [Int32]) {
    for fd in fds {
      Darwin.close(fd)
    }
  }

  private static func isSymlink(in parentFD: Int32, name: String) -> Bool {
    var info = stat()
    return fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0
      && (info.st_mode & S_IFMT) == S_IFLNK
  }

  private static func openFailure(_ code: Int32, path: String) -> AttachmentStoreError {
    code == ELOOP ? .symlinkNotAllowed(path) : .missingFile(path)
  }
}
