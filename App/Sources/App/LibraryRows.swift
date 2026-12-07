import ClipDomain
import LibraryFeature
import SwiftUI

struct LibraryRow: View {
  let model: LibraryModel
  let clip: ClipSummary
  let isSelected: Bool
  let highlightTerms: [String]
  let shortcutIndex: Int?
  let minuteClock: MinuteClock

  var body: some View {
    HStack(spacing: 10) {
      KindBadge(
        clip: clip,
        loadThumbnail: { await model.loadThumbnail(for: clip) },
        isSelected: isSelected
      )
      VStack(alignment: .leading, spacing: 3) {
        HighlightedText(
          text: ClipSnippet.rowTitle(for: clip), terms: highlightTerms, emphasize: true
        )
        .font(.system(size: 13.5, design: clip.kind == .code ? .monospaced : .default))
        .lineLimit(2)
        HStack(spacing: 5) {
          SourceAppLabel(source: clip.source, trailingSeparator: true)
          ClipAgeText(date: clip.lastSeenAt, clock: minuteClock)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
      }
      Spacer(minLength: 4)
      // Monochrome flags, as in Quick Paste: the glyph shapes already differ.
      if clip.isFavorite {
        Image(systemName: "star.fill")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .accessibilityLabel("Favorite")
      }
      if clip.isPinned {
        Image(systemName: "pin.fill")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .accessibilityLabel("Pinned")
      }
      if let shortcutIndex {
        Text("⌘\(shortcutIndex)")
          .font(.system(size: 10.5, weight: .regular).monospacedDigit())
          .foregroundStyle(.tertiary)
          .frame(minWidth: 20, alignment: .trailing)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, 3)
    .accessibilityElement(children: .combine)
    .onDrag { LibraryView.dragProvider(for: clip) }
  }
}

struct LibraryCard: View {
  let model: LibraryModel
  let clip: ClipSummary
  let isSelected: Bool
  let highlightTerms: [String]
  let minuteClock: MinuteClock

  /// One content height for every kind, so grid rows stay aligned.
  private static let contentHeight: CGFloat = 110

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if clip.kind == .image {
        ClipThumbnail(
          load: { await model.loadThumbnail(for: clip) },
          isSelected: false,
          style: .fill(height: Self.contentHeight)
        )
      } else if clip.kind == .color, let swatch = Color(clipColor: clip.text) {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(swatch)
          .frame(maxWidth: .infinity)
          .frame(height: Self.contentHeight)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Color, \(String(clip.text.prefix(200)))")
          .accessibilityIdentifier("clip.color.swatch")
      } else {
        HighlightedText(
          text: ClipSnippet.rowTitle(for: clip, maxCharacters: 200),
          terms: highlightTerms,
          emphasize: true
        )
        .font(.system(.body, design: clip.kind == .code ? .monospaced : .default))
        .lineLimit(5)
        .frame(
          maxWidth: .infinity, minHeight: Self.contentHeight, maxHeight: Self.contentHeight,
          alignment: .topLeading)
      }
      HStack(spacing: 5) {
        SourceAppLabel(source: clip.source, iconSize: 12, trailingSeparator: true)
        ClipAgeText(date: clip.lastSeenAt, clock: minuteClock)
        Spacer()
        if clip.isFavorite {
          Image(systemName: "star.fill").font(.system(size: 10))
        }
        if clip.isPinned {
          Image(systemName: "pin.fill").font(.system(size: 10))
        }
      }
      .font(.system(size: 11.5))
      .foregroundStyle(.secondary)
    }
    .padding(12)
    // A quiet tint with no border; only the selected card gets an outline, so
    // the outline means "selected" and nothing else.
    .background(
      isSelected ? ClipStyle.selection : Color.primary.opacity(0.04),
      in: RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous)
    )
    .overlay {
      if isSelected {
        RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous)
          .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1)
      }
    }
    .onDrag { LibraryView.dragProvider(for: clip) }
  }
}

struct SnippetRow: View {
  let snippet: Snippet
  let isSelected: Bool
  let highlightTerms: [String]
  let shortcutIndex: Int?

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: snippet.isCode ? "chevron.left.forwardslash.chevron.right" : "text.insert")
        .font(.system(size: 14, weight: .regular))
        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          HighlightedText(text: snippet.title, terms: highlightTerms, emphasize: true)
            .font(.system(size: 13.5, weight: .medium))
            .lineLimit(1)
          if let keyword = snippet.keyword {
            HighlightedText(text: keyword, terms: highlightTerms, emphasize: true)
              .font(.system(size: 11, design: .monospaced))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Color.primary.opacity(0.06), in: Capsule())
              .lineLimit(1)
          }
        }
        HighlightedText(
          text: snippet.body
            .prefix(200)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " "),
          terms: highlightTerms,
          emphasize: true
        )
        .font(.system(size: 11.5, design: snippet.isCode ? .monospaced : .default))
        .foregroundStyle(.secondary)
        .lineLimit(1)
      }
      Spacer(minLength: 4)
      if let shortcutIndex {
        Text("⌘\(shortcutIndex)")
          .font(.system(size: 10.5, weight: .regular).monospacedDigit())
          .foregroundStyle(.tertiary)
          .frame(minWidth: 20, alignment: .trailing)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, 3)
    .accessibilityElement(children: .combine)
  }
}
