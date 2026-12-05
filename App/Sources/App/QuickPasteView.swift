import AppKit
import ClipDomain
import QuickPasteFeature
import SwiftUI

struct QuickPasteView: View {
  @Bindable var model: QuickPasteModel
  @State private var query = ""
  @State private var searchTask: Task<Void, Never>?
  @FocusState private var searchFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static let cornerRadius: CGFloat = 24

  var body: some View {
    VStack(spacing: 0) {
      searchHeader
      Divider()
      results
      Divider()
      footer
    }
    .frame(width: 680, height: 460)
    .glassSurface(cornerRadius: Self.cornerRadius)
    .onAppear {
      searchFocused = true
      Task { await model.loadRecent() }
    }
    .onChange(of: model.openRevision) {
      searchTask?.cancel()
      query = ""
      searchFocused = true
      Task { await model.loadRecent() }
    }
    .onDisappear {
      searchTask?.cancel()
    }
    .onChange(of: query) { _, newValue in
      searchTask?.cancel()
      searchTask = Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(40))
        guard !Task.isCancelled else { return }
        await model.search(newValue)
      }
    }
  }

  private var searchHeader: some View {
    HStack(spacing: 12) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 15, weight: .regular))
        .foregroundStyle(.secondary)
      TextField("Search copied text, links, or app:Safari", text: $query)
        .textFieldStyle(.plain)
        .font(.system(size: 18, weight: .regular))
        .focused($searchFocused)
        .accessibilityLabel("Search clipboard history")
      if model.isLoading {
        ProgressView()
          .controlSize(.small)
      } else if !query.isEmpty {
        Button {
          query = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, 20)
    .frame(height: 56)
  }

  @ViewBuilder
  private var results: some View {
    if let errorMessage = model.errorMessage {
      ContentUnavailableView(
        "Search unavailable",
        systemImage: "exclamationmark.magnifyingglass",
        description: Text(errorMessage)
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if model.items.isEmpty && !model.isLoading {
      ContentUnavailableView(
        query.isEmpty ? "No clips yet" : "No matches",
        systemImage: query.isEmpty ? "clipboard" : "magnifyingglass",
        description: Text(
          query.isEmpty
            ? "Enable capture and copy some non-sensitive text."
            : "Try fewer words or a filter such as app:Safari."
        )
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 2) {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, clip in
              QuickPasteRow(
                model: model,
                clip: clip,
                index: index,
                isSelected: model.selectedIndex == index,
                query: query
              )
              .id(clip.id)
              .contentShape(Rectangle())
              .onTapGesture(count: 2) {
                Task { await model.activate(index: index) }
              }
              .onTapGesture {
                model.select(index: index)
              }
            }
          }
          .padding(8)
        }
        .onChange(of: model.selectedIndex) { _, newIndex in
          guard model.items.indices.contains(newIndex) else { return }
          let scroll = {
            proxy.scrollTo(model.items[newIndex].id, anchor: .center)
          }
          if reduceMotion {
            scroll()
          } else {
            withAnimation(.easeOut(duration: 0.12), scroll)
          }
        }
      }
    }
  }

  private var footer: some View {
    HStack(spacing: 12) {
      KeycapHint(keys: "↩", label: "Paste", emphasized: true)
      KeycapHint(keys: "⌘↩", label: "Copy")
      if let queued = model.pasteQueue?.count, queued > 0 {
        Text("\(queued) queued · ⌃⌥V")
          .monospacedDigit()
          .accessibilityLabel(
            "\(queued) \(queued == 1 ? "clip" : "clips") in the Paste Queue. Control-Option-V pastes the next one."
          )
      }
      Spacer()
      KeycapHint(keys: "⇧↩", label: "Queue")
      KeycapHint(keys: "⌘P", label: "Pin")
      KeycapHint(keys: "⌘F", label: "Favorite")
      KeycapHint(keys: "⌥⌫", label: "Delete")
    }
    .font(.system(size: 11.5))
    .foregroundStyle(.secondary)
    .padding(.horizontal, 18)
    .frame(height: 36)
  }
}

private struct QuickPasteRow: View {
  let model: QuickPasteModel
  let clip: ClipSummary
  let index: Int
  let isSelected: Bool
  let query: String

  var body: some View {
    HStack(spacing: 12) {
      KindBadge(
        clip: clip,
        loadThumbnail: { await model.loadThumbnail(for: clip) },
        isSelected: isSelected
      )

      VStack(alignment: .leading, spacing: 4) {
        Text(highlightedSnippet(ClipSnippet.rowTitle(for: clip), matching: query))
          .font(
            .system(size: 14, weight: .regular, design: clip.kind == .code ? .monospaced : .default)
          )
          .lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)

        HStack(spacing: 6) {
          SourceAppLabel(source: clip.source)
          ClipAgeText(date: clip.lastSeenAt)
          if clip.copyCount > 1 {
            Text("Copied \(clip.copyCount)×")
          }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
      }

      // Flags are monochrome: the glyph shapes already differ, and a lone
      // yellow star would be the only color in the list.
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

      if index < 9 {
        Text("⌘\(index + 1)")
          .font(.system(size: 11.5).monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .foregroundStyle(Color.primary)
    .background(
      isSelected ? ClipStyle.selection : Color.clear,
      in: RoundedRectangle(cornerRadius: ClipStyle.rowRadius, style: .continuous)
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(accessibilityLabel)
    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
  }

  private var accessibilityLabel: String {
    let source = clip.source?.applicationName ?? clip.source?.bundleIdentifier ?? "unknown app"
    let prefix = clip.isFavorite ? "Favorite " : ""
    if clip.kind == .image { return "\(prefix)image from \(source)" }
    return
      "\(prefix)\(clip.kind.displayName) from \(source): \(ClipSnippet.rowTitle(for: clip, maxCharacters: 240))"
  }
}
