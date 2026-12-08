import AppKit
import ClipDomain
import LibraryFeature
import Observation
import QuickPasteFeature
import SwiftUI
import UniformTypeIdentifiers
import os

/// Direct controller-to-view bridge replacing global `NotificationCenter`
/// broadcasts for search field updates and the `⌘K` transform palette.
@MainActor
@Observable
final class LibraryWindowBridge {
  var searchQuery = ""
  @ObservationIgnored var acknowledgedSearchClearRevision = 0
  var transformPaletteRequestCount = 0
  var deleteSnippetRequestCount = 0

  func requestTransformPalette() {
    transformPaletteRequestCount &+= 1
  }

  func requestSnippetDelete() {
    deleteSnippetRequestCount &+= 1
  }
}

struct LibraryView: View {
  let model: LibraryModel
  private let externalBridge: LibraryWindowBridge?
  var onToggleCollectMode: (@MainActor () -> Void)? = nil
  @Environment(PasteQueueModel.self) private var pasteQueue: PasteQueueModel?
  @State private var fallbackBridge = LibraryWindowBridge()
  @State private var minuteClock = MinuteClock()
  @State private var sheet: LibrarySheet?
  @State private var sheetName = ""
  @State private var sheetQuery = ""
  @State private var snippetPendingDelete: Snippet?

  init(
    model: LibraryModel,
    bridge: LibraryWindowBridge? = nil,
    onToggleCollectMode: (@MainActor () -> Void)? = nil
  ) {
    self.model = model
    self.externalBridge = bridge
    self.onToggleCollectMode = onToggleCollectMode
  }

  private var bridge: LibraryWindowBridge {
    externalBridge ?? fallbackBridge
  }

  var body: some View {
    @Bindable var bindableBridge = bridge
    NavigationSplitView {
      List(selection: targetSelection) {
        Section("Library") {
          ForEach(LibrarySection.allCases) { section in
            Label(section.title, systemImage: section.systemImage)
              .tag(LibraryTarget.section(section))
          }
          Label("Snippets", systemImage: "text.insert")
            .tag(LibraryTarget.snippets)
        }
        Section("Collections") {
          ForEach(model.collections) { collection in
            CollectionDropRow(model: model, collection: collection) {
              sheetName = collection.name
              sheet = .renameCollection(collection.id)
            }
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
        if !model.isShowingSnippets {
          FilterSuggestionBar(query: $bindableBridge.searchQuery)
        }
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
          Button("New Snippet") {
            sheet = .newSnippet(initialBody: "", isCode: false)
          }
          Divider()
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
          Label("New", systemImage: "plus")
        }
        if model.exportState == .running {
          HStack(spacing: 6) {
            ProgressView()
              .controlSize(.small)
            Button("Cancel Export") { model.cancelExport() }
          }
        }
        if model.isLoading
          && (model.isShowingSnippets ? model.filteredSnippets.isEmpty : model.items.isEmpty)
        {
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
        if !model.isShowingSnippets {
          Picker("Density", selection: densitySelection) {
            Text("List").tag(LibraryDensity.list)
            Text("Cards").tag(LibraryDensity.cards)
          }
          .pickerStyle(.segmented)
        }
      }
    } detail: {
      InspectorView(
        model: model,
        highlightTerms: model.settledHighlightTerms,
        minuteClock: minuteClock,
        onSaveAsSnippet: { clip in
          sheet = .newSnippet(initialBody: clip.text, isCode: clip.kind == .code)
        },
        onEditSnippet: { snippet in
          sheet = .editSnippet(snippet)
        },
        onDeleteSnippet: { snippet in
          snippetPendingDelete = snippet
        }
      )
    }
    // Search lives in the toolbar: on macOS 26 the toolbar's scroll-edge blur covers a custom
    // header at the top of the column and leaves the field a smudge.
    .searchable(
      text: $bindableBridge.searchQuery,
      placement: .toolbar,
      prompt: model.isShowingSnippets ? "Search snippets" : "Search clips"
    )
    .onChange(of: bridge.transformPaletteRequestCount) {
      if let clip = model.selectedClip, !model.transforms(for: clip).isEmpty {
        sheet = .transformPalette
      }
    }
    .onChange(of: bridge.deleteSnippetRequestCount) {
      if model.isShowingSnippets, let snippet = model.selectedSnippet {
        snippetPendingDelete = snippet
      }
    }
    .alert(
      "Delete \"\(snippetPendingDelete?.title ?? "")\"?",
      isPresented: Binding(
        get: { snippetPendingDelete != nil },
        set: { if !$0 { snippetPendingDelete = nil } }
      ),
      presenting: snippetPendingDelete
    ) { snippet in
      Button("Delete", role: .destructive) {
        snippetPendingDelete = nil
        Task { await model.deleteSnippet(id: snippet.id) }
      }
      Button("Cancel", role: .cancel) {
        snippetPendingDelete = nil
      }
    } message: { _ in
      Text("This snippet will be permanently removed.")
    }
    .sheet(item: $sheet) { kind in
      sheetView(kind)
    }
    .task {
      if !model.isLoading && model.items.isEmpty {
        await model.refresh()
      }
      await model.refreshCollections()
    }
    // Model-initiated scope changes (section/collection switches) clear the
    // search field; summons acknowledge the revision synchronously so early
    // typing is never wiped by a delayed `.onChange` pass.
    .onChange(of: model.searchClearRevision) { _, revision in
      guard revision != bridge.acknowledgedSearchClearRevision else { return }
      bridge.acknowledgedSearchClearRevision = revision
      bridge.searchQuery = ""
    }
    // The model debounces, so a Return can wait for the text typed so far.
    .onChange(of: bridge.searchQuery) { _, newValue in model.updateQuery(newValue) }
    .task(id: model.isInspectorPresented) {
      guard model.isInspectorPresented else { return }
      await minuteClock.run()
    }
  }

  private var targetSelection: Binding<LibraryTarget?> {
    Binding(
      get: {
        if model.isShowingSnippets { return .snippets }
        if let id = model.activeCollectionID { return .collection(id) }
        if let id = model.activeSmartQueryID { return .smart(id) }
        return .section(model.section)
      },
      set: { target in
        guard let target else { return }
        Task {
          switch target {
          case .section(let section): await model.select(section: section)
          case .snippets: await model.selectSnippets()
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
    case .newSnippet(let initialBody, let isCode):
      SnippetSheet(model: model, body: initialBody, isCode: isCode) {
        sheet = nil
      }
    case .editSnippet(let snippet):
      SnippetSheet(
        model: model,
        editingID: snippet.id,
        title: snippet.title,
        keyword: snippet.keyword ?? "",
        body: snippet.body,
        isCode: snippet.isCode
      ) {
        sheet = nil
      }
    case .transformPalette:
      TransformPaletteSheet(model: model)
    }
  }
  @ViewBuilder
  private func clipMenu(_ clip: ClipSummary) -> some View {
    Button("Copy") { Task { await copyClip(clip) } }
    if clip.kind != .image {
      Button("Save as Snippet…") {
        sheet = .newSnippet(initialBody: clip.text, isCode: clip.kind == .code)
      }
      .disabled(clip.text.utf8.count > Snippet.maxBodyBytes)
    }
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

  private var snippetSelection: Binding<UUID?> {
    Binding(
      get: { model.selectedSnippetID },
      set: { model.selectSnippet(id: $0) }
    )
  }

  private var resultCountSubtitle: String {
    guard model.errorMessage == nil else { return "" }
    if model.isShowingSnippets {
      let count = model.filteredSnippets.count
      guard count > 0 else { return "" }
      if model.isShowingSearchResults {
        return count == 1 ? "1 match" : "\(count) matches"
      }
      return count == 1 ? "1 snippet" : "\(count) snippets"
    }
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
    if model.isShowingSnippets {
      if let errorMessage = model.errorMessage {
        ContentUnavailableView(
          "Snippets unavailable",
          systemImage: "exclamationmark.triangle",
          description: Text(errorMessage)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if model.filteredSnippets.isEmpty && !model.isLoading {
        ContentUnavailableView {
          Label(
            bridge.searchQuery.isEmpty ? "No snippets yet" : "No matching snippets",
            systemImage: bridge.searchQuery.isEmpty ? "text.insert" : "magnifyingglass")
        } description: {
          Text(
            bridge.searchQuery.isEmpty
              ? "Save reusable text or code templates with optional {{date}} and {{clipboard}} placeholders."
              : "Try another title, keyword, or word from the template."
          )
        } actions: {
          if bridge.searchQuery.isEmpty {
            Button("New Snippet") {
              sheet = .newSnippet(initialBody: "", isCode: false)
            }
            .buttonStyle(.borderedProminent)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          List(
            Array(model.filteredSnippets.enumerated()), id: \.element.id,
            selection: snippetSelection
          ) { index, snippet in
            SnippetRow(
              snippet: snippet,
              isSelected: model.selectedSnippetID == snippet.id,
              highlightTerms: terms,
              shortcutIndex: index < 9 && model.acceptsDelivery ? index + 1 : nil
            )
            .listRowSeparator(.hidden)
            .contextMenu {
              Button("Copy") {
                copySnippet(snippet)
              }
              Button("Edit…") {
                sheet = .editSnippet(snippet)
              }
              Divider()
              Button("Delete", role: .destructive) {
                snippetPendingDelete = snippet
              }
            }
          }
          .listStyle(.inset)
          .onChange(of: model.selectedSnippetID) { _, id in
            if let id { proxy.scrollTo(id) }
          }
        }
      }
    } else if let errorMessage = model.errorMessage {
      if errorMessage == "Invalid search query",
        !FilterSuggestions.suggestions(for: bridge.searchQuery).isEmpty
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
        bridge.searchQuery.isEmpty ? "No clips here yet" : "No matches",
        systemImage: bridge.searchQuery.isEmpty ? "clipboard" : "magnifyingglass",
        description: Text(
          bridge.searchQuery.isEmpty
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

  private func copySnippet(_ snippet: Snippet) {
    let result = model.renderSnippet(snippet)
    guard case .rendered(let text) = result else {
      if let message = LibraryModel.renderFailureMessage(for: result) {
        model.reportDeliveryError(message)
      }
      return
    }
    do {
      try PasteboardClipCopier { _ in nil }.copyText(text, sourceBundleID: nil)
      model.clearDeliveryError()
      Task { await model.recordSnippetUse(id: snippet.id) }
    } catch {
      model.reportDeliveryError("Unable to copy the selected snippet")
    }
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
        if pasteQueue != nil && !model.isShowingSnippets {
          KeycapHint(keys: "⇧↩", label: "Queue")
        }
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
  let onRename: () -> Void
  @State private var isTargeted = false

  var body: some View {
    Label(collection.name, systemImage: "folder")
      .tag(LibraryTarget.collection(collection.id))
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .background(isTargeted ? Color.accentColor.opacity(0.25) : Color.clear)
      .contextMenu {
        Button("Rename", action: onRename)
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
