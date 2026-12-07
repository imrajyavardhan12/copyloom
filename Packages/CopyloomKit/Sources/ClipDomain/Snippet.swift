import Foundation

/// Validation and storage failures for user-authored snippets. Fixed cases only
/// so error handling never exposes snippet titles, keywords, or template text.
public enum SnippetError: Error, Equatable, Sendable {
  case invalid
  case duplicateKeyword
  case notFound(UUID)
}

/// A user-authored reusable text or code template (M4).
///
/// Stored separately from captured clipboard history so snippets never expire
/// under retention sweeps and editing a template never mutates past clips.
public struct Snippet: Equatable, Identifiable, Sendable {
  public static let maxBodyBytes = 256 * 1_024
  public static let maxKeywordLength = 64

  public let id: UUID
  public let title: String
  public let keyword: String?
  public let body: String
  public let isCode: Bool
  public let useCount: Int
  public let createdAt: Date
  public let updatedAt: Date
  public let lastUsedAt: Date?

  public init(
    id: UUID,
    title: String,
    keyword: String? = nil,
    body: String,
    isCode: Bool = false,
    useCount: Int = 0,
    createdAt: Date,
    updatedAt: Date,
    lastUsedAt: Date? = nil
  ) {
    self.id = id
    self.title = title
    self.keyword = Self.normalizeKeyword(keyword)
    self.body = body
    self.isCode = isCode
    self.useCount = useCount
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.lastUsedAt = lastUsedAt
  }

  /// Trims whitespace and lowercases optional snippet keywords; empty becomes nil.
  public static func normalizeKeyword(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return trimmed.isEmpty ? nil : trimmed
  }
}

/// Inputs for deterministic, single-pass snippet placeholder expansion.
public struct SnippetRenderContext: Sendable {
  public let now: Date
  public let calendar: Calendar
  public let clipboardText: String?
  public let makeUUID: @Sendable () -> UUID

  public init(
    now: Date = .now,
    calendar: Calendar = .current,
    clipboardText: String? = nil,
    makeUUID: @escaping @Sendable () -> UUID = { UUID() }
  ) {
    self.now = now
    self.calendar = calendar
    self.clipboardText = clipboardText
    self.makeUUID = makeUUID
  }
}

/// Single-pass O(n) template renderer for `Snippet` bodies.
///
/// Only expands recognized lowercase placeholders (`{{date}}`, `{{time}}`,
/// `{{datetime}}`, `{{uuid}}`, `{{clipboard}}`). Unknown tokens (such as
/// Mustache/Handlebars syntax inside code snippets) remain verbatim, and
/// substituted text (such as `{{clipboard}}`) is never re-scanned.
public enum SnippetRenderer {
  public static let supportedTokens: [String] = [
    "{{date}}", "{{time}}", "{{datetime}}", "{{uuid}}", "{{clipboard}}",
  ]

  public static func containsClipboardToken(_ body: String) -> Bool {
    body.contains("{{clipboard}}")
  }

  /// Deduplicated recognized tokens present in `body`, in order of appearance.
  public static func dynamicTokens(in body: String) -> [String] {
    guard body.contains("{{") else { return [] }
    var found: [String] = []
    var seen: Set<String> = []
    var cursor = body.startIndex
    while cursor < body.endIndex,
      let open = body.range(of: "{{", range: cursor..<body.endIndex)
    {
      guard let close = body.range(of: "}}", range: open.upperBound..<body.endIndex) else {
        break
      }
      let token = body[open.upperBound..<close.lowerBound]
      if isSupportedTokenName(token) {
        let wrapped = "{{\(token)}}"
        if seen.insert(wrapped).inserted {
          found.append(wrapped)
        }
        cursor = close.upperBound
      } else {
        cursor = open.upperBound
      }
    }
    return found
  }

  public static func render(_ body: String, context: SnippetRenderContext) -> String {
    guard body.contains("{{") else { return body }
    var output = ""
    output.reserveCapacity(body.utf8.count)
    var cursor = body.startIndex
    while cursor < body.endIndex,
      let open = body.range(of: "{{", range: cursor..<body.endIndex)
    {
      output.append(contentsOf: body[cursor..<open.lowerBound])
      guard let close = body.range(of: "}}", range: open.upperBound..<body.endIndex) else {
        output.append(contentsOf: body[open.lowerBound..<body.endIndex])
        return output
      }
      let name = body[open.upperBound..<close.lowerBound]
      if let replacement = expand(token: name, context: context) {
        output.append(contentsOf: replacement)
        cursor = close.upperBound
      } else {
        output.append(contentsOf: "{{")
        cursor = open.upperBound
      }
    }
    if cursor < body.endIndex {
      output.append(contentsOf: body[cursor..<body.endIndex])
    }
    return output
  }

  private static func isSupportedTokenName(_ name: Substring) -> Bool {
    switch name {
    case "date", "time", "datetime", "uuid", "clipboard": true
    default: false
    }
  }

  private static func expand(token: Substring, context: SnippetRenderContext) -> String? {
    switch token {
    case "date":
      formatDate(context.now, calendar: context.calendar)
    case "time":
      formatTime(context.now, calendar: context.calendar)
    case "datetime":
      "\(formatDate(context.now, calendar: context.calendar)) \(formatTime(context.now, calendar: context.calendar))"
    case "uuid":
      context.makeUUID().uuidString.lowercased()
    case "clipboard":
      context.clipboardText ?? ""
    default:
      nil
    }
  }

  private static func formatDate(_ date: Date, calendar: Calendar) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  private static func formatTime(_ date: Date, calendar: Calendar) -> String {
    let c = calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
  }
}
