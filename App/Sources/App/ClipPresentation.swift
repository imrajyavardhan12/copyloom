import AppKit
import ClipDomain
import ClipTransforms
import LibraryFeature
import SwiftUI

/// Presentation pieces shared by Quick Paste and the Library, so a clip looks
/// like the same thing everywhere.

extension ClipKind {
  var displayName: String {
    switch self {
    case .text: "Text"
    case .link: "Link"
    case .image: "Image"
    case .code: "Code"
    case .color: "Color"
    case .file: "File"
    }
  }
}

/// Shared 60-second clock for relative clip ages. Replaces per-row
/// `TimelineView`s so unhiding the panel wakes zero timers and only `ClipAgeText`
/// leaves re-render once per minute while visible.
@MainActor
@Observable
final class MinuteClock {
  private(set) var now = Date()
  @ObservationIgnored private var task: Task<Void, Never>?

  func setActive(_ active: Bool) {
    if active {
      let current = Date()
      if current.timeIntervalSince(now) >= 15 { now = current }
      guard task == nil else { return }
      task = Task { [weak self] in
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(60))
          guard !Task.isCancelled, let self else { return }
          self.now = Date()
        }
      }
    } else {
      task?.cancel()
      task = nil
    }
  }
}

/// Compact age ("11m") backed by a shared `MinuteClock` so list rows stay
/// cheap to mount and unhide while timestamps still advance once a minute.
struct ClipAgeText: View {
  enum Style { case compact, spoken }

  let date: Date
  var style: Style = .compact
  let clock: MinuteClock

  var body: some View {
    let now = clock.now
    switch style {
    case .compact:
      Text(ClipAge.text(from: date, now: now))
        .help(date.formatted(date: .abbreviated, time: .shortened))
        .accessibilityLabel(ClipAge.spokenText(from: date, now: now))
    case .spoken:
      Text(ClipAge.spokenText(from: date, now: now))
        .help(date.formatted(date: .abbreviated, time: .shortened))
    }
  }
}

/// One quiet visual language for both surfaces: selection is a neutral wash
/// rather than an accent slab, the accent is kept for focus, and secondary
/// information steps down through `.secondary` and `.tertiary` instead of
/// extra colors or boxes.
enum ClipStyle {
  static let rowRadius: CGFloat = 8
  static let cardRadius: CGFloat = 12

  /// Selected row or card background. Neutral so it works over any material
  /// in light and dark; contrast stays with the primary text color.
  static let selection = Color.primary.opacity(0.08)
  static let hairline = Color.primary.opacity(0.08)
}

/// Kind icon for list rows. Images resolve thumbnails; recognized HEX, RGB
/// and HSL color literals share the transform parser and show their swatch.
struct KindBadge: View {
  let clip: ClipSummary
  let loadThumbnail: @MainActor @Sendable () async -> NSImage?
  let isSelected: Bool

  var body: some View {
    Group {
      switch clip.kind {
      case .image:
        ClipThumbnail(load: loadThumbnail, isSelected: isSelected)
      case .code:
        badge("chevron.left.forwardslash.chevron.right")
      case .color:
        if let swatch = Color(clipColor: clip.text) {
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(swatch)
            .overlay {
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(.primary.opacity(0.15), lineWidth: 1)
            }
            .frame(width: 28, height: 28)
        } else {
          badge("paintpalette")
        }
      case .file:
        badge("doc.fill")
      case .link:
        badge("link")
      case .text:
        badge("text.alignleft")
      }
    }
    .frame(width: 28, height: 28)
    .accessibilityHidden(true)
  }

  /// A bare monochrome glyph: the kind is information, not decoration, so it
  /// gets no tinted tile and no accent color.
  private func badge(_ systemName: String) -> some View {
    Image(systemName: systemName)
      .font(.system(size: 14, weight: .regular))
      .foregroundStyle(isSelected ? Color.primary : Color.secondary)
      .frame(width: 28, height: 28)
  }
}

extension Color {
  /// One parser for row, card and inspector swatches, matching transforms.
  init?(clipColor: String) {
    guard let components = ClipColorComponents(text: clipColor) else { return nil }
    self.init(
      .sRGB, red: components.red, green: components.green, blue: components.blue,
      opacity: components.alpha)
  }
}

/// Process-lifetime cache of macOS application icons keyed by bundle ID,
/// avoiding LaunchServices lookups inside SwiftUI `body`.
@MainActor
enum AppIconCache {
  private static var cache: [String: NSImage?] = [:]

  static func icon(forBundleIdentifier bundleID: String?) -> NSImage? {
    guard let bundleID, !bundleID.isEmpty else { return nil }
    let key = bundleID.lowercased()
    if let cached = cache[key] { return cached }
    let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map {
      NSWorkspace.shared.icon(forFile: $0.path)
    }
    cache[key] = icon
    return icon
  }
}

/// Source application icon + display name, shared by list rows, cards and the inspector.
struct SourceAppLabel: View {
  let source: ClipSource?
  var iconSize: CGFloat = 13
  var trailingSeparator = false

  var body: some View {
    if let name = source?.applicationName ?? source?.bundleIdentifier {
      HStack(spacing: 4) {
        if let icon = AppIconCache.icon(forBundleIdentifier: source?.bundleIdentifier) {
          Image(nsImage: icon)
            .resizable()
            .frame(width: iconSize, height: iconSize)
            .accessibilityHidden(true)
        }
        Text(name)
          .lineLimit(1)
        if trailingSeparator {
          Text("·")
        }
      }
    }
  }
}

/// Quiet rounded keycap + label for shortcut footers.
struct KeycapHint: View {
  let keys: String
  let label: String
  var emphasized = false

  var body: some View {
    HStack(spacing: 4) {
      Text(keys)
        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
        .foregroundStyle(emphasized ? Color.primary : Color.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(
          Color.primary.opacity(emphasized ? 0.1 : 0.06),
          in: RoundedRectangle(cornerRadius: 4, style: .continuous)
        )
        .overlay {
          RoundedRectangle(cornerRadius: 4, style: .continuous)
            .strokeBorder(ClipStyle.hairline, lineWidth: 0.5)
        }
      Text(label)
        .fontWeight(emphasized ? .medium : .regular)
        .foregroundStyle(emphasized ? Color.primary : Color.secondary)
    }
  }
}

/// Subtle checkerboard behind images so transparent PNGs stay legible in both appearances.
struct CheckerboardBackdrop: View {
  var tileSize: CGFloat = 8

  var body: some View {
    Canvas { context, size in
      let cols = Int(ceil(size.width / tileSize))
      let rows = Int(ceil(size.height / tileSize))
      let tint = GraphicsContext.Shading.color(.primary.opacity(0.05))
      for row in 0..<rows {
        for col in 0..<cols where (row + col).isMultiple(of: 2) {
          let rect = CGRect(
            x: CGFloat(col) * tileSize, y: CGFloat(row) * tileSize,
            width: tileSize, height: tileSize)
          context.fill(Path(rect), with: tint)
        }
      }
    }
  }
}

/// Applies case- and diacritic-insensitive match highlights onto an existing
/// `AttributedString` without replacing foreground colors (so syntax tinting
/// stays intact). Searches on `plainText` directly to avoid quadratic substring
/// copies and splits the highlight budget across terms so common words cannot
/// starve later terms.
nonisolated func applyingSearchHighlights(
  to attributed: AttributedString,
  plainText: String,
  terms: [String],
  emphasize: Bool = false,
  maxHighlights: Int = 200
) -> AttributedString {
  guard !terms.isEmpty else { return attributed }
  var result = attributed
  let perTermLimit = max(1, maxHighlights / terms.count)
  for term in terms {
    guard !term.isEmpty else { continue }
    var searchStart = plainText.startIndex
    var matchedForTerm = 0
    while matchedForTerm < perTermLimit,
      searchStart < plainText.endIndex,
      let range = plainText.range(
        of: term, options: [.caseInsensitive, .diacriticInsensitive],
        range: searchStart..<plainText.endIndex)
    {
      guard !range.isEmpty else { break }
      if let lower = AttributedString.Index(range.lowerBound, within: result),
        let upper = AttributedString.Index(range.upperBound, within: result),
        lower < upper
      {
        if emphasize {
          result[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }
        result[lower..<upper].backgroundColor = Color.accentColor.opacity(emphasize ? 0.16 : 0.22)
        matchedForTerm += 1
      }
      searchStart = range.upperBound
    }
  }
  return result
}

/// Renders plain `Text` when no search terms are active, avoiding
/// `AttributedString` overhead during normal browsing, and applies subtle
/// match highlights when searching.
struct HighlightedText: View {
  let text: String
  let terms: [String]
  var emphasize: Bool = false

  var body: some View {
    if terms.isEmpty {
      Text(text)
    } else {
      Text(
        applyingSearchHighlights(
          to: AttributedString(text), plainText: text, terms: terms, emphasize: emphasize))
    }
  }
}

/// Applies quiet, semantic syntax tinting (ADR 0006 option D) without altering
/// a single character of the plain text so VoiceOver reads it unchanged.
nonisolated func highlightedCode(_ text: String, result: CodeHighlightResult) -> AttributedString {
  var attributed = AttributedString(text)
  for span in result.spans {
    guard let lower = AttributedString.Index(span.range.lowerBound, within: attributed),
      let upper = AttributedString.Index(span.range.upperBound, within: attributed)
    else {
      continue
    }
    switch span.kind {
    case .comment:
      attributed[lower..<upper].foregroundColor = .secondary
    case .string:
      attributed[lower..<upper].foregroundColor = .teal
    case .keyword:
      attributed[lower..<upper].foregroundColor = .indigo
    case .number:
      attributed[lower..<upper].foregroundColor = .orange
    }
  }
  return attributed
}
