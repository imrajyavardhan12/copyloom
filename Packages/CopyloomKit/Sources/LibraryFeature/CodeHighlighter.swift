import Foundation

public enum CodeLanguage: String, Equatable, Sendable {
  case json
  case swift
  case javascript
  case python
  case sql
  case shell

  public var displayName: String {
    switch self {
    case .json: "JSON"
    case .swift: "Swift"
    case .javascript: "JavaScript / TypeScript"
    case .python: "Python"
    case .sql: "SQL"
    case .shell: "Shell"
    }
  }
}

public enum CodeTokenKind: Equatable, Sendable {
  case comment
  case string
  case keyword
  case number
}

public struct CodeHighlightSpan: Equatable, Sendable {
  public let range: Range<String.Index>
  public let kind: CodeTokenKind

  public init(range: Range<String.Index>, kind: CodeTokenKind) {
    self.range = range
    self.kind = kind
  }
}

public struct CodeHighlightResult: Equatable, Sendable {
  public let language: CodeLanguage?
  public let spans: [CodeHighlightSpan]

  public static let none = CodeHighlightResult(language: nil, spans: [])

  public init(language: CodeLanguage?, spans: [CodeHighlightSpan]) {
    self.language = language
    self.spans = spans
  }
}

/// Pure, dependency-free syntax highlighting seam (ADR 0006 option D).
public protocol CodeHighlighter: Sendable {
  func highlight(_ text: String, maxCharacters: Int) -> CodeHighlightResult
}

/// Single-pass, O(n) tokenizer with zero regular expressions and zero
/// third-party dependencies (ADR 0006 option D).
///
/// Honors `maxCharacters` without scanning past the cap, checks
/// `Task.isCancelled` periodically, and returns `.none` whenever no language
/// matches with confidence.
public struct LightweightCodeHighlighter: CodeHighlighter, Sendable {
  public init() {}

  public func highlight(_ text: String, maxCharacters: Int = 20_000) -> CodeHighlightResult {
    guard maxCharacters > 0, !text.isEmpty, !Task.isCancelled else { return .none }
    let end =
      text.index(text.startIndex, offsetBy: maxCharacters, limitedBy: text.endIndex)
      ?? text.endIndex
    let slice = text[..<end]
    guard let language = Self.detectLanguage(in: slice) else { return .none }
    return CodeHighlightResult(language: language, spans: Self.scan(slice, language: language))
  }

  // MARK: - Language detection (bounded prefix)

  static func detectLanguage(in slice: Substring) -> CodeLanguage? {
    let probeEnd =
      slice.index(slice.startIndex, offsetBy: 2_000, limitedBy: slice.endIndex) ?? slice.endIndex
    let probe = slice[..<probeEnd]
    let trimmed = probe.drop(while: \.isWhitespace)
    guard !trimmed.isEmpty else { return nil }

    if trimmed.hasPrefix("#!") { return .shell }

    if (trimmed.hasPrefix("{") || trimmed.hasPrefix("["))
      && probe.contains("\":")
      && !probe.contains("func ")
      && !probe.contains("def ")
      && !probe.contains("const ")
    {
      return .json
    }

    var scores: [CodeLanguage: Int] = [:]
    func add(_ language: CodeLanguage, _ points: Int) {
      scores[language, default: 0] += points
    }

    // Swift signals
    if probe.contains("func ") && (probe.contains("{") || probe.contains("->")) { add(.swift, 3) }
    if probe.contains("guard ") && probe.contains("else") { add(.swift, 2) }
    if probe.contains("struct ") && probe.contains("{") { add(.swift, 2) }
    if (probe.contains("protocol ") || probe.contains("extension ")) && probe.contains("{") {
      add(.swift, 2)
    }
    if probe.contains("@MainActor") || probe.contains("@Observable")
      || probe.contains("import Foundation")
      || probe.contains("import SwiftUI")
    {
      add(.swift, 3)
    }
    if probe.contains("let ") && probe.contains(": ") { add(.swift, 1) }

    // Python signals
    if probe.contains("def ") && probe.contains(":") { add(.python, 3) }
    if probe.contains("elif ") { add(.python, 2) }
    if probe.contains("from ") && probe.contains(" import ") { add(.python, 2) }
    if probe.contains("lambda ") || probe.contains("__init__") { add(.python, 2) }
    if probe.contains("self.") { add(.python, 1) }
    if probe.contains("is None") || probe.contains("is not None") { add(.python, 2) }

    // JavaScript / TypeScript signals
    if probe.contains("const ") && (probe.contains("=") || probe.contains(":")) {
      add(.javascript, 2)
    }
    if probe.contains("function ") && probe.contains("(") { add(.javascript, 2) }
    if probe.contains("=>") { add(.javascript, 2) }
    if probe.contains("export default") || probe.contains("export const")
      || probe.contains("export function") || probe.contains("console.log")
    {
      add(.javascript, 2)
    }
    if probe.contains("interface ") && probe.contains("{") { add(.javascript, 2) }
    if probe.contains("===") || probe.contains("!==") { add(.javascript, 1) }

    // SQL signals (word-level, case-insensitive)
    let upper = probe.uppercased()
    let sqlStrong = [
      "SELECT ", "FROM ", "WHERE ", "INSERT INTO ", "CREATE TABLE ", "UPDATE ", "DELETE FROM ",
      "GROUP BY ", "ORDER BY ", "LEFT JOIN ", "INNER JOIN ",
    ]
    let sqlHits = sqlStrong.reduce(0) { $0 + (upper.contains($1) ? 1 : 0) }
    if sqlHits >= 2 { add(.sql, sqlHits + 1) }

    // Shell signals
    let shellMarkers = [
      "export ", "echo ", "curl ", "git ", "sudo ", "chmod ", " | grep", " | awk",
    ]
    let shellHits = shellMarkers.reduce(0) { $0 + (probe.contains($1) ? 1 : 0) }
    if shellHits >= 2 || (shellHits >= 1 && (probe.contains(" && ") || probe.contains(" | "))) {
      add(.shell, shellHits + 1)
    }

    // Deterministic tie-breaking in a fixed language order.
    let priority: [CodeLanguage] = [.swift, .python, .javascript, .sql, .shell, .json]
    var bestLanguage: CodeLanguage?
    var bestScore = 1
    for candidate in priority {
      let score = scores[candidate, default: 0]
      if score > bestScore {
        bestScore = score
        bestLanguage = candidate
      }
    }
    return bestLanguage
  }

  // MARK: - Single-pass O(n) scanner

  private static func scan(_ slice: Substring, language: CodeLanguage) -> [CodeHighlightSpan] {
    var spans: [CodeHighlightSpan] = []
    let keywords = Self.keywords(for: language)
    let supportsSlashComments = language == .swift || language == .javascript || language == .sql
    let supportsHashComments = language == .python || language == .shell
    let supportsDashComments = language == .sql
    let supportsSingleQuotes = language != .json && language != .swift
    let supportsBackticks = language == .javascript || language == .shell

    var index = slice.startIndex
    var steps = 0

    while index < slice.endIndex {
      steps &+= 1
      if steps & 1_023 == 0, Task.isCancelled { return [] }

      let ch = slice[index]
      let next = slice.index(after: index)

      // Line comments: //, #, --
      if supportsSlashComments, ch == "/", next < slice.endIndex, slice[next] == "/" {
        let end = advanceToLineEnd(slice, from: next)
        spans.append(CodeHighlightSpan(range: index..<end, kind: .comment))
        index = end
        continue
      }
      if supportsSlashComments, ch == "/", next < slice.endIndex, slice[next] == "*" {
        let end = advanceBlockComment(slice, from: slice.index(after: next))
        spans.append(CodeHighlightSpan(range: index..<end, kind: .comment))
        index = end
        continue
      }
      if supportsHashComments, ch == "#" {
        let end = advanceToLineEnd(slice, from: next)
        spans.append(CodeHighlightSpan(range: index..<end, kind: .comment))
        index = end
        continue
      }
      if supportsDashComments, ch == "-", next < slice.endIndex, slice[next] == "-" {
        let end = advanceToLineEnd(slice, from: next)
        spans.append(CodeHighlightSpan(range: index..<end, kind: .comment))
        index = end
        continue
      }

      // Strings: "...", '...', `...`
      if ch == "\""
        || (supportsSingleQuotes && ch == "'")
        || (supportsBackticks && ch == "`")
      {
        let end = advanceQuoted(slice, from: next, quote: ch)
        spans.append(CodeHighlightSpan(range: index..<end, kind: .string))
        index = end
        continue
      }

      // Numbers
      if ch.isASCII, ch.isNumber {
        let end = advanceNumber(slice, from: next)
        spans.append(CodeHighlightSpan(range: index..<end, kind: .number))
        index = end
        continue
      }

      // Identifiers & keywords
      if isIdentifierStart(ch) {
        var end = next
        while end < slice.endIndex, isIdentifierPart(slice[end]) {
          end = slice.index(after: end)
        }
        let word = slice[index..<end]
        let lookup = language == .sql ? word.uppercased() : String(word)
        if keywords.contains(lookup) {
          spans.append(CodeHighlightSpan(range: index..<end, kind: .keyword))
        }
        index = end
        continue
      }

      index = next
    }

    return spans
  }

  private static func advanceToLineEnd(_ slice: Substring, from start: String.Index) -> String.Index
  {
    var index = start
    while index < slice.endIndex, !slice[index].isNewline {
      index = slice.index(after: index)
    }
    return index
  }

  private static func advanceBlockComment(_ slice: Substring, from start: String.Index)
    -> String.Index
  {
    var index = start
    while index < slice.endIndex {
      let next = slice.index(after: index)
      if slice[index] == "*", next < slice.endIndex, slice[next] == "/" {
        return slice.index(after: next)
      }
      index = next
    }
    return slice.endIndex
  }

  private static func advanceQuoted(
    _ slice: Substring, from start: String.Index, quote: Character
  ) -> String.Index {
    var index = start
    while index < slice.endIndex {
      let ch = slice[index]
      let next = slice.index(after: index)
      if ch == "\\", next < slice.endIndex {
        index = slice.index(after: next)
        continue
      }
      if ch == quote { return next }
      if ch.isNewline, quote != "`" { return index }
      index = next
    }
    return slice.endIndex
  }

  private static func advanceNumber(_ slice: Substring, from start: String.Index) -> String.Index {
    var index = start
    while index < slice.endIndex {
      let ch = slice[index]
      if ch.isASCII && (ch.isHexDigit || ch == "_" || ch == "." || ch == "x" || ch == "X") {
        index = slice.index(after: index)
      } else {
        break
      }
    }
    return index
  }

  private static func isIdentifierStart(_ ch: Character) -> Bool {
    ch.isASCII && (ch.isLetter || ch == "_" || ch == "@")
  }

  private static func isIdentifierPart(_ ch: Character) -> Bool {
    ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")
  }

  private static func keywords(for language: CodeLanguage) -> Set<String> {
    switch language {
    case .json:
      ["true", "false", "null"]
    case .swift:
      [
        "import", "struct", "class", "enum", "protocol", "extension", "actor", "func", "init",
        "let", "var", "if", "else", "guard", "switch", "case", "default", "for", "in", "while",
        "return", "throw", "throws", "try", "catch", "do", "async", "await", "public", "private",
        "internal", "fileprivate", "static", "final", "self", "Self", "nil", "true", "false",
        "some", "any", "where", "@MainActor", "@Observable", "@State", "@Binding",
      ]
    case .javascript:
      [
        "import", "export", "from", "default", "const", "let", "var", "function", "return", "if",
        "else", "switch", "case", "for", "while", "of", "in", "class", "extends", "new", "try",
        "catch", "finally", "throw", "async", "await", "type", "interface", "enum", "true",
        "false", "null", "undefined", "this",
      ]
    case .python:
      [
        "import", "from", "as", "def", "class", "return", "if", "elif", "else", "for", "in",
        "while", "try", "except", "finally", "raise", "with", "yield", "lambda", "async", "await",
        "pass", "break", "continue", "and", "or", "not", "is", "True", "False", "None", "self",
      ]
    case .sql:
      [
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE",
        "CREATE", "TABLE", "INDEX", "DROP", "ALTER", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER",
        "ON", "AND", "OR", "NOT", "NULL", "IS", "IN", "AS", "ORDER", "BY", "GROUP", "HAVING",
        "LIMIT", "OFFSET", "DISTINCT", "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "UNION",
      ]
    case .shell:
      [
        "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "case", "esac",
        "function", "export", "local", "return", "exit", "set", "echo", "cd", "true", "false",
      ]
    }
  }
}
