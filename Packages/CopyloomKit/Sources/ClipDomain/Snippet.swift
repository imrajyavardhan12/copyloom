import Foundation

/// Validation and storage failures for user-authored snippets. Fixed cases only
/// so error handling never exposes snippet titles, keywords, or template text.
public enum SnippetError: Error, Equatable, Sendable {
  case emptyTitleOrBody
  case titleTooLong
  case bodyTooLarge
  case keywordTooLong
  case duplicateKeyword
  case notFound(UUID)
}

/// Result of reading the live clipboard for `{{clipboard}}` expansion under
/// Copyloom's privacy rules.
public enum SnippetClipboardRead: Equatable, Sendable {
  case text(String)
  case empty
  case protected
  case tooLarge
}

/// Outcome of rendering a snippet template with bounded output size.
public enum SnippetRenderResult: Equatable, Sendable {
  case rendered(String)
  case empty
  case protectedClipboard
  case outputTooLarge
}

/// A user-authored reusable text or code template (M4).
///
/// Stored separately from captured clipboard history so snippets never expire
/// under retention sweeps and editing a template never mutates past clips.
public struct Snippet: Equatable, Hashable, Identifiable, Sendable {
  public static let maxTitleLength = 256
  public static let maxBodyBytes = 256 * 1_024
  public static let maxKeywordLength = 64
  public static let maxRenderedBytes = 1_048_576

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
  public let clipboard: SnippetClipboardRead
  public let makeUUID: @Sendable () -> UUID

  public init(
    now: Date = .now,
    calendar: Calendar = .current,
    clipboard: SnippetClipboardRead = .empty,
    makeUUID: @escaping @Sendable () -> UUID = { UUID() }
  ) {
    self.now = now
    self.calendar = calendar
    self.clipboard = clipboard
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

  /// Longest supported token name (`clipboard` = 9 ASCII characters) plus `}}`.
  private static let maxTokenLookahead = 11

  public static func containsClipboardToken(_ body: String) -> Bool {
    dynamicTokens(in: body).contains("{{clipboard}}")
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
      if let close = closingDelimiter(in: body, after: open.upperBound) {
        let token = body[open.upperBound..<close.lowerBound]
        if isSupportedTokenName(token) {
          let wrapped = "{{\(token)}}"
          if seen.insert(wrapped).inserted {
            found.append(wrapped)
          }
          cursor = close.upperBound
          continue
        }
      }
      cursor = open.upperBound
    }
    return found
  }

  public static func render(
    _ body: String,
    context: SnippetRenderContext,
    maxBytes: Int = Snippet.maxRenderedBytes
  ) -> SnippetRenderResult {
    guard body.contains("{{") else {
      guard body.utf8.count <= maxBytes else { return .outputTooLarge }
      return body.isEmpty ? .empty : .rendered(body)
    }
    var output = ""
    output.reserveCapacity(min(body.utf8.count, maxBytes))
    var outputBytes = 0
    var cursor = body.startIndex

    func append(_ slice: some StringProtocol) -> Bool {
      let bytes = slice.utf8.count
      guard outputBytes + bytes <= maxBytes else { return false }
      outputBytes += bytes
      output.append(contentsOf: slice)
      return true
    }

    while cursor < body.endIndex,
      let open = body.range(of: "{{", range: cursor..<body.endIndex)
    {
      guard append(body[cursor..<open.lowerBound]) else { return .outputTooLarge }
      if let close = closingDelimiter(in: body, after: open.upperBound) {
        let name = body[open.upperBound..<close.lowerBound]
        switch expand(token: name, context: context) {
        case .value(let replacement):
          guard append(replacement) else { return .outputTooLarge }
          cursor = close.upperBound
          continue
        case .protectedClipboard:
          return .protectedClipboard
        case .outputTooLarge:
          return .outputTooLarge
        case .unknown:
          break
        }
      }
      guard append("{{") else { return .outputTooLarge }
      cursor = open.upperBound
    }
    if cursor < body.endIndex {
      guard append(body[cursor..<body.endIndex]) else { return .outputTooLarge }
    }
    return output.isEmpty ? .empty : .rendered(output)
  }

  /// Searches at most `maxTokenLookahead` characters after `{{` so hostile
  /// inputs with thousands of unclosed `{{` stay strictly O(n).
  private static func closingDelimiter(in body: String, after openEnd: String.Index)
    -> Range<String.Index>?
  {
    let limit =
      body.index(openEnd, offsetBy: maxTokenLookahead, limitedBy: body.endIndex) ?? body.endIndex
    return body.range(of: "}}", range: openEnd..<limit)
  }

  private enum TokenExpansion {
    case value(String)
    case protectedClipboard
    case outputTooLarge
    case unknown
  }

  private static func isSupportedTokenName(_ name: Substring) -> Bool {
    switch name {
    case "date", "time", "datetime", "uuid", "clipboard": true
    default: false
    }
  }

  private static func expand(token: Substring, context: SnippetRenderContext) -> TokenExpansion {
    switch token {
    case "date":
      return .value(formatDate(context.now, calendar: context.calendar))
    case "time":
      return .value(formatTime(context.now, calendar: context.calendar))
    case "datetime":
      let date = formatDate(context.now, calendar: context.calendar)
      let time = formatTime(context.now, calendar: context.calendar)
      return .value("\(date) \(time)")
    case "uuid":
      return .value(context.makeUUID().uuidString.lowercased())
    case "clipboard":
      switch context.clipboard {
      case .text(let text): return .value(text)
      case .empty: return .value("")
      case .protected: return .protectedClipboard
      case .tooLarge: return .outputTooLarge
      }
    default:
      return .unknown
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
