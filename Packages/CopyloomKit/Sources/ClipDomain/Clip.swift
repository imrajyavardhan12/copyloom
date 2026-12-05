import Foundation

public enum ClipKind: Int, Equatable, Sendable {
  case text = 0
  case link = 1
  case image = 2
  case code = 3
  case color = 4
  case file = 5
}

public enum ClipSourceProvenance: Int, Equatable, Sendable {
  case unknown = 0
  case declared = 1
  case frontmostApplication = 2
}

public struct ClipSource: Equatable, Sendable {
  public let bundleIdentifier: String?
  public let applicationName: String?
  public let provenance: ClipSourceProvenance

  public init(
    bundleIdentifier: String?,
    applicationName: String?,
    provenance: ClipSourceProvenance
  ) {
    self.bundleIdentifier = bundleIdentifier
    self.applicationName = applicationName
    self.provenance = provenance
  }
}

public struct AcceptedTextClip: Equatable, Sendable {
  public let id: UUID
  public let kind: ClipKind
  public let text: String
  public let capturedAt: Date
  public let source: ClipSource?

  public init(
    id: UUID,
    kind: ClipKind = .text,
    text: String,
    capturedAt: Date,
    source: ClipSource? = nil
  ) {
    self.id = id
    self.kind = kind
    self.text = text
    self.capturedAt = capturedAt
    self.source = source
  }
}

public struct ClipSummary: Equatable, Identifiable, Sendable {
  public let id: UUID
  public let kind: ClipKind
  public let text: String
  public let createdAt: Date
  public let lastSeenAt: Date
  public let copyCount: Int
  public let useCount: Int
  public let lastUsedAt: Date?
  public var isPinned: Bool
  public var isFavorite: Bool
  public let source: ClipSource?

  public init(
    id: UUID,
    kind: ClipKind,
    text: String,
    createdAt: Date,
    lastSeenAt: Date,
    copyCount: Int,
    useCount: Int = 0,
    lastUsedAt: Date? = nil,
    isPinned: Bool,
    isFavorite: Bool,
    source: ClipSource?
  ) {
    self.id = id
    self.kind = kind
    self.text = text
    self.createdAt = createdAt
    self.lastSeenAt = lastSeenAt
    self.copyCount = copyCount
    self.useCount = useCount
    self.lastUsedAt = lastUsedAt
    self.isPinned = isPinned
    self.isFavorite = isFavorite
    self.source = source
  }
}

/// An accepted image snapshot. `data` holds the canonical bytes that will be
/// content-addressed into the attachment store; `uti` records the kept flavor
/// (`public.png`, `public.tiff` or `public.jpeg`). When `recognizedText` is
/// non-nil, the capture preflight already ran OCR and cleared sensitivity, so
/// storage indexes it directly instead of rescanning the same pixels.
public struct AcceptedImageClip: Equatable, Sendable {
  public let id: UUID
  public let data: Data
  public let uti: String
  public let width: Int
  public let height: Int
  public let capturedAt: Date
  public let source: ClipSource?
  public let recognizedText: String?

  public init(
    id: UUID,
    data: Data,
    uti: String,
    width: Int,
    height: Int,
    capturedAt: Date,
    source: ClipSource? = nil,
    recognizedText: String? = nil
  ) {
    self.id = id
    self.data = data
    self.uti = uti
    self.width = width
    self.height = height
    self.capturedAt = capturedAt
    self.source = source
    self.recognizedText = recognizedText
  }
}

/// File-level metadata for a stored image attachment.
public struct ClipAttachment: Equatable, Sendable {
  public let sha256: Data
  public let uti: String
  public let byteCount: Int
  public let width: Int
  public let height: Int
  public let relativePath: String

  public init(
    sha256: Data,
    uti: String,
    byteCount: Int,
    width: Int,
    height: Int,
    relativePath: String
  ) {
    self.sha256 = sha256
    self.uti = uti
    self.byteCount = byteCount
    self.width = width
    self.height = height
    self.relativePath = relativePath
  }
}

/// A user collection: an ordered bucket of clip references. Payloads are
/// never copied; membership is rows in `collection_items`.
public struct ClipCollection: Equatable, Identifiable, Sendable {
  public let id: UUID
  public let name: String
  public let parentID: UUID?
  public let createdAt: Date
  public let updatedAt: Date

  public init(
    id: UUID,
    name: String,
    parentID: UUID? = nil,
    createdAt: Date,
    updatedAt: Date
  ) {
    self.id = id
    self.name = name
    self.parentID = parentID
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }
}

/// A tag with its normalized (lowercased, trimmed) identity.
public struct ClipTag: Equatable, Identifiable, Sendable {
  public let id: UUID
  public let name: String
  public let normalized: String

  public init(id: UUID, name: String) {
    self.id = id
    self.name = name
    self.normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }
}

/// A saved search backing a Smart Collection. The canonical query text plus
/// parser version are stored — never generated SQL — and re-parsed at open.
public struct SavedQuery: Equatable, Identifiable, Sendable {
  public static let currentVersion = 1

  public let id: UUID
  public let name: String
  public let queryVersion: Int
  public let queryText: String
  public let createdAt: Date
  public let updatedAt: Date

  public init(
    id: UUID,
    name: String,
    queryVersion: Int = SavedQuery.currentVersion,
    queryText: String,
    createdAt: Date,
    updatedAt: Date
  ) {
    self.id = id
    self.name = name
    self.queryVersion = queryVersion
    self.queryText = queryText
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }
}
