import ClipDomain
import Foundation

public struct SearchParseContext: Sendable {
  public let now: Date
  public let calendar: Calendar

  public init(now: Date, calendar: Calendar) {
    self.now = now
    self.calendar = calendar
  }
}

public enum SearchQueryError: Error, Equatable, Sendable {
  case unterminatedQuote
  case missingFilterValue(String)
  case invalidDate(filter: String, value: String)
  case unsupportedContentType(String)
  case unsupportedFilter(name: String, value: String)
}

public struct SearchQueryParser: Sendable {
  /// The names `parse` reads as filters; each is handled in its `switch`.
  static let filterNames: Set<String> = ["app", "type", "is", "after", "before", "tag", "has"]

  public init() {}

  /// Extracts deduplicated free-text terms and quoted phrases for UI match
  /// highlighting using the exact same tokenizer as `parse`, while tolerating
  /// in-progress typing (such as an unclosed quote or trailing filter prefix).
  /// Pass `stripFilters: false` for scopes without structured `key:value` filters.
  public func highlightTerms(from input: String, stripFilters: Bool = true) -> [String] {
    guard let tokens = try? tokenize(input, allowUnterminatedQuote: true) else { return [] }
    var terms: [String] = []
    var seen: Set<String> = []
    for token in tokens {
      if stripFilters, !token.isPhrase, Self.splitFilter(token.value) != nil { continue }
      let candidate = token.value
      guard !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
      let key = candidate.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
      if seen.insert(key).inserted {
        terms.append(candidate)
      }
    }
    return terms
  }

  public func parse(_ input: String, context: SearchParseContext) throws -> SearchQuery {
    let tokens = try tokenize(input)
    var text: [SearchTextClause] = []
    var filters: [SearchFilter] = []

    for token in tokens {
      if token.isPhrase {
        text.append(.phrase(token.value))
        continue
      }

      guard let (name, value) = Self.splitFilter(token.value) else {
        text.append(.term(token.value))
        continue
      }

      guard !value.isEmpty else {
        throw SearchQueryError.missingFilterValue(name)
      }

      switch name {
      case "app":
        filters.append(.application(value))
      case "type":
        guard let contentType = SearchContentType(rawValue: value.lowercased()) else {
          throw SearchQueryError.unsupportedContentType(value)
        }
        filters.append(.contentType(contentType))
      case "is":
        switch value.lowercased() {
        case "pinned": filters.append(.pinned)
        case "favorite": filters.append(.favorite)
        default:
          throw SearchQueryError.unsupportedFilter(name: name, value: value)
        }
      case "after":
        filters.append(.after(try parseDate(value, filter: name, context: context)))
      case "before":
        filters.append(.before(try parseDate(value, filter: name, context: context)))
      case "tag":
        filters.append(.tag(value))
      case "has" where value.lowercased() == "ocr":
        filters.append(.hasOCR)
      default:
        throw SearchQueryError.unsupportedFilter(name: name, value: value)
      }
    }

    return SearchQuery(text: text, filters: filters)
  }

  /// Only a recognized filter name without `//` makes a filter; any other
  /// word with a colon is free text (`https://`, a time, `std::vector`).
  private static func splitFilter(_ tokenValue: String) -> (name: String, value: String)? {
    guard let separator = tokenValue.firstIndex(of: ":") else { return nil }
    let name = String(tokenValue[..<separator]).lowercased()
    let value = String(tokenValue[tokenValue.index(after: separator)...])
    guard filterNames.contains(name), !value.hasPrefix("//") else { return nil }
    return (name, value)
  }

  private func parseDate(
    _ value: String,
    filter: String,
    context: SearchParseContext
  ) throws -> Date {
    if value.lowercased() == "today" {
      return context.calendar.startOfDay(for: context.now)
    }

    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3,
      let year = Int(parts[0]),
      let month = Int(parts[1]),
      let day = Int(parts[2])
    else {
      throw SearchQueryError.invalidDate(filter: filter, value: value)
    }

    var components = DateComponents()
    components.calendar = context.calendar
    components.timeZone = context.calendar.timeZone
    components.year = year
    components.month = month
    components.day = day

    guard let date = context.calendar.date(from: components) else {
      throw SearchQueryError.invalidDate(filter: filter, value: value)
    }
    let result = context.calendar.dateComponents([.year, .month, .day], from: date)
    guard result.year == year, result.month == month, result.day == day else {
      throw SearchQueryError.invalidDate(filter: filter, value: value)
    }
    return date
  }

  private func tokenize(_ input: String, allowUnterminatedQuote: Bool = false) throws -> [Token] {
    var tokens: [Token] = []
    var value = ""
    var isInsideQuote = false
    var quoteStartedAtTokenStart = false
    var isEscaping = false

    func appendToken() {
      guard !value.isEmpty else { return }
      tokens.append(Token(value: value, isPhrase: quoteStartedAtTokenStart))
      value.removeAll(keepingCapacity: true)
      quoteStartedAtTokenStart = false
    }

    for character in input {
      if isEscaping {
        value.append(character)
        isEscaping = false
      } else if character == "\\" && isInsideQuote {
        isEscaping = true
      } else if character == "\"" {
        if !isInsideQuote {
          quoteStartedAtTokenStart = value.isEmpty
        }
        isInsideQuote.toggle()
      } else if character.isWhitespace && !isInsideQuote {
        appendToken()
      } else {
        value.append(character)
      }
    }

    if isInsideQuote, !allowUnterminatedQuote {
      throw SearchQueryError.unterminatedQuote
    }
    if isEscaping {
      value.append("\\")
    }
    appendToken()
    return tokens
  }
}

private struct Token {
  let value: String
  let isPhrase: Bool
}
