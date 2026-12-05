import Foundation

/// Compact, scannable row text and search-highlight terms for list views.
///
/// Scans only a bounded prefix of each clip so megabyte text rows stay O(1),
/// trims leading whitespace/indentation, and formats links and file paths so
/// the identifying part is visible in narrow rows.
public enum ClipSnippet {
  private static let filterNames: Set<String> = [
    "app", "type", "is", "after", "before", "tag", "has",
  ]

  public static func rowTitle(for clip: ClipSummary, maxCharacters: Int = 140) -> String {
    switch clip.kind {
    case .image:
      return "Image"
    case .file:
      return fileTitle(clip.text, maxCharacters: maxCharacters)
    case .link:
      return linkTitle(clip.text, maxCharacters: maxCharacters)
    case .text, .code, .color:
      return collapsed(clip.text, maxCharacters: maxCharacters)
    }
  }

  /// Plain words and quoted phrases from a search query, skipping structured
  /// filter tokens (`app:Safari`, `type:code`, …) so only text terms highlight.
  public static func highlightTerms(from query: String) -> [String] {
    var terms: [String] = []
    var current = ""
    var inQuotes = false

    func flush(quoted: Bool) {
      let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
      current.removeAll(keepingCapacity: true)
      guard !trimmed.isEmpty else { return }
      if !quoted, let colon = trimmed.firstIndex(of: ":") {
        let name = trimmed[..<colon].lowercased()
        let value = trimmed[trimmed.index(after: colon)...]
        if filterNames.contains(name), !value.hasPrefix("//") { return }
      }
      terms.append(trimmed)
    }

    for character in query {
      if character == "\"" {
        flush(quoted: inQuotes)
        inQuotes.toggle()
      } else if character.isWhitespace, !inQuotes {
        flush(quoted: false)
      } else {
        current.append(character)
      }
    }
    flush(quoted: inQuotes)
    return terms
  }

  private static func fileTitle(_ text: String, maxCharacters: Int) -> String {
    let lines = text.prefix(2_048)
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard let first = lines.first else { return collapsed(text, maxCharacters: maxCharacters) }
    let normalized =
      first.lowercased().hasPrefix("file://")
      ? (URL(string: first)?.lastPathComponent ?? first)
      : URL(fileURLWithPath: first).lastPathComponent
    let name = normalized.isEmpty ? first : normalized
    let label = lines.count > 1 ? "\(name) (+\(lines.count - 1))" : name
    return String(label.prefix(maxCharacters))
  }

  private static func linkTitle(_ text: String, maxCharacters: Int) -> String {
    var display = text.prefix(512).trimmingCharacters(in: .whitespacesAndNewlines)
    for prefix in ["https://www.", "http://www.", "https://", "http://"] {
      if display.lowercased().hasPrefix(prefix) {
        display.removeFirst(prefix.count)
        break
      }
    }
    while display.hasSuffix("/") { display.removeLast() }
    return display.isEmpty
      ? collapsed(text, maxCharacters: maxCharacters)
      : String(display.prefix(maxCharacters))
  }

  private static func collapsed(_ text: String, maxCharacters: Int) -> String {
    var result = ""
    result.reserveCapacity(min(maxCharacters, 160))
    var pendingSpace = false
    // Inspect at most 4x the cap so deeply indented code still yields a full line.
    for character in text.prefix(maxCharacters * 4) {
      if character.isWhitespace || character.isNewline {
        pendingSpace = !result.isEmpty
        continue
      }
      if pendingSpace {
        result.append(" ")
        pendingSpace = false
        if result.count >= maxCharacters { break }
      }
      result.append(character)
      if result.count >= maxCharacters { break }
    }
    return result
  }
}
