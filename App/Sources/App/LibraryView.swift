import AppKit
import ClipDomain
import ClipTransforms
import LibraryFeature
import QuickLookThumbnailing
import QuickPasteFeature
import SwiftUI
import UniformTypeIdentifiers
import os

struct LibraryView: View {
  @Bindable var model: LibraryModel
  var onToggleCollectMode: (() -> Void)? = nil
  @Environment(PasteQueueModel.self) private var pasteQueue: PasteQueueModel?
  @State private var query = ""
  @State private var minuteClock = MinuteClock()
  @State private var sheet: LibrarySheet?
  @State private var sheetName = ""
  @State private var sheetQuery = ""

  var body: some View {
    NavigationSplitView {
      List(selection: targetSelection) {
        Section("Library") {
          ForEach(LibrarySection.allCases) { section in
            Label(section.title, systemImage: section.systemImage)
              .tag(LibraryTarget.section(section))
          }
        }
        Section("Collections") {
          ForEach(model.collections) { collection in
            CollectionDropRow(model: model, collection: collection)
          }
          Button("New Collection") {
            sheetName = ""
            sheet = .newCollection
          }
          .buttonStyle(.link)
        }
        Section("Smart Collections") {
          ForEach(model.smartQueries) { smart in
            Label(smart.name, systemImage: "sparkle.magnifyingglass")
              .tag(LibraryTarget.smart(smart.id))
              .contextMenu {
                Button("Rename") {
                  sheetName = smart.name
                  sheet = .renameSmart(smart.id)
                }
                Button("Delete", role: .destructive) {
                  Task { await model.deleteSmartQuery(id: smart.id) }
                }
              }
          }
          Button("New Smart Collection") {
            sheetName = ""
            sheetQuery = ""
            sheet = .newSmart
          }
          .buttonStyle(.link)
        }
      }
      .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 280)
    } content: {
      VStack(spacing: 0) {
        contentList
        FilterSuggestionBar(query: $query)
        if model.pendingDelete != nil {
          UndoDeleteBar(model: model)
        }
        if model.acceptsDelivery {
          SurfaceHint(
            model: model, pasteQueue: pasteQueue, onToggleCollectMode: onToggleCollectMode)
        }
      }
      .navigationSplitViewColumnWidth(min: 300, ideal: 400, max: 560)
      .navigationTitle(model.title)
      .navigationSubtitle(resultCountSubtitle)
      .toolbar {
        Menu {
          Button("New Collection") {
            sheetName = ""
            sheet = .newCollection
          }
          Button("New Smart Collection") {
            sheetName = ""
            sheetQuery = ""
            sheet = .newSmart
          }
        } label: {
          Label("New collection", systemImage: "plus")
        }
        if model.exportState == .running {
          HStack(spacing: 6) {
            ProgressView()
              .controlSize(.small)
            Button("Cancel Export") { model.cancelExport() }
          }
        }
        if model.isLoading && model.items.isEmpty {
          ProgressView()
            .controlSize(.small)
        }
        importProgress
        Menu {
          Button("Export Library…") { LibraryExportFlow.start(model: model) }
            .disabled(model.exportState == .running)
          Button("Import Library…") { LibraryImportFlow.start(model: model) }
            .disabled(importIsBusy)
        } label: {
          Label("More", systemImage: "ellipsis.circle")
        }
        Picker("Density", selection: densitySelection) {
          Text("List").tag(LibraryDensity.list)
          Text("Cards").tag(LibraryDensity.cards)
        }
        .pickerStyle(.segmented)
      }
    } detail: {
      InspectorView(
        model: model, highlightTerms: model.settledHighlightTerms, minuteClock: minuteClock)
    }
    // Search lives in the toolbar: on macOS 26 the toolbar's scroll-edge blur covers a custom
    // header at the top of the column and leaves the field a smudge.
    .searchable(text: $query, placement: .toolbar, prompt: "Search clips")
    .onReceive(NotificationCenter.default.publisher(for: .editCollection)) { note in
      guard let id = note.object as? UUID,
        let collection = model.collections.first(where: { $0.id == id })
      else {
        return
      }
      sheetName = collection.name
      sheet = .renameCollection(id)
    }
    .onReceive(NotificationCenter.default.publisher(for: .applySearchQuery)) { note in
      if let text = note.object as? String { query = text }
    }
    .onReceive(NotificationCenter.default.publisher(for: .openTransformPalette)) { _ in
      if let clip = model.selectedClip, !model.transforms(for: clip).isEmpty {
        sheet = .transformPalette
      }
    }
    .sheet(item: $sheet) { kind in
      sheetView(kind)
    }
    .task {
      await model.refresh()
      await model.refreshCollections()
    }
    // A fresh summon starts from an empty search (ADR 0009 trial); the
    // model has already reset its query, so this clears the field only.
    .onChange(of: model.searchClearRevision) { query = "" }
    // The model debounces, so a Return can wait for the text typed so far.
    .onChange(of: query) { _, newValue in model.updateQuery(newValue) }
    .onChange(of: model.isInspectorPresented, initial: true) { _, presented in
      minuteClock.setActive(presented)
    }
    .onDisappear { minuteClock.setActive(false) }
  }

  private var targetSelection: Binding<LibraryTarget?> {
    Binding(
      get: {
        if let id = model.activeCollectionID { return .collection(id) }
        if let id = model.activeSmartQueryID { return .smart(id) }
        return .section(model.section)
      },
      set: { target in
        guard let target else { return }
        Task {
          switch target {
          case .section(let section): await model.select(section: section)
          case .collection(let id): await model.selectCollection(id: id)
          case .smart(let id): await model.selectSmart(id: id)
          }
        }
      }
    )
  }

  private var importIsBusy: Bool {
    switch model.importState {
    case .checking, .importing: true
    default: false
    }
  }

  /// Progress and Cancel for a running import check or import. Checking can
  /// take a while on a large export (every file is hashed) and writes nothing.
  @ViewBuilder
  private var importProgress: some View {
    switch model.importState {
    case .checking:
      HStack(spacing: 6) {
        ProgressView()
          .controlSize(.small)
        Text("Checking export…")
          .font(.caption)
          .foregroundStyle(.secondary)
        Button("Cancel Import") { model.cancelImport() }
      }
    case .importing:
      HStack(spacing: 6) {
        if let progress = model.importProgress, progress.total > 0 {
          ProgressView(value: Double(progress.processed), total: Double(progress.total))
            .frame(width: 80)
        } else {
          ProgressView()
            .controlSize(.small)
        }
        Button("Cancel Import") { model.cancelImport() }
      }
    default:
      EmptyView()
    }
  }

  private var densitySelection: Binding<LibraryDensity> {
    Binding(
      get: { model.density },
      set: { model.setDensity($0) }
    )
  }

  @ViewBuilder
  private func sheetView(_ kind: LibrarySheet) -> some View {
    switch kind {
    case .newCollection:
      FormSheet(title: "New Collection", name: $sheetName) {
        Task {
          await model.createCollection(name: sheetName)
          if model.errorMessage == nil { sheet = nil }
        }
      }
    case .renameCollection(let id):
      FormSheet(title: "Rename Collection", name: $sheetName) {
        Task {
          await model.renameCollection(id: id, name: sheetName)
          if model.errorMessage == nil { sheet = nil }
        }
      }
    case .newSmart:
      SmartSheet(model: model, name: $sheetName, query: $sheetQuery) {
        sheet = nil
      }
    case .renameSmart(let id):
      FormSheet(title: "Rename Smart Collection", name: $sheetName) {
        Task {
          await model.renameSmartQuery(id: id, name: sheetName)
          if model.errorMessage == nil { sheet = nil }
        }
      }
    case .transformPalette:
      TransformPaletteSheet(model: model)
    }
  }
  @ViewBuilder
  private func clipMenu(_ clip: ClipSummary) -> some View {
    Button("Copy") { Task { await copyClip(clip) } }
    if let pasteQueue {
      Button("Add to Paste Queue") { pasteQueue.add(clip.id) }
    }
    Menu("Add to Collection") {
      if model.collections.isEmpty {
        Text("No collections yet")
      }
      ForEach(model.collections) { collection in
        Button(collection.name) {
          Task {
            await model.addToCollection(collectionID: collection.id, clipID: clip.id)
          }
        }
      }
    }
    Button(clip.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
      Task { await model.toggleFavorite(id: clip.id) }
    }
    Button(clip.isPinned ? "Unpin" : "Pin") {
      Task { await model.togglePin(id: clip.id) }
    }
    Divider()
    Button("Delete", role: .destructive) {
      Task { await model.scheduleDelete(id: clip.id) }
    }
  }

  private var itemSelection: Binding<UUID?> {
    Binding(
      get: { model.selectedID },
      set: { model.select(id: $0) }
    )
  }

  private var resultCountSubtitle: String {
    guard model.errorMessage == nil else { return "" }
    let count = model.items.count
    guard count > 0 else { return "" }
    let suffix = model.hasMoreItems ? "+" : ""
    if model.isShowingSearchResults {
      return count == 1 && suffix.isEmpty ? "1 match" : "\(count)\(suffix) matches"
    }
    return count == 1 && suffix.isEmpty ? "1 clip" : "\(count)\(suffix) clips"
  }

  @ViewBuilder
  private var contentList: some View {
    let terms = model.settledHighlightTerms
    if let errorMessage = model.errorMessage {
      if errorMessage == "Invalid search query",
        !FilterSuggestions.suggestions(for: query).isEmpty
      {
        ContentUnavailableView(
          "Choose a filter",
          systemImage: "line.3.horizontal.decrease.circle",
          description: Text("Pick a suggestion below or keep typing.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ContentUnavailableView(
          "Library unavailable",
          systemImage: "exclamationmark.magnifyingglass",
          description: Text(errorMessage)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    } else if model.items.isEmpty && !model.isLoading {
      ContentUnavailableView(
        query.isEmpty ? "No clips here yet" : "No matches",
        systemImage: query.isEmpty ? "clipboard" : "magnifyingglass",
        description: Text(
          query.isEmpty
            ? "Copied items appear here automatically."
            : "Try fewer words or a filter such as app:Safari."
        )
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if model.density == .cards {
      ScrollView {
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: 150), spacing: 10)],
          spacing: 10
        ) {
          ForEach(model.items) { clip in
            LibraryCard(
              model: model, clip: clip, isSelected: model.selectedID == clip.id,
              highlightTerms: terms, minuteClock: minuteClock
            )
            .onTapGesture { model.select(id: clip.id) }
            .contextMenu {
              clipMenu(clip)
            }
          }
        }
        .padding(12)
        loadMoreFooter
      }
    } else {
      ScrollViewReader { proxy in
        List(Array(model.items.enumerated()), id: \.element.id, selection: itemSelection) {
          index, clip in
          LibraryRow(
            model: model,
            clip: clip,
            isSelected: model.selectedID == clip.id,
            highlightTerms: terms,
            shortcutIndex: index < 9 && model.acceptsDelivery ? index + 1 : nil,
            minuteClock: minuteClock
          )
          .listRowSeparator(.hidden)
          .contextMenu {
            clipMenu(clip)
          }
        }
        .listStyle(.inset)
        // Arrows in the search field move the selection; keep it in view.
        .onChange(of: model.selectedID) { _, id in
          if let id { proxy.scrollTo(id) }
        }
        loadMoreFooter
      }
    }
  }

  @ViewBuilder
  private var loadMoreFooter: some View {
    if model.hasMoreItems {
      HStack {
        Spacer()
        if model.isLoadingMore {
          ProgressView().controlSize(.small)
        } else {
          Button("Load older clips…") {
            Task { await model.loadMore() }
          }
          .buttonStyle(.link)
          .font(.callout)
        }
        Spacer()
      }
      .padding(.vertical, 8)
    }
  }

  static func dragProvider(for clip: ClipSummary) -> NSItemProvider {
    ClipDrag.draggedID = clip.id
    let provider = NSItemProvider()
    // External apps receive text only; images resolve through the internal
    // clip-id flavor below (file-URL drag-out stays a follow-up).
    if clip.kind != .image {
      provider.registerObject(NSString(string: clip.text), visibility: .all)
    }
    provider.registerDataRepresentation(
      forTypeIdentifier: ClipDrag.clipIDType, visibility: .ownProcess
    ) { completion in
      completion(Data(clip.id.uuidString.utf8), nil)
      return nil
    }
    return provider
  }

  private func copyClip(_ clip: ClipSummary) async {
    // Copy failures stay silent here; the inspector surfaces them.
    try? await PasteboardClipCopier { await model.image(for: $0) }.copy(clip)
  }
}

/// Inline filter-value completions while typing `type:`, `is:` or `has:`.
enum FilterSuggestions {
  private static let valuesByPrefix: [(prefix: String, values: [String])] = [
    ("type:", ["image", "code", "link", "color", "file", "text"]),
    ("is:", ["pinned", "favorite"]),
    ("has:", ["ocr"]),
  ]

  static func suggestions(for query: String) -> [String] {
    guard !query.isEmpty, !query.hasSuffix(" "),
      let token = query.split(whereSeparator: \.isWhitespace).last.map(String.init)
    else { return [] }
    let lowered = token.lowercased()
    for (prefix, values) in valuesByPrefix where lowered.hasPrefix(prefix) {
      let typed = String(lowered.dropFirst(prefix.count))
      return
        values
        .filter { typed.isEmpty || ($0.hasPrefix(typed) && $0 != typed) }
        .map { prefix + $0 }
    }
    return []
  }

  static func applying(_ suggestion: String, to query: String) -> String {
    var parts = query.split(whereSeparator: \.isWhitespace).map(String.init)
    if !parts.isEmpty { parts.removeLast() }
    parts.append(suggestion)
    return parts.joined(separator: " ") + " "
  }
}

private struct FilterSuggestionBar: View {
  @Binding var query: String

  var body: some View {
    let matches = FilterSuggestions.suggestions(for: query)
    if !matches.isEmpty {
      VStack(spacing: 0) {
        Divider()
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(Array(matches.enumerated()), id: \.element) { index, suggestion in
              Button {
                query = FilterSuggestions.applying(suggestion, to: query)
              } label: {
                HStack(spacing: 4) {
                  Text(suggestion)
                  if index == 0 {
                    Text("⇥")
                      .font(.system(size: 10))
                      .foregroundStyle(.secondary)
                  }
                }
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(index == 0 ? 0.11 : 0.07), in: Capsule())
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(.bar)
      }
    }
  }
}

private struct UndoDeleteBar: View {
  let model: LibraryModel

  var body: some View {
    VStack(spacing: 0) {
      Divider()
      HStack(spacing: 8) {
        Image(systemName: "trash")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
        Text("Clip deleted")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
        Spacer()
        Button {
          model.undoPendingDelete()
        } label: {
          KeycapHint(keys: "⌘Z", label: "Undo")
        }
        .buttonStyle(.borderless)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(.bar)
    }
  }
}

/// What Return does, under the results, while the Library is the
/// clipboard surface (ADR 0009). Names the app a paste goes to and exposes
/// an interactive Paste Queue tray whenever items are queued.
private struct SurfaceHint: View {
  let model: LibraryModel
  let pasteQueue: PasteQueueModel?
  let onToggleCollectMode: (() -> Void)?
  @State private var showingQueue = false

  private var showsQueuePill: Bool {
    guard let pasteQueue else { return false }
    return pasteQueue.count > 0 || pasteQueue.isCollecting
  }

  var body: some View {
    HStack(spacing: 10) {
      if let error = model.deliveryError {
        Text(error).foregroundStyle(.red)
      } else {
        if let target = model.pasteTargetName {
          KeycapHint(keys: "↩", label: "Paste to \(target)", emphasized: true)
          KeycapHint(keys: "⌘↩", label: "Copy")
        } else {
          KeycapHint(keys: "↩", label: "Copy", emphasized: true)
        }
        if pasteQueue != nil { KeycapHint(keys: "⇧↩", label: "Queue") }
        KeycapHint(keys: "esc", label: "Close")
      }
      Spacer(minLength: 0)
      if let pasteQueue, showsQueuePill {
        Button {
          showingQueue.toggle()
        } label: {
          HStack(spacing: 5) {
            if pasteQueue.isCollecting {
              Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
              Text("Collecting · \(pasteQueue.count)")
                .monospacedDigit()
            } else {
              Image(systemName: "text.line.first.and.arrowtriangle.forward")
                .font(.system(size: 10.5))
              Text("\(pasteQueue.count) queued")
                .monospacedDigit()
            }
          }
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(.primary)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(
            pasteQueue.isCollecting
              ? Color.accentColor.opacity(0.16)
              : Color.primary.opacity(0.08),
            in: Capsule()
          )
        }
        .buttonStyle(.plain)
        .help(
          pasteQueue.isCollecting
            ? "Collecting copies · ⌃⌥C stops · ⌃⌥V pastes next"
            : "Inspect queued clips · ⌃⌥V pastes next"
        )
        .popover(isPresented: $showingQueue, arrowEdge: .top) {
          PasteQueuePopover(pasteQueue: pasteQueue, onToggleCollectMode: onToggleCollectMode)
        }
      }
    }
    .font(.system(size: 11.5))
    .foregroundStyle(.secondary)
    .lineLimit(1)
    .padding(.horizontal, 14)
    .padding(.vertical, 7)
    .background(.bar)
    .onChange(of: showsQueuePill) { _, visible in
      if !visible { showingQueue = false }
    }
  }
}

private struct PasteQueuePopover: View {
  let pasteQueue: PasteQueueModel
  let onToggleCollectMode: (() -> Void)?
  @State private var resolved: [UUID: ClipSummary] = [:]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Paste Queue")
          .font(.system(size: 13, weight: .semibold))
        Spacer()
        KeycapHint(keys: "⌃⌥V", label: "Paste Next")
      }
      Divider()
      if pasteQueue.queue.remaining.isEmpty {
        Text(
          pasteQueue.isCollecting
            ? "Waiting for your next copy…"
            : "Queue is empty."
        )
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.vertical, 8)
      } else {
        ScrollView {
          VStack(spacing: 4) {
            ForEach(Array(pasteQueue.queue.remaining.enumerated()), id: \.offset) { index, id in
              HStack(spacing: 8) {
                Text("\(index + 1)")
                  .font(.system(size: 11, weight: .medium).monospacedDigit())
                  .foregroundStyle(.secondary)
                  .frame(width: 16, alignment: .trailing)
                Text(
                  resolved[id].map { ClipSnippet.rowTitle(for: $0, maxCharacters: 60) }
                    ?? "Queued clip"
                )
                .font(.system(size: 12.5))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                  pasteQueue.remove(at: index)
                } label: {
                  Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove item \(index + 1) from queue")
              }
              .padding(.horizontal, 6)
              .padding(.vertical, 4)
              .background(
                Color.primary.opacity(index == 0 ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
          }
        }
        .frame(maxHeight: 220)
      }
      Divider()
      if pasteQueue.collectSkippedCount > 0 {
        let count = pasteQueue.collectSkippedCount
        Text("\(count) \(count == 1 ? "copy" : "copies") skipped by privacy rules")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      HStack {
        if let onToggleCollectMode {
          Button(pasteQueue.isCollecting ? "Stop Collecting" : "Collect Copies") {
            onToggleCollectMode()
          }
          .buttonStyle(.link)
          .font(.caption)
        }
        Spacer()
        if !pasteQueue.queue.remaining.isEmpty {
          Button("Clear Queue", role: .destructive) {
            pasteQueue.clear()
          }
          .buttonStyle(.link)
          .font(.caption)
        }
      }
    }
    .padding(12)
    .frame(width: 300)
    .task(id: pasteQueue.queue.remaining) {
      var loaded: [UUID: ClipSummary] = [:]
      for id in Set(pasteQueue.queue.remaining) {
        if let clip = await pasteQueue.clip(id: id) { loaded[id] = clip }
      }
      resolved = loaded
    }
  }
}

private struct LibraryRow: View {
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

private struct LibraryCard: View {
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

private nonisolated final class SendableThumbnailRequest: @unchecked Sendable {
  let request: QLThumbnailGenerator.Request

  init(_ request: QLThumbnailGenerator.Request) {
    self.request = request
  }
}

private struct InspectorView: View {
  @Environment(PasteQueueModel.self) private var pasteQueue: PasteQueueModel?
  let model: LibraryModel
  let highlightTerms: [String]
  let minuteClock: MinuteClock
  @State private var copyError = false
  /// Identity of the clip whose async inspector state below is populated.
  /// Gating reads on `loadedClipID == clip.id` prevents flashing a prior clip's
  /// code, thumbnail, image, or OCR text on selection changes.
  @State private var loadedClipID: UUID?
  @State private var previewImage: NSImage?
  @State private var previewFailed = false
  @State private var attachmentInfo: ClipAttachment?
  @State private var ocrText: String?
  @State private var copiedTag: String?
  @State private var copiedResetTask: Task<Void, Never>?
  @State private var highlightedCodeText: AttributedString?
  @State private var detectedCodeLanguage: CodeLanguage?
  @State private var fileThumbnail: NSImage?
  @State private var fileExists = false
  @State private var fileSize: Int64?
  @State private var fileFallbackIcon: NSImage?

  /// Longest text rendered inline. A clip can be megabytes; laying all of it
  /// out would stall the window. Copy always uses the full text.
  private static let textPreviewLimit = 20_000
  /// Above this size the character/line statistics are skipped (they are
  /// O(n) and not worth a stall).
  private static let statisticsLimit = 200_000

  var body: some View {
    if let clip = model.selectedClip {
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          header(for: clip)
          ocrBanner(for: clip)
          contentPreview(for: clip)
          details(for: clip)
          TagEditor(model: model, clip: clip)
          Divider()
          // The clipboard surface's primary action (ADR 0009 trial).
          if model.acceptsDelivery, let target = model.pasteTargetName {
            Button {
              Task { await model.activateSelected() }
            } label: {
              Label("Paste to \(target)", systemImage: "return")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .help("Return. ⌘Return copies only.")
          }
          actionBar(for: clip)
          transformResult
          if copyError {
            Text("Copy failed.")
              .font(.caption)
              .foregroundStyle(.red)
          }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .task(id: model.inspectorObservationRevision) {
        await model.observeSelectedOCRStatus()
      }
      .task(id: clip.id) { @MainActor in
        guard !Task.isCancelled, model.selectedID == clip.id else { return }
        loadedClipID = nil
        previewImage = nil
        previewFailed = false
        attachmentInfo = nil
        ocrText = nil
        copiedTag = nil
        copyError = false
        highlightedCodeText = nil
        detectedCodeLanguage = nil
        fileThumbnail = nil
        fileExists = false
        fileSize = nil
        fileFallbackIcon = nil
        if clip.kind == .code {
          let previewText = String(clip.text.prefix(Self.textPreviewLimit))
          let limit = Self.textPreviewLimit
          let highlightTask = Task.detached(priority: .userInitiated) {
            let result = LightweightCodeHighlighter().highlight(previewText, maxCharacters: limit)
            guard !Task.isCancelled else { return (nil as AttributedString?, nil as CodeLanguage?) }
            let styled: AttributedString? =
              result.spans.isEmpty ? nil : highlightedCode(previewText, result: result)
            return (styled, result.language)
          }
          let (styled, language) = await withTaskCancellationHandler {
            await highlightTask.value
          } onCancel: {
            highlightTask.cancel()
          }
          guard !Task.isCancelled, model.selectedID == clip.id else { return }
          highlightedCodeText = styled
          detectedCodeLanguage = language
          loadedClipID = clip.id
          return
        }
        if clip.kind == .file {
          let path = Self.filePath(for: clip)
          let probeTask = Task.detached(priority: .userInitiated) {
            let exists = FileManager.default.fileExists(atPath: path)
            let size =
              exists
              ? (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64)
              : nil
            return (exists, size)
          }
          let (exists, size) = await withTaskCancellationHandler {
            await probeTask.value
          } onCancel: {
            probeTask.cancel()
          }
          guard !Task.isCancelled, model.selectedID == clip.id else { return }
          fileExists = exists
          fileSize = size
          fileFallbackIcon = exists ? NSWorkspace.shared.icon(forFile: path) : nil
          loadedClipID = clip.id
          guard exists else { return }
          let scale = NSScreen.main?.backingScaleFactor ?? 2
          let cgImage = await Self.generateFileThumbnail(at: path, scale: scale)
          guard !Task.isCancelled, model.selectedID == clip.id else { return }
          fileThumbnail = cgImage.map { NSImage(cgImage: $0, size: .zero) }
          return
        }
        guard clip.kind == .image else {
          loadedClipID = clip.id
          return
        }
        let image = await model.loadPreview(for: clip)
        guard !Task.isCancelled, model.selectedID == clip.id else { return }
        let info = try? await model.attachmentMeta(for: clip.id)
        let recognized = await model.ocrText(for: clip.id)
        guard !Task.isCancelled, model.selectedID == clip.id else { return }
        previewImage = image
        previewFailed = image == nil
        attachmentInfo = info
        ocrText = recognized
        loadedClipID = clip.id
      }
      .onChange(of: model.selectedOCRStatus) { _, status in
        guard clip.kind == .image else { return }
        if status == .indexed {
          Task {
            let recognized = await model.ocrText(for: clip.id)
            if model.selectedID == clip.id { ocrText = recognized }
          }
        } else if status == .withheld {
          ocrText = nil
        }
      }
    } else {
      ContentUnavailableView(
        "No selection",
        systemImage: "sidebar.right",
        description: Text("Select a clip to preview it.")
      )
    }
  }

  // MARK: - Header

  private func header(for clip: ClipSummary) -> some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(clip.kind.displayName)
          .font(.system(size: 17, weight: .semibold))
        HStack(spacing: 5) {
          SourceAppLabel(source: clip.source, iconSize: 14, trailingSeparator: true)
          ClipAgeText(date: clip.lastSeenAt, style: .spoken, clock: minuteClock)
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
      }
      Spacer()
      toggleButton(
        on: "star.fill", off: "star", isOn: clip.isFavorite, tint: .primary,
        label: clip.isFavorite ? "Remove from Favorites" : "Add to Favorites"
      ) { Task { await model.toggleFavorite(id: clip.id) } }
      toggleButton(
        on: "pin.fill", off: "pin", isOn: clip.isPinned, tint: .primary,
        label: clip.isPinned ? "Unpin" : "Pin"
      ) { Task { await model.togglePin(id: clip.id) } }
    }
  }

  private func toggleButton(
    on: String, off: String, isOn: Bool, tint: Color, label: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Image(systemName: isOn ? on : off)
        .foregroundStyle(isOn ? tint : Color.secondary)
        .frame(width: 28, height: 28)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .help(label)
    .accessibilityLabel(label)
    .accessibilityAddTraits(isOn ? [.isSelected] : [])
  }

  // MARK: - Content

  @ViewBuilder
  private func contentPreview(for clip: ClipSummary) -> some View {
    switch clip.kind {
    case .image:
      imagePreview(for: clip)
    case .color:
      colorPreview(for: clip)
    case .file:
      fileCard(for: clip)
    case .link:
      linkCard(for: clip)
    case .text:
      textCard(clip.text, monospaced: false)
    case .code:
      codeCard(for: clip)
    }
  }

  private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content()
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        Color.primary.opacity(0.04),
        in: RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous)
      )
  }

  private static func isTruncated(_ text: String) -> Bool {
    guard
      let cutoff = text.index(text.startIndex, offsetBy: textPreviewLimit, limitedBy: text.endIndex)
    else {
      return false
    }
    return cutoff < text.endIndex
  }

  private func textCard(_ text: String, monospaced: Bool) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      card {
        HighlightedText(text: String(text.prefix(Self.textPreviewLimit)), terms: highlightTerms)
          .font(.system(.body, design: monospaced ? .monospaced : .default))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if Self.isTruncated(text) {
        Text("Showing the first 20,000 characters. Copy uses the full text.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  private func codeCard(for clip: ClipSummary) -> some View {
    let previewText = String(clip.text.prefix(Self.textPreviewLimit))
    return VStack(alignment: .leading, spacing: 6) {
      card {
        if loadedClipID == clip.id, let styled = highlightedCodeText {
          Text(
            highlightTerms.isEmpty
              ? styled
              : applyingSearchHighlights(
                to: styled, plainText: previewText, terms: highlightTerms)
          )
          .font(.system(.body, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        } else {
          HighlightedText(text: previewText, terms: highlightTerms)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      if Self.isTruncated(clip.text) {
        Text("Showing the first 20,000 characters. Copy uses the full text.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  private func linkCard(for clip: ClipSummary) -> some View {
    let trimmed = clip.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: trimmed),
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let host = components.host, !host.isEmpty
    {
      let pathText = components.path == "/" ? "" : components.path
      let cleanURL: String? = {
        guard components.query != nil || components.fragment != nil else { return nil }
        var stripped = components
        stripped.query = nil
        stripped.fragment = nil
        return stripped.string
      }()
      VStack(alignment: .leading, spacing: 8) {
        card {
          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
              HStack(spacing: 3) {
                Image(systemName: scheme == "https" ? "lock.fill" : "globe")
                  .font(.system(size: 9.5))
                Text(scheme.uppercased())
                  .font(.system(size: 10, weight: .semibold))
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Color.primary.opacity(0.06), in: Capsule())

              HighlightedText(text: host, terms: highlightTerms)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
              Spacer(minLength: 4)
              Button {
                copyInline(host, tag: "host")
              } label: {
                Image(systemName: copiedTag == "host" ? "checkmark" : "doc.on.doc")
                  .font(.system(size: 11))
                  .foregroundStyle(copiedTag == "host" ? Color.green : Color.secondary)
              }
              .buttonStyle(.borderless)
              .help("Copy host")
              .accessibilityLabel("Copy host")
            }

            if !pathText.isEmpty {
              HighlightedText(text: pathText, terms: highlightTerms)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
            }

            HighlightedText(
              text: String(trimmed.prefix(Self.textPreviewLimit)), terms: highlightTerms
            )
            .font(.system(size: 12))
            .foregroundStyle(.primary.opacity(0.85))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        HStack(spacing: 14) {
          Button {
            NSWorkspace.shared.open(url)
          } label: {
            Label("Open in Browser", systemImage: "arrow.up.right.square")
          }
          .buttonStyle(.link)

          if let cleanURL {
            Button {
              copyInline(cleanURL, tag: "clean-url")
            } label: {
              Label(
                copiedTag == "clean-url" ? "Copied Clean URL" : "Copy Without Query",
                systemImage: copiedTag == "clean-url" ? "checkmark" : "link")
            }
            .buttonStyle(.link)
          }
        }
      }
    } else {
      textCard(clip.text, monospaced: false)
    }
  }

  @ViewBuilder
  private func colorPreview(for clip: ClipSummary) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if let components = ClipColorComponents(text: clip.text) {
        let swatch = Color(
          .sRGB, red: components.red, green: components.green, blue: components.blue,
          opacity: components.alpha)
        let foreground: Color = components.prefersLightForeground ? .white : .black
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(swatch)
          .frame(height: 96)
          .overlay(alignment: .bottomLeading) {
            Text("Aa · \(components.hex.uppercased())")
              .font(.system(size: 12.5, weight: .medium, design: .monospaced))
              .foregroundStyle(foreground.opacity(0.9))
              .padding(10)
          }
          .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
          }
          .accessibilityLabel("Color swatch")

        VStack(alignment: .leading, spacing: 6) {
          colorCopyRow(label: "HEX", value: components.hex)
          colorCopyRow(label: "RGB", value: components.rgb)
          colorCopyRow(label: "HSL", value: components.hsl)
        }
      } else {
        card {
          Text(clip.text)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
        }
      }
    }
  }

  private func colorCopyRow(label: String, value: String) -> some View {
    let copied = copiedTag == label
    return Button {
      copyInline(value, tag: label)
    } label: {
      HStack(spacing: 8) {
        Text(label)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(width: 28, alignment: .leading)
        Text(value)
          .font(.system(size: 12.5, design: .monospaced))
          .foregroundStyle(.primary)
          .lineLimit(1)
        Spacer()
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .font(.system(size: 11))
          .foregroundStyle(copied ? Color.green : Color.secondary)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(
        Color.primary.opacity(0.04),
        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("Copy \(label)")
  }

  /// Generates a QuickLook thumbnail off the main actor, returning a `Sendable`
  /// `CGImage` so `QLThumbnailRepresentation` never crosses actor boundaries
  /// (required by Swift 6 on macOS 15 SDKs where QuickLook types are non-Sendable).
  private nonisolated static func generateFileThumbnail(
    at path: String, scale: CGFloat
  ) async -> CGImage? {
    guard !Task.isCancelled else { return nil }
    let box = SendableThumbnailRequest(
      QLThumbnailGenerator.Request(
        fileAt: URL(fileURLWithPath: path),
        size: CGSize(width: 240, height: 160),
        scale: scale,
        representationTypes: .thumbnail)
    )
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        QLThumbnailGenerator.shared.generateBestRepresentation(for: box.request) { rep, _ in
          continuation.resume(returning: rep?.cgImage)
        }
      }
    } onCancel: {
      QLThumbnailGenerator.shared.cancel(box.request)
    }
  }

  private static func filePath(for clip: ClipSummary) -> String {
    let firstLine =
      (clip.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? clip.text)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: firstLine), url.isFileURL {
      return url.path
    }
    return (firstLine as NSString).expandingTildeInPath
  }

  private func fileCard(for clip: ClipSummary) -> some View {
    let isLoaded = loadedClipID == clip.id
    let path = Self.filePath(for: clip)
    let exists = isLoaded && fileExists
    let thumbnail = isLoaded ? fileThumbnail : nil
    let fallbackIcon = isLoaded ? fileFallbackIcon : nil
    let size = isLoaded ? fileSize : nil
    return VStack(alignment: .leading, spacing: 8) {
      card {
        VStack(alignment: .leading, spacing: 10) {
          if let thumbnail {
            Image(nsImage: thumbnail)
              .resizable()
              .scaledToFit()
              .frame(maxWidth: .infinity, maxHeight: 160)
              .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
              .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                  .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
              }
              .accessibilityLabel("File preview")
          }
          HStack(alignment: .top, spacing: 10) {
            if let fallbackIcon, thumbnail == nil {
              Image(nsImage: fallbackIcon)
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
              HStack(spacing: 6) {
                HighlightedText(text: ClipSnippet.rowTitle(for: clip), terms: highlightTerms)
                  .font(.system(size: 13.5, weight: .medium))
                if let size {
                  Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              HighlightedText(text: clip.text, terms: highlightTerms)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
          }
        }
      }
      Button {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      } label: {
        Label("Reveal in Finder", systemImage: "folder")
      }
      .buttonStyle(.link)
      .disabled(!exists)
    }
  }

  @ViewBuilder
  private func imagePreview(for clip: ClipSummary) -> some View {
    let isLoaded = loadedClipID == clip.id
    let image = isLoaded ? previewImage : nil
    let failed = isLoaded && previewFailed
    let recognized = isLoaded ? ocrText : nil
    VStack(alignment: .leading, spacing: 10) {
      if let image {
        Image(nsImage: image)
          .resizable()
          .scaledToFit()
          .frame(maxHeight: 380)
          .background { CheckerboardBackdrop() }
          .clipShape(RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous))
          .overlay {
            RoundedRectangle(cornerRadius: ClipStyle.cardRadius, style: .continuous)
              .strokeBorder(ClipStyle.hairline, lineWidth: 1)
          }
          .frame(maxWidth: .infinity)
          .accessibilityLabel("Image preview")
      } else {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(Color.secondary.opacity(0.1))
          .frame(height: 180)
          .overlay {
            if failed {
              Label("Preview unavailable", systemImage: "photo.badge.exclamationmark")
                .font(.callout)
                .foregroundStyle(.secondary)
            } else {
              ProgressView()
                .controlSize(.small)
            }
          }
      }
      if let recognized {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text("Text in Image")
              .font(.system(size: 12, weight: .medium))
              .foregroundStyle(.secondary)
            Spacer()
            Button {
              copyInline(recognized, tag: "ocr")
            } label: {
              Label(
                copiedTag == "ocr" ? "Copied" : "Copy Text",
                systemImage: copiedTag == "ocr" ? "checkmark" : "doc.on.doc"
              )
              .font(.caption)
            }
            .buttonStyle(.link)
          }
          card {
            HighlightedText(text: String(recognized.prefix(4_000)), terms: highlightTerms)
              .font(.system(size: 12.5))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }
    }
  }

  private func copyInline(_ text: String, tag: String) {
    copyError = false
    do {
      try PasteboardClipCopier { _ in nil }.copyText(text, sourceBundleID: nil)
      copiedTag = tag
      copiedResetTask?.cancel()
      copiedResetTask = Task {
        try? await Task.sleep(for: .seconds(1.2))
        if !Task.isCancelled, copiedTag == tag { copiedTag = nil }
      }
    } catch {
      copyError = true
    }
  }

  // MARK: - Details

  private func details(for clip: ClipSummary) -> some View {
    VStack(spacing: 10) {
      metadataRow("Captured", clip.createdAt.formatted(date: .abbreviated, time: .shortened))
      if clip.copyCount > 1 {
        metadataRow("Copied", "\(clip.copyCount) times")
        metadataRow(
          "Last copied", clip.lastSeenAt.formatted(date: .abbreviated, time: .shortened))
      }
      switch clip.kind {
      case .image:
        if loadedClipID == clip.id, let info = attachmentInfo {
          metadataRow("Dimensions", "\(info.width) × \(info.height)")
          metadataRow(
            "Size",
            ByteCountFormatter.string(fromByteCount: Int64(info.byteCount), countStyle: .file))
        }
      case .text, .code:
        if clip.text.utf8.count <= Self.statisticsLimit {
          metadataRow("Characters", "\(clip.text.count)")
          if clip.kind == .code {
            if loadedClipID == clip.id, let language = detectedCodeLanguage {
              metadataRow("Language", language.displayName)
            }
            metadataRow(
              "Lines", "\(clip.text.split(separator: "\n", omittingEmptySubsequences: false).count)"
            )
          }
        }
      case .link, .color, .file:
        EmptyView()
      }
    }
  }

  private func actionBar(for clip: ClipSummary) -> some View {
    HStack(spacing: 10) {
      copyButton(for: clip, prominent: !(model.acceptsDelivery && model.pasteTargetName != nil))
      transformMenu(for: clip)
      if let pasteQueue {
        Button {
          pasteQueue.add(clip.id)
        } label: {
          Label("Add to Queue", systemImage: "text.badge.plus")
        }
        .buttonStyle(.borderless)
        .help("Add to the Paste Queue; ⌃⌥V pastes queued clips in order")
        // The only feedback a click gets: the queue count changes in place.
        if pasteQueue.count > 0 {
          Text("\(pasteQueue.count) queued")
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(.secondary)
        }
      }
      Spacer()
      Button(role: .destructive) {
        Task { await model.scheduleDelete(id: clip.id) }
      } label: {
        Label("Delete", systemImage: "trash")
      }
      .buttonStyle(.borderless)
      .foregroundStyle(.red.opacity(0.85))
    }
  }

  @ViewBuilder
  private func copyButton(for clip: ClipSummary, prominent: Bool) -> some View {
    let button = Button {
      Task { await copyClip(clip) }
    } label: {
      Label("Copy", systemImage: "doc.on.doc")
    }
    if prominent {
      button.buttonStyle(.borderedProminent)
    } else {
      button.buttonStyle(.bordered)
    }
  }

  /// Transform actions (M3 slice 5). Choosing one only previews the result;
  /// copying or saving is a separate, explicit step.
  @ViewBuilder
  private func transformMenu(for clip: ClipSummary) -> some View {
    let available = model.transforms(for: clip)
    if !available.isEmpty {
      Menu {
        ForEach(available, id: \.id) { transform in
          Button(transform.title) { model.previewTransform(id: transform.id) }
        }
      } label: {
        Label("Transform", systemImage: "wand.and.stars")
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      .help("Transform clip text (⌘K)")
      .accessibilityLabel("Transform clip text")
    }
  }

  /// Largest result shown inline; the full result is still what Copy and
  /// Save use.
  private static let previewCharacterLimit = 4_000

  @ViewBuilder
  private var transformResult: some View {
    if let preview = model.transformPreview {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text(preview.title)
            .font(.callout)
            .bold()
          Spacer()
          Button("Dismiss") { model.dismissTransformPreview() }
            .buttonStyle(.link)
        }
        Text(String(preview.output.prefix(Self.previewCharacterLimit)))
          .font(.system(.callout, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(8)
          .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        if preview.output.count > Self.previewCharacterLimit {
          Text("Preview truncated. Copy and Save use the full result.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        HStack {
          Button("Copy result") { copyTransformResult(preview) }
          Button("Save as clip") { Task { await model.saveTransformPreview() } }
        }
        if let message = model.transformMessage {
          Text(message)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Transform result: \(preview.title)")
    } else if let message = model.transformMessage {
      Text(message)
        .font(.caption)
        .foregroundStyle(.red)
    }
  }

  private func copyTransformResult(_ preview: TransformPreview) {
    copyError = false
    do {
      try PasteboardClipCopier { _ in nil }.copyText(preview.output, sourceBundleID: nil)
    } catch {
      copyError = true
    }
  }

  /// Quarantine UX (M3 slice 4): a withheld image keeps its pixels but its
  /// text never enters the index, so the inspector says so and offers the
  /// one-tap delete. Pending shows an indexing note; indexed needs none.
  @ViewBuilder
  private func ocrBanner(for clip: ClipSummary) -> some View {
    if clip.kind == .image {
      if model.isOCRStatusUnavailable {
        Label("Image text status unavailable", systemImage: "exclamationmark.triangle")
          .font(.caption)
          .foregroundStyle(.secondary)
          .help("Select another clip, then return to this image to retry.")
      }
      switch model.selectedOCRStatus {
      case .withheld:
        HStack(spacing: 8) {
          Image(systemName: "eye.slash.fill")
            .foregroundStyle(.orange)
          VStack(alignment: .leading, spacing: 2) {
            Text("Image text withheld")
              .font(.callout)
              .bold()
            Text("Not searchable. The image stays until you delete it.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button("Delete", role: .destructive) {
            Task { await model.delete(id: clip.id) }
          }
          .buttonStyle(.link)
        }
        .padding(10)
        .background(
          Color.orange.opacity(0.12),
          in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .accessibilityLabel("Image text withheld, not searchable")
      case .pending:
        HStack(spacing: 6) {
          ProgressView()
            .controlSize(.small)
          Text("Indexing image text…")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityLabel("Indexing image text")
      case .indexed, nil:
        EmptyView()
      }
    }
  }

  private func metadataRow(_ label: String, _ value: String) -> some View {
    HStack {
      Text(label)
        .foregroundStyle(.secondary)
      Spacer()
      Text(value)
        .textSelection(.enabled)
    }
    .font(.system(size: 12.5))
  }

  private func copyClip(_ clip: ClipSummary) async {
    copyError = false
    do {
      try await PasteboardClipCopier { await model.image(for: $0) }.copy(clip)
    } catch {
      copyError = true
    }
  }
}

private enum LibrarySheet: Identifiable, Hashable {
  case newCollection
  case renameCollection(UUID)
  case newSmart
  case renameSmart(UUID)
  case transformPalette

  var id: String {
    switch self {
    case .newCollection: "new-collection"
    case .renameCollection(let id): "rename-collection-\(id.uuidString)"
    case .newSmart: "new-smart"
    case .renameSmart(let id): "rename-smart-\(id.uuidString)"
    case .transformPalette: "transform-palette"
    }
  }
}

private struct TransformPaletteSheet: View {
  let model: LibraryModel
  @State private var filter = ""
  @State private var selectedIndex = 0
  @FocusState private var filterFocused: Bool
  @Environment(\.dismiss) private var dismiss

  private var filtered: [any ClipTransform] {
    guard let clip = model.selectedClip else { return [] }
    let all = model.transforms(for: clip)
    let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return all }
    return all.filter { $0.title.localizedCaseInsensitiveContains(trimmed) }
  }

  var body: some View {
    let items = filtered
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "wand.and.stars")
          .foregroundStyle(.secondary)
        TextField("Transform selected clip…", text: $filter)
          .textFieldStyle(.plain)
          .focused($filterFocused)
          .onSubmit { runSelected(items) }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
      .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

      if items.isEmpty {
        Text("No matching transforms")
          .font(.callout)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 16)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 2) {
              ForEach(Array(items.enumerated()), id: \.element.id) { index, transform in
                Button {
                  model.previewTransform(id: transform.id)
                  dismiss()
                } label: {
                  HStack {
                    Text(transform.title)
                      .font(.system(size: 13))
                      .foregroundStyle(.primary)
                    Spacer()
                    if index == selectedIndex {
                      Text("↩")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                  }
                  .padding(.horizontal, 10)
                  .padding(.vertical, 7)
                  .background(
                    index == selectedIndex ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                  )
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(index)
              }
            }
          }
          .frame(maxHeight: 240)
          .onChange(of: selectedIndex) { _, target in
            proxy.scrollTo(target)
          }
        }
      }

      HStack {
        KeycapHint(keys: "↑↓", label: "Select")
        KeycapHint(keys: "↩", label: "Preview")
        Spacer()
        Button("Close") { dismiss() }
          .keyboardShortcut(.cancelAction)
          .buttonStyle(.borderless)
      }
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .padding(14)
    .frame(width: 340)
    .onAppear { filterFocused = true }
    .onChange(of: filter) { _, _ in selectedIndex = 0 }
    .onKeyPress(.upArrow) {
      guard !items.isEmpty else { return .ignored }
      selectedIndex = max(selectedIndex - 1, 0)
      return .handled
    }
    .onKeyPress(.downArrow) {
      guard !items.isEmpty else { return .ignored }
      selectedIndex = min(selectedIndex + 1, items.count - 1)
      return .handled
    }
  }

  private func runSelected(_ items: [any ClipTransform]) {
    guard items.indices.contains(selectedIndex) else { return }
    model.previewTransform(id: items[selectedIndex].id)
    dismiss()
  }
}

private struct FormSheet: View {
  let title: String
  @Binding var name: String
  let save: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title)
        .font(.headline)
      TextField("Name", text: $name)
        .textFieldStyle(.roundedBorder)
        .onSubmit(commit)
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") { commit() }
          .keyboardShortcut(.defaultAction)
          .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(20)
    .frame(width: 320)
  }

  private func commit() {
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    save()
  }
}

private struct SmartSheet: View {
  let model: LibraryModel
  @Binding var name: String
  @Binding var query: String
  let done: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("New Smart Collection")
        .font(.headline)
      Text(
        "A saved search, re-run every time it opens. Examples: app:Safari, type:image, is:pinned."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      TextField("Name", text: $name)
        .textFieldStyle(.roundedBorder)
      TextField("Query", text: $query)
        .textFieldStyle(.roundedBorder)
        .font(.system(.body, design: .monospaced))
      if let error = model.errorMessage {
        Text(error)
          .font(.caption)
          .foregroundStyle(.red)
      }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") {
          Task {
            await model.saveSmartQuery(name: name, queryText: query)
            if model.errorMessage == nil { done() }
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(
          name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(20)
    .frame(width: 380)
  }
}

private struct TagEditor: View {
  let model: LibraryModel
  let clip: ClipSummary
  @State private var tags: [ClipTag] = []
  @State private var draft = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Tags")
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
      FlowChips(tags: tags) { tag in
        Task { await remove(tag) }
      }
      TextField("Add tag", text: $draft)
        .textFieldStyle(.plain)
        .font(.system(size: 12.5))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: 240)
        .help("Press Return or type a comma to add a tag")
        .onSubmit(commitDraft)
        .onChange(of: draft) { _, value in
          if value.contains(",") { commitDraft() }
        }
    }
    .task(id: clip.id) {
      tags = await model.tags(for: clip.id)
    }
  }

  private func commitDraft() {
    let names = draft.split(separator: ",").map { String($0) }
    draft = ""
    guard !names.isEmpty else { return }
    Task {
      let current = Set(tags.map(\.normalized))
      let desired = current.union(
        names.map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty })
      await model.setTags(id: clip.id, names: Array(desired))
      tags = await model.tags(for: clip.id)
    }
  }

  private func remove(_ tag: ClipTag) async {
    await model.setTags(
      id: clip.id, names: tags.map(\.normalized).filter { $0 != tag.normalized })
    tags = await model.tags(for: clip.id)
  }
}

private struct FlowChips: View {
  let tags: [ClipTag]
  let remove: (ClipTag) -> Void

  var body: some View {
    FlowLayout {
      ForEach(tags) { tag in
        HStack(spacing: 4) {
          Text(tag.name)
          Button {
            remove(tag)
          } label: {
            Image(systemName: "xmark")
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Remove tag \(tag.name)")
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.07), in: Capsule())
      }
    }
  }
}

private struct FlowLayout: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    layout(proposal: proposal, subviews: subviews).size
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    _ = layout(proposal: .init(width: bounds.width, height: nil), subviews: subviews)
    var point = bounds.origin
    var lineHeight: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if point.x + size.width > bounds.maxX, point.x > bounds.minX {
        point.x = bounds.minX
        point.y += lineHeight + 6
        lineHeight = 0
      }
      subview.place(at: point, proposal: .unspecified)
      point.x += size.width + 6
      lineHeight = max(lineHeight, size.height)
    }
  }

  private func layout(proposal: ProposedViewSize, subviews: Subviews) -> (
    size: CGSize, rows: Int
  ) {
    var size = CGSize.zero
    var rowWidth: CGFloat = 0
    var rowHeight: CGFloat = 0
    var rows = 1
    let maxWidth = proposal.width ?? .infinity
    for subview in subviews {
      let child = subview.sizeThatFits(.unspecified)
      if rowWidth + child.width > maxWidth, rowWidth > 0 {
        size.width = max(size.width, rowWidth)
        size.height += rowHeight + 6
        rowWidth = 0
        rowHeight = 0
        rows += 1
      }
      rowWidth += child.width + 6
      rowHeight = max(rowHeight, child.height)
    }
    size.width = max(size.width, rowWidth)
    size.height += rowHeight
    return (size, rows)
  }
}

private enum ClipDrag {
  static let clipIDType = "io.github.imrajyavardhan12.copyloom.clip-id"

  // Deterministic own-process handoff. NSItemProvider data representations
  // for ad-hoc identifiers proved unreliable at drop time (telemetry showed
  // decode failures with validation passing), so the drag source records
  // the ID here and drops prefer it; the provider stays as fallback.
  // Safe against stale cancels: every new drag overwrites, and only an
  // in-flight drag of ours can reach our own drop target.
  //
  // `OSAllocatedUnfairLock` owns the state, so the static is an immutable,
  // Sendable `let` that strict concurrency accepts on every supported Xcode
  // (a lock next to a bare `static var` is rejected before Xcode 26).
  private static let storedID = OSAllocatedUnfairLock<UUID?>(initialState: nil)

  static var draggedID: UUID? {
    get { storedID.withLock { $0 } }
    set { storedID.withLock { $0 = newValue } }
  }
}

/// Sidebar collection row: full-width drop target with highlight feedback.
/// Uses the closure drop form — the delegate form silently never validated
/// in testing — plus content-free debug telemetry so `log show` reveals the
/// failing stage if drops ever break again.
private struct CollectionDropRow: View {
  let model: LibraryModel
  let collection: ClipCollection
  @State private var isTargeted = false

  var body: some View {
    Label(collection.name, systemImage: "folder")
      .tag(LibraryTarget.collection(collection.id))
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .background(isTargeted ? Color.accentColor.opacity(0.25) : Color.clear)
      .contextMenu {
        Button("Rename") {
          NotificationCenter.default.post(
            name: .editCollection, object: collection.id)
        }
        Button("Delete", role: .destructive) {
          Task { await model.deleteCollection(id: collection.id) }
        }
      }
      .onDrop(of: [.copyloomClipID], isTargeted: $isTargeted) { providers in
        os_log(
          "library drop-performed count=%d", log: .libraryDrop, type: .default,
          Int32(providers.count))
        if let dragged = ClipDrag.draggedID {
          ClipDrag.draggedID = nil
          os_log("library drop-handoff", log: .libraryDrop, type: .default)
          Task { @MainActor in
            await model.addToCollection(collectionID: collection.id, clipID: dragged)
          }
          return true
        }
        guard let provider = providers.first else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: ClipDrag.clipIDType) {
          data, _ in
          guard let data,
            let string = String(data: data, encoding: .utf8),
            let clipID = UUID(uuidString: string)
          else {
            os_log("library drop-decode-failed", log: .libraryDrop, type: .default)
            return
          }
          os_log("library drop-loaded", log: .libraryDrop, type: .default)
          Task { @MainActor in
            await model.addToCollection(collectionID: collection.id, clipID: clipID)
          }
        }
        return true
      }
  }
}

extension UTType {
  /// Own-process clip reference. Must use `exportedAs`: `UTType(_:)` only
  /// resolves declared identifiers and returns nil for ad-hoc strings,
  /// which silently broke drop validation (provider promised a string the
  /// validator never matched). Exporting declares it at runtime.
  static var copyloomClipID: UTType {
    UTType(exportedAs: ClipDrag.clipIDType, conformingTo: .data)
  }
}

extension OSLog {
  fileprivate nonisolated static let libraryDrop = OSLog(
    subsystem: Bundle.main.bundleIdentifier ?? "io.github.imrajyavardhan12.copyloom",
    category: "LibraryDrop")
}

extension Notification.Name {
  fileprivate static let editCollection = Notification.Name(
    "io.github.imrajyavardhan12.copyloom.editCollection")
  static let applySearchQuery = Notification.Name(
    "io.github.imrajyavardhan12.copyloom.applySearchQuery")
  static let openTransformPalette = Notification.Name(
    "io.github.imrajyavardhan12.copyloom.openTransformPalette")
}
