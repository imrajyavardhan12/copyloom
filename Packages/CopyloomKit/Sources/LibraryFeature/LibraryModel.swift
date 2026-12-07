import AppKit
import ClipDomain
import ClipSearch
import ClipTransforms
import Foundation
import ImageIO
import Observation

/// Sidebar sections with real query backing. Files/Code/Colors are absent on
/// purpose: no detection backs them yet, and this model never shows a section
/// it cannot fill (slice 2).
public enum LibrarySection: String, CaseIterable, Identifiable, Sendable {
  case history
  case favorites
  case pinned
  case images
  case links
  case files
  case code
  case colors

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .history: "History"
    case .favorites: "Favorites"
    case .pinned: "Pinned"
    case .images: "Images"
    case .links: "Links"
    case .files: "Files"
    case .code: "Code"
    case .colors: "Colors"
    }
  }

  public var systemImage: String {
    switch self {
    case .history: "clock"
    case .favorites: "star"
    case .pinned: "pin"
    case .images: "photo"
    case .links: "link"
    case .files: "folder"
    case .code: "chevron.left.forwardslash.chevron.right"
    case .colors: "swatchbook"
    }
  }

  var baseFilters: [SearchFilter] {
    switch self {
    case .history: []
    case .favorites: [.favorite]
    case .pinned: [.pinned]
    case .images: [.contentType(.image)]
    case .links: [.contentType(.link)]
    case .files: [.contentType(.file)]
    case .code: [.contentType(.code)]
    case .colors: [.contentType(.color)]
    }
  }
}

public enum LibraryDensity: String, CaseIterable, Sendable {
  case list
  case cards
}

/// What the content pane shows: a static section, a user collection, or a
/// re-parsed saved query. Smart queries execute as-is; section filters do
/// not combine into them.
public enum LibraryTarget: Hashable, Sendable {
  case section(LibrarySection)
  case snippets
  case collection(UUID)
  case smart(UUID)
}

/// What an export produced. Counts only: skipped clips are never described.
public struct LibraryExportSummary: Equatable, Sendable {
  public let clips: Int
  public let attachments: Int
  public let skippedSensitive: Int
  public let skippedQuarantinedImages: Int
  public let skippedMissingAttachments: Int

  public init(
    clips: Int, attachments: Int, skippedSensitive: Int, skippedQuarantinedImages: Int,
    skippedMissingAttachments: Int
  ) {
    self.clips = clips
    self.attachments = attachments
    self.skippedSensitive = skippedSensitive
    self.skippedQuarantinedImages = skippedQuarantinedImages
    self.skippedMissingAttachments = skippedMissingAttachments
  }

  public var skippedTotal: Int {
    skippedSensitive + skippedQuarantinedImages + skippedMissingAttachments
  }
}

/// Failures the export closure can name so the model can show a specific,
/// fixed message. Anything else becomes a generic message: error text can
/// carry paths or content and is never shown.
public enum LibraryExportFailure: Error, Equatable, Sendable {
  case destinationExists
}

public enum LibraryExportState: Equatable, Sendable {
  case idle
  case running
  case cancelled
  case failed(String)
  case finished(LibraryExportSummary, name: String)
}

/// What an import will do (when shown for confirmation) or did (when
/// finished). Counts only: a record is never described, so nothing here can
/// carry clip content.
public struct LibraryImportSummary: Equatable, Sendable {
  public let clipsInArchive: Int
  public let clipsAdded: Int
  public let clipsAlreadyPresent: Int
  public let imagesQueuedForOCR: Int
  /// Text or images the same privacy rules as capture refused.
  public let rejectedByPrivacy: Int
  /// Records that were malformed or broke a bound.
  public let rejectedInvalid: Int
  public let collectionsAdded: Int
  public let queriesAdded: Int
  public let queriesSkipped: Int
  /// Imported clips that the next retention cleanup would delete.
  public let retentionAtRisk: Int
  public let unlistedFiles: Int
  /// The history window `retentionAtRisk` was measured against.
  public let retentionDays: Int?

  public init(
    clipsInArchive: Int, clipsAdded: Int, clipsAlreadyPresent: Int, imagesQueuedForOCR: Int,
    rejectedByPrivacy: Int, rejectedInvalid: Int, collectionsAdded: Int, queriesAdded: Int,
    queriesSkipped: Int, retentionAtRisk: Int, unlistedFiles: Int,
    retentionDays: Int? = nil
  ) {
    self.retentionDays = retentionDays
    self.clipsInArchive = clipsInArchive
    self.clipsAdded = clipsAdded
    self.clipsAlreadyPresent = clipsAlreadyPresent
    self.imagesQueuedForOCR = imagesQueuedForOCR
    self.rejectedByPrivacy = rejectedByPrivacy
    self.rejectedInvalid = rejectedInvalid
    self.collectionsAdded = collectionsAdded
    self.queriesAdded = queriesAdded
    self.queriesSkipped = queriesSkipped
    self.retentionAtRisk = retentionAtRisk
    self.unlistedFiles = unlistedFiles
  }

  public var rejectedTotal: Int { rejectedByPrivacy + rejectedInvalid }
}

/// Reasons an archive was refused that the importer closure can name, so the
/// model shows a fixed message. Anything else becomes a generic message.
public enum LibraryImportFailure: Error, Equatable, Sendable {
  case notAnArchive
  case incomplete
  case newerVersion
  /// Failed the integrity, path-safety or size checks.
  case damaged
  /// Failed re-verification part-way through writing. Earlier batches are
  /// already in the library, so the message must not claim otherwise.
  case changedDuringImport
}

public struct LibraryImportProgress: Equatable, Sendable {
  public let processed: Int
  public let total: Int
}

public enum LibraryImportState: Equatable, Sendable {
  case idle
  /// Verifying the archive and working out the plan. Nothing is written.
  case checking(name: String)
  /// The plan is ready; nothing happens until the user confirms.
  case confirming(LibraryImportSummary, name: String)
  case importing
  case cancelled
  case failed(String)
  case finished(LibraryImportSummary, name: String)
}

/// A computed, not-yet-persisted transform result for the selected clip.
public struct TransformPreview: Equatable, Sendable {
  public let transformID: String
  public let title: String
  public let output: String
}

public struct PendingDelete: Equatable, Sendable {
  public let clip: ClipSummary
  public let index: Int
}

@MainActor
@Observable
public final class LibraryModel {
  public static let pageSize = 60

  public private(set) var section: LibrarySection = .history
  public private(set) var density: LibraryDensity = .list
  public private(set) var items: [ClipSummary] = []
  public private(set) var hasMoreItems = false
  public private(set) var isLoadingMore = false
  public private(set) var selectedID: UUID? {
    didSet {
      if selectedID != oldValue {
        inspectorOCRGeneration &+= 1
        inspectorObservationRevision &+= 1
        selectedOCRStatus = nil
        isOCRStatusUnavailable = false
      }
    }
  }
  public private(set) var isInspectorPresented = false
  /// Stable task identity for a selection/presentation epoch, not an observer attempt.
  public private(set) var inspectorObservationRevision = 0
  public private(set) var selectedOCRStatus: OCRJobStatus?
  public private(set) var isOCRStatusUnavailable = false
  public private(set) var isLoading = false
  /// True when the currently displayed `items` came from a non-empty search
  /// query; updated atomically with `items` so subtitles never flash stale counts.
  public private(set) var isShowingSearchResults = false
  /// Highlightable free-text terms matching the currently displayed `items`,
  /// updated atomically with `items` so the UI never re-parses on every keystroke.
  public private(set) var settledHighlightTerms: [String] = []
  public private(set) var errorMessage: String?
  public private(set) var collections: [ClipCollection] = []
  public private(set) var smartQueries: [SavedQuery] = []
  public private(set) var snippets: [Snippet] = []
  public private(set) var filteredSnippets: [Snippet] = []
  public private(set) var isShowingSnippets = false
  public private(set) var selectedSnippetID: UUID?
  public private(set) var snippetFormError: String?
  public private(set) var activeCollectionID: UUID?
  public private(set) var activeSmartQueryID: UUID?
  private var transformSession: TransformSession?
  public private(set) var exportState: LibraryExportState = .idle
  public private(set) var importState: LibraryImportState = .idle
  public private(set) var importProgress: LibraryImportProgress?
  /// The app a paste would go to, by name, when the Library is the
  /// clipboard surface and automatic paste is available (ADR 0009 trial).
  public var pasteTargetName: String?
  /// Fixed text when the last delivery failed; never clip content.
  public private(set) var deliveryError: String?
  /// Clip awaiting deferred deletion during the Undo window.
  public private(set) var pendingDelete: PendingDelete?
  /// Bumped when a summon or a new scope replaces the typed query on the
  /// clipboard surface, so the view clears its search field.
  public private(set) var searchClearRevision = 0

  @ObservationIgnored private let repository: any ClipRepository
  @ObservationIgnored private let parser: SearchQueryParser
  @ObservationIgnored private let now: @MainActor @Sendable () -> Date
  @ObservationIgnored private let calendar: Calendar
  @ObservationIgnored private var requestGeneration = 0
  @ObservationIgnored private var inspectorOCRGeneration = 0
  @ObservationIgnored private let transformRegistry: TransformRegistry
  @ObservationIgnored private let transformOutputKind: @Sendable (String) -> ClipKind?
  @ObservationIgnored private let makeID: @Sendable () -> UUID
  @ObservationIgnored private let clipboardRead: @MainActor @Sendable () -> SnippetClipboardRead
  @ObservationIgnored private let ocrRefreshWait: @Sendable () async throws -> Void
  @ObservationIgnored private let libraryExporter:
    (@Sendable (URL) async throws -> LibraryExportSummary)?
  @ObservationIgnored private var exportTask: Task<LibraryExportSummary, Error>?
  @ObservationIgnored private let libraryImportPlanner: ImportAction?
  @ObservationIgnored private let libraryImporter: ImportAction?
  @ObservationIgnored private var importTask: Task<LibraryImportSummary, Error>?
  @ObservationIgnored private var pendingImport: URL?
  @ObservationIgnored private var pendingDeleteTask: Task<Void, Never>?
  @ObservationIgnored private var inFlightDeleteTask: Task<Bool, Never>?
  @ObservationIgnored private var activePrefetchTask: Task<[ClipSummary], Error>?
  @ObservationIgnored private var pendingDeleteGeneration = 0
  @ObservationIgnored private var fetchedOffset = 0
  /// True only when `items` holds a settled, unfiltered `.history` listing.
  @ObservationIgnored private var isShowingUnfilteredHistory = false
  // Same lazy-thumbnail shape as Quick Paste's model; the two converge when
  // a shared integration module lands (see ADR-0005).
  @ObservationIgnored private let thumbnails = NSCache<NSUUID, NSImage>()
  // Weak: the App's window controller is the delivery and owns this model.
  @ObservationIgnored private weak var delivery: (any ClipDelivering)?
  @ObservationIgnored private var onDismiss: @MainActor (Bool) -> Void = { _ in }
  @ObservationIgnored public private(set) var isDelivering = false
  /// The text the list is (or will be) searching. Nil after deferred text
  /// was dropped: the next text sent is applied, even if unchanged.
  @ObservationIgnored private var requestedQuery: String? = ""
  /// The typed query's debounce, until its search starts. Only this wait is
  /// ever cancelled: a cancelled read would show a load error until the
  /// newer results arrive.
  @ObservationIgnored private var queryDebounce: Task<Void, Never>?
  /// A ⇧↩ waiting for the list to settle (only one at a time).
  @ObservationIgnored private var isQueueing = false
  /// Text typed while a Return, ⌘1–9 or ⇧↩ waits: applied once all of them
  /// end, or dropped if a paste closes the window meanwhile.
  @ObservationIgnored private var queryDeferred = false
  /// Deliveries (and ⇧↩) waiting for the list to settle: no load running,
  /// no debounce pending. Every list load ends in `finishLoading`.
  @ObservationIgnored private var settleWaiters: [CheckedContinuation<Void, Never>] = []
  @ObservationIgnored private var handBack: HandBackState = .allowed
  @ObservationIgnored private var activePageLoader:
    (@MainActor (Int) async throws -> [ClipSummary])?

  public init(
    repository: any ClipRepository,
    parser: SearchQueryParser = SearchQueryParser(),
    now: @escaping @MainActor @Sendable () -> Date = { .now },
    calendar: Calendar = .current,
    transforms: TransformRegistry = .builtIn,
    transformOutputKind: @escaping @Sendable (String) -> ClipKind? = { _ in nil },
    makeID: @escaping @Sendable () -> UUID = { UUID() },
    clipboardRead: @escaping @MainActor @Sendable () -> SnippetClipboardRead = { .empty },
    libraryExporter: (@Sendable (URL) async throws -> LibraryExportSummary)? = nil,
    libraryImportPlanner: ImportAction? = nil,
    libraryImporter: ImportAction? = nil,
    ocrRefreshWait: @escaping @Sendable () async throws -> Void = {
      try await Task.sleep(for: .seconds(1))
    }
  ) {
    self.ocrRefreshWait = ocrRefreshWait
    self.libraryExporter = libraryExporter
    self.libraryImportPlanner = libraryImportPlanner
    self.libraryImporter = libraryImporter
    self.transformRegistry = transforms
    self.transformOutputKind = transformOutputKind
    self.makeID = makeID
    self.clipboardRead = clipboardRead
    self.repository = repository
    self.parser = parser
    self.now = now
    self.calendar = calendar
  }

  /// Transform preview for the selected clip. Hidden (not cleared) when the
  /// selection moves, so a result can never be shown or saved against the
  /// wrong clip.
  public var transformPreview: TransformPreview? { currentTransformSession?.preview }

  /// Status or failure text for the transform UI. Fixed strings only: never
  /// clip content.
  public var transformMessage: String? { currentTransformSession?.message }

  private var currentTransformSession: TransformSession? {
    guard let transformSession, transformSession.clipID == selectedID else { return nil }
    return transformSession
  }

  public var selectedClip: ClipSummary? {
    guard let selectedID else { return nil }
    return items.first(where: { $0.id == selectedID })
  }

  public var selectedSnippet: Snippet? {
    guard let selectedSnippetID else { return nil }
    return filteredSnippets.first(where: { $0.id == selectedSnippetID })
  }

  public func select(section: LibrarySection) async {
    await commitPendingDelete()
    cancelPendingQuery()
    self.section = section
    isShowingSnippets = false
    selectedSnippetID = nil
    activeCollectionID = nil
    activeSmartQueryID = nil
    selectedID = nil
    await refresh()
  }

  public func selectSnippets() async {
    await commitPendingDelete()
    cancelPendingQuery()
    isShowingSnippets = true
    activeCollectionID = nil
    activeSmartQueryID = nil
    selectedID = nil
    isShowingUnfilteredHistory = false
    await refreshSnippets()
  }

  public func selectSnippet(id: UUID?) {
    selectedSnippetID = id
    deliveryError = nil
  }

  /// Cycles through static library sections and Snippets (`⌘[` / `⌘]`).
  public func cycleSection(by delta: Int) async {
    let targets: [LibraryTarget] = LibrarySection.allCases.map(LibraryTarget.section) + [.snippets]
    let currentTarget: LibraryTarget = isShowingSnippets ? .snippets : .section(section)
    guard let current = targets.firstIndex(of: currentTarget) else { return }
    let next = (current + delta + targets.count) % targets.count
    switch targets[next] {
    case .section(let targetSection):
      await select(section: targetSection)
    case .snippets:
      await selectSnippets()
    case .collection, .smart:
      break
    }
  }

  public var title: String {
    if isShowingSnippets { return "Snippets" }
    if let activeCollectionID {
      return collections.first(where: { $0.id == activeCollectionID })?.name
        ?? "Collection"
    }
    if let activeSmartQueryID {
      return smartQueries.first(where: { $0.id == activeSmartQueryID })?.name
        ?? "Smart Collection"
    }
    return section.title
  }

  public func selectCollection(id: UUID) async {
    await commitPendingDelete()
    cancelPendingQuery()
    isShowingSnippets = false
    selectedSnippetID = nil
    activeCollectionID = id
    activeSmartQueryID = nil
    selectedID = nil
    await runCollectionListing(id: id)
  }

  public func selectSmart(id: UUID) async {
    await commitPendingDelete()
    cancelPendingQuery()
    isShowingSnippets = false
    selectedSnippetID = nil
    activeSmartQueryID = id
    activeCollectionID = nil
    selectedID = nil
    await runSmartListing(id: id)
  }

  public func refreshSnippets() async {
    let generation = advanceGeneration()
    isLoading = true
    errorMessage = nil
    do {
      let loaded = try await repository.listSnippets()
      guard generation == requestGeneration else { return }
      snippets = loaded
      applySnippetFilter(requestedQuery ?? "")
    } catch {
      guard generation == requestGeneration else { return }
      snippets = []
      filteredSnippets = []
      selectedSnippetID = nil
      errorMessage = "Unable to load snippets"
    }
    guard generation == requestGeneration else { return }
    finishLoading()
  }

  @discardableResult
  public func createSnippet(
    title: String, keyword: String?, body: String, isCode: Bool
  ) async -> Bool {
    await saveSnippet {
      try await repository.createSnippet(
        title: title, keyword: keyword, body: body, isCode: isCode, at: now())
    }
  }

  @discardableResult
  public func updateSnippet(
    id: UUID, title: String, keyword: String?, body: String, isCode: Bool
  ) async -> Bool {
    await saveSnippet {
      try await repository.updateSnippet(
        id: id, title: title, keyword: keyword, body: body, isCode: isCode, at: now())
    }
  }

  private func saveSnippet(_ operation: () async throws -> Snippet) async -> Bool {
    snippetFormError = nil
    do {
      let saved = try await operation()
      if isShowingSnippets {
        await refreshSnippets()
        if filteredSnippets.contains(where: { $0.id == saved.id }) {
          selectedSnippetID = saved.id
        }
      }
      return true
    } catch {
      snippetFormError = Self.snippetErrorMessage(for: error)
      return false
    }
  }

  public func recordSnippetUse(id: UUID) async {
    let usedAt = now()
    try? await repository.recordSnippetUse(id: id, at: usedAt)
    guard let index = snippets.firstIndex(where: { $0.id == id }) else { return }
    let existing = snippets[index]
    let updated = Snippet(
      id: existing.id,
      title: existing.title,
      keyword: existing.keyword,
      body: existing.body,
      isCode: existing.isCode,
      useCount: existing.useCount + 1,
      createdAt: existing.createdAt,
      updatedAt: existing.updatedAt,
      lastUsedAt: usedAt
    )
    snippets.remove(at: index)
    snippets.insert(updated, at: 0)
    if isShowingSnippets {
      applySnippetFilter(requestedQuery ?? "")
    }
  }

  public func deleteSnippet(id: UUID) async {
    let previousIndex = filteredSnippets.firstIndex(where: { $0.id == id })
    do {
      try await repository.deleteSnippet(id: id)
      snippets.removeAll(where: { $0.id == id })
      filteredSnippets.removeAll(where: { $0.id == id })
      if selectedSnippetID == id {
        selectedSnippetID =
          acceptsDelivery && !filteredSnippets.isEmpty
          ? filteredSnippets[min(previousIndex ?? 0, filteredSnippets.count - 1)].id : nil
      }
      errorMessage = nil
    } catch {
      errorMessage = "Unable to delete the snippet"
    }
  }

  public func clearSnippetFormError() {
    snippetFormError = nil
  }

  /// Renders a snippet's dynamic tokens. Only reads the live clipboard when
  /// the template actually contains `{{clipboard}}`.
  public func renderSnippet(_ snippet: Snippet) -> SnippetRenderResult {
    let liveClipboard: SnippetClipboardRead =
      SnippetRenderer.containsClipboardToken(snippet.body) ? clipboardRead() : .empty
    return SnippetRenderer.render(
      snippet.body,
      context: SnippetRenderContext(
        now: now(), calendar: calendar, clipboard: liveClipboard, makeUUID: makeID)
    )
  }

  public static func renderFailureMessage(for result: SnippetRenderResult) -> String? {
    switch result {
    case .rendered: nil
    case .empty: "Nothing to paste from this snippet"
    case .protectedClipboard: "Clipboard holds protected content; snippet was not pasted"
    case .outputTooLarge: "Rendered snippet is too large to paste"
    }
  }

  private func applySnippetFilter(_ rawQuery: String) {
    let terms = Self.snippetSearchTerms(from: rawQuery)
    if terms.isEmpty {
      filteredSnippets = snippets
      isShowingSearchResults = false
      settledHighlightTerms = []
    } else {
      filteredSnippets = snippets.filter { snippet in
        terms.allSatisfy { term in
          snippet.title.localizedStandardContains(term)
            || (snippet.keyword?.localizedStandardContains(term) ?? false)
            || snippet.body.localizedStandardContains(term)
        }
      }
      isShowingSearchResults = true
      settledHighlightTerms = terms
    }
    if let selectedSnippetID, !filteredSnippets.contains(where: { $0.id == selectedSnippetID }) {
      self.selectedSnippetID = nil
    }
    if acceptsDelivery, self.selectedSnippetID == nil {
      self.selectedSnippetID = filteredSnippets.first?.id
    }
  }

  /// Splits snippet queries on whitespace while preserving `"quoted phrases"`,
  /// leaving `key:value` text (such as `type:json` or `is:open`) searchable.
  private static func snippetSearchTerms(from raw: String) -> [String] {
    var terms: [String] = []
    var current = ""
    var inQuotes = false
    for ch in raw {
      if ch == "\"" {
        inQuotes.toggle()
        continue
      }
      if ch.isWhitespace && !inQuotes {
        if !current.isEmpty {
          terms.append(current)
          current = ""
        }
      } else {
        current.append(ch)
      }
    }
    if !current.isEmpty { terms.append(current) }
    return terms
  }

  private static func snippetErrorMessage(for error: Error) -> String {
    switch error as? SnippetError {
    case .duplicateKeyword: "That keyword is already used by another snippet"
    case .emptyTitleOrBody: "Enter a title and snippet text"
    case .titleTooLong: "Title is too long (maximum \(Snippet.maxTitleLength) characters)"
    case .bodyTooLarge: "Snippet exceeds the 256 KB size limit"
    case .keywordTooLong: "Keyword is too long (maximum \(Snippet.maxKeywordLength) bytes)"
    case .notFound: "That snippet no longer exists"
    case nil: "Unable to save the snippet"
    }
  }

  public func refreshCollections() async {
    do {
      collections = try await repository.listCollections()
      smartQueries = try await repository.listQueries()
    } catch {
      errorMessage = "Unable to load collections"
    }
  }

  public func createCollection(name: String) async {
    do {
      let collection = try await repository.createCollection(
        name: name, at: now())
      await refreshCollections()
      await selectCollection(id: collection.id)
      errorMessage = nil
    } catch {
      errorMessage = "Unable to create the collection"
    }
  }

  public func renameCollection(id: UUID, name: String) async {
    do {
      try await repository.renameCollection(id: id, name: name, at: now())
      await refreshCollections()
      errorMessage = nil
    } catch {
      errorMessage = "Unable to rename the collection"
    }
  }

  public func deleteCollection(id: UUID) async {
    do {
      try await repository.deleteCollection(id: id)
      if activeCollectionID == id {
        activeCollectionID = nil
        await refresh()
      }
      await refreshCollections()
      errorMessage = nil
    } catch {
      errorMessage = "Unable to delete the collection"
    }
  }

  public func addToCollection(collectionID: UUID, clipID: UUID) async {
    do {
      try await repository.addToCollection(
        collectionID: collectionID, clipID: clipID, at: now())
      if activeCollectionID == collectionID {
        await runCollectionListing(id: collectionID)
      }
      errorMessage = nil
    } catch {
      errorMessage = "Unable to add to the collection"
    }
  }

  public func removeFromCollection(collectionID: UUID, clipID: UUID) async {
    do {
      try await repository.removeFromCollection(
        collectionID: collectionID, clipID: clipID)
      if activeCollectionID == collectionID {
        await runCollectionListing(id: collectionID)
      }
      errorMessage = nil
    } catch {
      errorMessage = "Unable to remove from the collection"
    }
  }

  public func saveSmartQuery(name: String, queryText: String) async {
    let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      // Validate with the real parser before persisting.
      _ = try parser.parse(
        trimmed, context: SearchParseContext(now: now(), calendar: calendar))
      let query = try await repository.saveQuery(
        name: name, queryText: trimmed, at: now())
      await refreshCollections()
      await selectSmart(id: query.id)
      errorMessage = nil
    } catch {
      errorMessage = "That query does not parse"
    }
  }

  public func renameSmartQuery(id: UUID, name: String) async {
    do {
      try await repository.renameQuery(id: id, name: name, at: now())
      await refreshCollections()
      errorMessage = nil
    } catch {
      errorMessage = "Unable to rename the Smart Collection"
    }
  }

  public func deleteSmartQuery(id: UUID) async {
    do {
      try await repository.deleteQuery(id: id)
      if activeSmartQueryID == id {
        activeSmartQueryID = nil
        await refresh()
      }
      await refreshCollections()
      errorMessage = nil
    } catch {
      errorMessage = "Unable to delete the Smart Collection"
    }
  }

  public func setTags(id: UUID, names: [String]) async {
    do {
      let current = Set(try await repository.tags(for: id).map(\.normalized))
      let desired = Set(
        names.map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty })
      for name in desired.subtracting(current) {
        try await repository.tagClip(id: id, tag: name)
      }
      for name in current.subtracting(desired) {
        try await repository.untagClip(id: id, tag: name)
      }
      errorMessage = nil
    } catch {
      errorMessage = "Unable to update tags"
    }
  }

  public func tags(for id: UUID) async -> [ClipTag] {
    (try? await repository.tags(for: id)) ?? []
  }

  public func setDensity(_ density: LibraryDensity) {
    self.density = density
  }

  public func refresh() async {
    _ = await refresh(selectFirst: false)
  }

  @discardableResult
  private func refresh(selectFirst: Bool, prefetched: Task<[ClipSummary], Error>? = nil) async
    -> Bool
  {
    await runQuery(
      text: [], filters: section.baseFilters, selectFirst: selectFirst, prefetched: prefetched)
  }

  public func search(_ input: String) async {
    if isShowingSnippets {
      _ = advanceGeneration()
      errorMessage = nil
      applySnippetFilter(input)
      finishLoading()
      return
    }
    let generation = advanceGeneration()
    isLoading = true
    await commitPendingDelete()
    guard generation == requestGeneration else { return }
    // Search always scopes to the static section library: typing while a
    // collection or Smart Collection is open returns to section scope
    // rather than silently intersecting two scopes.
    activeCollectionID = nil
    activeSmartQueryID = nil
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      await refresh()
      return
    }
    do {
      let query = try parser.parse(
        input,
        context: SearchParseContext(now: now(), calendar: calendar)
      )
      await runQuery(
        text: query.text,
        filters: section.baseFilters + query.filters,
        isSearch: true,
        highlightTerms: parser.highlightTerms(from: input)
      )
    } catch {
      _ = advanceGeneration()
      clearListing(error: "Invalid search query")
      finishLoading()
    }
  }

  public func select(id: UUID?) {
    selectedID = id
    deliveryError = nil
  }

  public func clearDeliveryError() {
    deliveryError = nil
  }

  // MARK: - Clipboard surface (ADR 0009 trial)

  /// Whether Return delivers the selection (paste back, or copy).
  public var acceptsDelivery: Bool { delivery != nil }

  /// Makes the Library deliver clips the way Quick Paste does: through the
  /// same coordinator, recording a use and dismissing on success. The
  /// dismissal is told whether focus may go back to the target.
  public func setDelivery(
    _ delivery: (any ClipDelivering)?, onDismiss: @escaping @MainActor (Bool) -> Void
  ) {
    self.delivery = delivery
    self.onDismiss = onDismiss
  }

  /// A fresh summon: History, no search, the first result selected (by
  /// `replaceItems`). When reopening onto an already settled History list,
  /// rows stay visible while refreshing to avoid tearing down and rebuilding
  /// the SwiftUI list; `isLoading` still blocks arrow navigation and Return /
  /// ⌘1–9 wait for the fresh results.
  @discardableResult
  public func summon() -> Task<Void, Never> {
    let canReuseVisibleHistory =
      !isShowingSnippets
      && isShowingUnfilteredHistory
      && queryDebounce == nil
      && !isLoading
      && !items.isEmpty
    section = .history
    isShowingSnippets = false
    selectedSnippetID = nil
    activeCollectionID = nil
    activeSmartQueryID = nil
    // A load still running from the last session is now stale.
    let generation = advanceGeneration()
    if canReuseVisibleHistory {
      let topID = acceptsDelivery ? items.first?.id : nil
      if selectedID != topID { selectedID = topID }
    } else {
      items = []
      selectedID = nil
      hasMoreItems = false
      isShowingUnfilteredHistory = false
      isShowingSearchResults = false
      settledHighlightTerms = []
    }
    isLoading = true
    if deliveryError != nil { deliveryError = nil }
    if errorMessage != nil { errorMessage = nil }
    cancelPendingQuery()
    // Synchronously enqueue any pending Undo-window delete onto the serialized
    // delete chain so rapid dismiss + re-summon never flashes UndoDeleteBar,
    // never drops the delete if superseded, and never races a WAL prefetch read.
    let pendingDeleteTask = enqueuePendingDeleteCommit(restoreOnFailure: false)
    // Start the SQLite read immediately off the MainActor only when no pending
    // or in-flight delete must commit first (prevents WAL read-before-write).
    let prefetched: Task<[ClipSummary], Error>?
    if pendingDeleteTask == nil {
      let repo = repository
      let pageSize = Self.pageSize
      let historyQuery = SearchQuery(text: [], filters: LibrarySection.history.baseFilters)
      let task = Task.detached(priority: .userInitiated) {
        try await repo.search(historyQuery, limit: pageSize, offset: 0)
      }
      activePrefetchTask = task
      prefetched = task
    } else {
      prefetched = nil
    }
    return Task {
      guard generation == requestGeneration else {
        prefetched?.cancel()
        return
      }
      var deleteFailed = false
      if pendingDeleteTask != nil {
        deleteFailed = await drainInFlightDeletes()
        guard generation == requestGeneration else { return }
      }
      let committed = await refresh(selectFirst: true, prefetched: prefetched)
      if deleteFailed, committed, errorMessage == nil {
        errorMessage = "Unable to delete the clip"
      }
    }
  }

  /// The search text as typed. Debounced (40 ms as the clipboard surface,
  /// Quick Paste's; 150 ms otherwise). A Return, ⌘1–9 or ⇧↩ pressed meanwhile
  /// waits for these results, debounce included; text typed after it is
  /// applied once that delivery ends. Unchanged text is ignored.
  public func updateQuery(_ text: String) {
    guard text != requestedQuery else { return }
    requestedQuery = text
    if isDelivering || isQueueing {
      queryDeferred = true
    } else {
      scheduleQuery()
    }
  }

  /// The selection once the list has settled, for the text at the press
  /// (⇧↩ queues this one). Like a delivery, later typing waits; a second
  /// ⇧↩ meanwhile gets nil. It doesn't hold up Return, Escape or a summon.
  public func settledSelectionID() async -> UUID? {
    guard !isQueueing else { return nil }
    isQueueing = true
    defer {
      isQueueing = false
      pickEnded()
    }
    await waitUntilSettled()
    return isShowingSnippets ? nil : selectedID
  }

  private func scheduleQuery() {
    queryDebounce?.cancel()
    let text = requestedQuery ?? ""
    let delay: Duration = acceptsDelivery ? .milliseconds(40) : .milliseconds(150)
    queryDebounce = Task {
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      queryDebounce = nil
      // Starts loading before it first suspends, so the list never looks
      // settled in between.
      await search(text)
    }
  }

  /// A new scope (summon, section, collection) replaces the typed query,
  /// pending or deferred. As the clipboard surface the field is cleared too,
  /// so what it shows is what Return uses.
  private func cancelPendingQuery() {
    let hadPendingOrTypedQuery = requestedQuery != "" || queryDebounce != nil || queryDeferred
    queryDebounce?.cancel()
    queryDebounce = nil
    queryDeferred = false
    requestedQuery = ""
    if acceptsDelivery, hadPendingOrTypedQuery { searchClearRevision &+= 1 }
  }

  /// Once no Return, ⌘1–9 or ⇧↩ is waiting, apply text typed meanwhile.
  private func pickEnded() {
    guard !isDelivering, !isQueueing, queryDeferred else { return }
    queryDeferred = false
    scheduleQuery()
  }

  private func waitUntilSettled() async {
    while isLoading || queryDebounce != nil {
      await withCheckedContinuation { settleWaiters.append($0) }
    }
  }

  private func finishLoading() {
    isLoading = false
    guard queryDebounce == nil else { return }
    let waiters = settleWaiters
    settleWaiters = []
    for waiter in waiters { waiter.resume() }
  }

  /// Copyloom stopped being the active app. During a delivery, before its
  /// hand-back, that is the person choosing another app: the paste becomes a
  /// copy and focus isn't handed back (T5). Either way, no more paste offer.
  public func appDidResignActive() {
    pasteTargetName = nil
    if isDelivering, handBack == .allowed { handBack = .refused }
  }

  /// Asked by the paste engine just before it activates the target: whether
  /// focus is still Copyloom's to hand back.
  public func beginHandBack() -> Bool {
    guard isDelivering, handBack != .refused else { return false }
    handBack = .started
    return true
  }

  public func moveSelection(by offset: Int) {
    guard !isLoading else { return }
    if isShowingSnippets {
      guard !filteredSnippets.isEmpty else { return }
      let current =
        filteredSnippets.firstIndex(where: { $0.id == selectedSnippetID }) ?? (offset > 0 ? -1 : 0)
      selectSnippet(
        id: filteredSnippets[min(max(current + offset, 0), filteredSnippets.count - 1)].id)
      return
    }
    guard !items.isEmpty else { return }
    let current = items.firstIndex(where: { $0.id == selectedID }) ?? (offset > 0 ? -1 : 0)
    select(id: items[min(max(current + offset, 0), items.count - 1)].id)
  }

  /// Selects and delivers the row at `index` (⌘1–9); a row that doesn't
  /// exist does nothing.
  public func activate(index: Int) async {
    await deliver(mode: .primary) {
      if isShowingSnippets {
        guard filteredSnippets.indices.contains(index) else { return nil }
        selectedSnippetID = filteredSnippets[index].id
        return .snippet(filteredSnippets[index])
      }
      guard items.indices.contains(index) else { return nil }
      selectedID = items[index].id
      return .clip(items[index])
    }
  }

  public func activateSelected(mode: ClipDeliveryMode = .primary) async {
    await deliver(mode: mode) {
      if isShowingSnippets {
        return selectedSnippet.map(DeliverablePayload.snippet)
      }
      return selectedClip.map(DeliverablePayload.clip)
    }
  }

  /// Marks the delivery in progress before waiting for the list to settle,
  /// so Escape and a new summon wait for it too; then picks the clip or
  /// rendered snippet from those results.
  private func deliver(mode: ClipDeliveryMode, pick: () -> DeliverablePayload?) async {
    guard delivery != nil, !isDelivering else { return }
    isDelivering = true
    handBack = .allowed
    defer {
      isDelivering = false
      pickEnded()
    }
    await waitUntilSettled()
    guard let delivery, let payload = pick() else { return }
    deliveryError = nil
    let clipToDeliver: ClipSummary
    switch payload {
    case .clip(let clip):
      clipToDeliver = clip
    case .snippet(let snippet):
      let renderedResult = renderSnippet(snippet)
      guard case .rendered(let rendered) = renderedResult else {
        deliveryError = Self.renderFailureMessage(for: renderedResult)
        return
      }
      clipToDeliver = ClipSummary(
        id: snippet.id,
        kind: snippet.isCode ? .code : .text,
        text: rendered,
        createdAt: snippet.createdAt,
        lastSeenAt: now(),
        copyCount: 1,
        isPinned: false,
        isFavorite: false,
        source: nil
      )
    }
    do {
      try await delivery.deliver(clipToDeliver, mode: mode)
    } catch {
      // Nothing was written (a missing image file, say): no use, stay open.
      switch payload {
      case .clip: deliveryError = "Unable to deliver the selected clip"
      case .snippet: deliveryError = "Unable to deliver the selected snippet"
      }
      return
    }
    switch payload {
    case .clip(let clip):
      try? await repository.recordUse(id: clip.id, at: now())
    case .snippet(let snippet):
      await recordSnippetUse(id: snippet.id)
    }
    if queryDeferred {
      queryDeferred = false
      requestedQuery = nil
    }
    onDismiss(handBack != .refused)
  }

  public func toggleFavorite(id: UUID) async {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    let newValue = !items[index].isFavorite
    do {
      try await repository.setFavorite(id: id, isFavorite: newValue)
      // Found again by ID: the list can change while the write is in flight.
      if let index = items.firstIndex(where: { $0.id == id }) { items[index].isFavorite = newValue }
      errorMessage = nil
    } catch {
      errorMessage = "Unable to update the favorite"
    }
  }

  public func togglePin(id: UUID) async {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    let newValue = !items[index].isPinned
    do {
      try await repository.setPinned(id: id, isPinned: newValue)
      if let index = items.firstIndex(where: { $0.id == id }) { items[index].isPinned = newValue }
      errorMessage = nil
    } catch {
      errorMessage = "Unable to update the pin"
    }
  }

  public func delete(id: UUID) async {
    do {
      try await repository.delete(id: id, at: now())
      removeItemFromList(id: id)
      errorMessage = nil
    } catch {
      errorMessage = "Unable to delete the clip"
    }
  }

  /// Removes the clip from the list immediately and defers the repository
  /// delete for `timeout` so the user can press ⌘Z / Undo without losing
  /// tags, collections, FTS, or OCR state.
  public func scheduleDelete(id: UUID, timeout: Duration = .seconds(5)) async {
    while pendingDelete != nil {
      await commitPendingDelete()
    }
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      await delete(id: id)
      return
    }
    let clip = items[index]
    removeItemFromList(id: id)
    pendingDeleteTask?.cancel()
    pendingDeleteGeneration &+= 1
    let generation = pendingDeleteGeneration
    pendingDelete = PendingDelete(clip: clip, index: index)
    pendingDeleteTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self, self.pendingDeleteGeneration == generation else { return }
      await self.commitPendingDelete()
    }
  }

  public func undoPendingDelete() {
    guard let pending = takePendingDelete() else { return }
    if !items.contains(where: { $0.id == pending.clip.id }) {
      items.insert(pending.clip, at: min(pending.index, items.count))
    }
    select(id: pending.clip.id)
  }

  public func commitPendingDelete() async {
    _ = enqueuePendingDeleteCommit(restoreOnFailure: true)
    _ = await drainInFlightDeletes()
  }

  /// Awaits every chained in-flight delete and clears `inFlightDeleteTask`
  /// synchronously on completion so callers never spin waiting for a separate
  /// cleanup task.
  private func drainInFlightDeletes() async -> Bool {
    var anyFailed = false
    while let active = inFlightDeleteTask {
      if await active.value { anyFailed = true }
      if inFlightDeleteTask == active { inFlightDeleteTask = nil }
    }
    return anyFailed
  }

  /// Synchronously detaches `pendingDelete` and chains its repository write
  /// onto `inFlightDeleteTask`, returning the active chain (`true` if any
  /// chained delete failed). Guarantees deletes are never dropped or orphaned
  /// when overlapped by rapid dismiss, re-summon, or scope changes.
  @discardableResult
  private func enqueuePendingDeleteCommit(restoreOnFailure: Bool) -> Task<Bool, Never>? {
    guard let pending = takePendingDelete() else { return inFlightDeleteTask }
    let previous = inFlightDeleteTask
    let startGeneration = requestGeneration
    let task = Task {
      let previousFailed = await previous?.value ?? false
      do {
        try await repository.delete(id: pending.clip.id, at: now())
        if restoreOnFailure, requestGeneration == startGeneration { errorMessage = nil }
        return previousFailed
      } catch {
        // Restore the clip into the list only if the user is still on the same
        // listing; a fresh summon or scope switch reloads from SQLite.
        if restoreOnFailure, requestGeneration == startGeneration {
          if !items.contains(where: { $0.id == pending.clip.id }) {
            items.insert(pending.clip, at: min(pending.index, items.count))
          }
          errorMessage = "Unable to delete the clip"
        }
        return true
      }
    }
    inFlightDeleteTask = task
    Task {
      _ = await task.value
      if inFlightDeleteTask == task { inFlightDeleteTask = nil }
    }
    return task
  }

  /// Cancels the Undo timer and returns the pending clip ID so shutdown can
  /// commit it synchronously before closing SQLite.
  public func consumePendingDeleteForShutdown() -> UUID? {
    takePendingDelete()?.clip.id
  }

  private func takePendingDelete() -> PendingDelete? {
    pendingDeleteTask?.cancel()
    pendingDeleteTask = nil
    pendingDeleteGeneration &+= 1
    let pending = pendingDelete
    pendingDelete = nil
    return pending
  }

  private func removeItemFromList(id: UUID) {
    let index = items.firstIndex(where: { $0.id == id })
    items.removeAll(where: { $0.id == id })
    if selectedID == id {
      // As the clipboard surface, Return always has a clip: the neighbour.
      select(
        id: acceptsDelivery && !items.isEmpty ? items[min(index ?? 0, items.count - 1)].id : nil)
    }
  }

  // MARK: - Transforms (M3 slice 5, ADR-0005 §5)

  public func transforms(for clip: ClipSummary) -> [any ClipTransform] {
    transformRegistry.transforms(for: clip)
  }

  /// Runs a transform over the selected clip's text. Pure: nothing is
  /// persisted or copied until the user chooses to.
  public func previewTransform(id: String) {
    guard let clip = selectedClip, let transform = transformRegistry.transform(id: id),
      transform.applies(to: clip)
    else {
      return
    }
    do {
      let output = try transform.apply(clip.text)
      transformSession = TransformSession(
        clipID: clip.id,
        preview: TransformPreview(
          transformID: transform.id, title: transform.title, output: output),
        message: nil)
    } catch let error as TransformError {
      transformSession = TransformSession(clipID: clip.id, preview: nil, message: error.message)
    } catch {
      transformSession = TransformSession(
        clipID: clip.id, preview: nil, message: "The transform failed")
    }
  }

  public func dismissTransformPreview() {
    transformSession = nil
  }

  /// Saves the previewed output as a new clip. The output policy runs first
  /// and defaults to refusing everything, so a model constructed without the
  /// capture gate can never persist transformed text (a decode can turn an
  /// innocuous clip into a credential).
  public func saveTransformPreview() async {
    guard let session = currentTransformSession, let preview = session.preview else { return }
    guard let kind = transformOutputKind(preview.output) else {
      transformSession?.message = "Not saved: the result looks sensitive or is too large"
      return
    }
    do {
      _ = try await repository.saveAcceptedText(
        AcceptedTextClip(
          id: makeID(), kind: kind, text: preview.output, capturedAt: now(), source: nil))
    } catch {
      transformSession?.message = "Unable to save the result"
      return
    }
    await reloadCurrentListing()
    transformSession?.message = "Saved as a new clip"
  }

  private func reloadCurrentListing() async {
    if let activeCollectionID {
      await runCollectionListing(id: activeCollectionID)
    } else if let activeSmartQueryID {
      await runSmartListing(id: activeSmartQueryID)
    } else {
      await refresh()
    }
  }

  // MARK: - Export (M3 slice 6b)

  /// Exports the whole library to `destination` (a path that must not exist).
  /// A model built without an exporter refuses, mirroring the transform save
  /// gate: nothing can be written out unless the privacy gates were wired.
  public func exportLibrary(to destination: URL) async {
    guard exportState != .running else { return }
    await commitPendingDelete()
    guard let exporter = libraryExporter else {
      exportState = .failed("Export is unavailable")
      return
    }
    exportState = .running
    let task = Task { try await exporter(destination) }
    exportTask = task
    do {
      let summary = try await task.value
      exportState = .finished(summary, name: destination.lastPathComponent)
    } catch is CancellationError {
      exportState = .cancelled
    } catch LibraryExportFailure.destinationExists {
      exportState = .failed("An item with that name already exists")
    } catch {
      exportState = .failed("The export could not be completed")
    }
    exportTask = nil
  }

  public func cancelExport() {
    exportTask?.cancel()
  }

  /// Clears a finished, failed or cancelled result. A running export is
  /// never interrupted by dismissing.
  public func dismissExportResult() {
    guard exportState != .running else { return }
    exportState = .idle
  }

  // MARK: - Import (M3 slice 6c)

  /// Reads an archive folder and works out what importing would do. Writes
  /// nothing; the user confirms with `confirmImport()`. The planner and the
  /// importer are both required: a model built without them refuses, so no
  /// path exists that imports without the privacy gates being wired.
  public typealias ImportAction =
    @Sendable (URL, @escaping @Sendable (Int, Int) -> Void) async throws -> LibraryImportSummary

  public func prepareImport(from folder: URL) async {
    switch importState {
    case .checking, .importing: return
    default: break
    }
    guard let planner = libraryImportPlanner, libraryImporter != nil else {
      importState = .failed("Import is unavailable")
      return
    }
    let name = folder.lastPathComponent
    importState = .checking(name: name)
    pendingImport = nil
    let task = Task { try await planner(folder) { _, _ in } }
    importTask = task
    do {
      let plan = try await task.value
      importState = .confirming(plan, name: name)
      pendingImport = folder
    } catch is CancellationError {
      importState = .cancelled
    } catch {
      importState = .failed(Self.importMessage(for: error))
    }
    importTask = nil
  }

  /// Imports the archive `prepareImport` planned. Does nothing unless a plan
  /// is waiting for confirmation.
  public func confirmImport() async {
    guard case .confirming(_, let name) = importState, let folder = pendingImport,
      let importer = libraryImporter
    else { return }
    pendingImport = nil
    importState = .importing
    importProgress = nil
    let report: @Sendable (Int, Int) -> Void = { [weak self] processed, total in
      Task { @MainActor in self?.recordImportProgress(processed: processed, total: total) }
    }
    let task = Task { try await importer(folder, report) }
    importTask = task
    do {
      let summary = try await task.value
      importState = .finished(summary, name: name)
    } catch is CancellationError {
      importState = .cancelled
    } catch {
      importState = .failed(Self.importMessage(for: error))
    }
    importTask = nil
    importProgress = nil
    // Whatever was imported, even by a cancelled run, is already in the store.
    if !isShowingSnippets {
      await refresh()
    }
    await refreshCollections()
  }

  public func cancelImport() {
    importTask?.cancel()
  }

  /// Clears a result, or declines a plan that is waiting. A running check or
  /// import is never interrupted by dismissing.
  public func dismissImportResult() {
    switch importState {
    case .checking, .importing: return
    default:
      pendingImport = nil
      importState = .idle
    }
  }

  private func recordImportProgress(processed: Int, total: Int) {
    guard importState == .importing, processed >= (importProgress?.processed ?? 0) else {
      return
    }
    importProgress = LibraryImportProgress(processed: processed, total: total)
  }

  private static func importMessage(for error: Error) -> String {
    switch error as? LibraryImportFailure {
    case .notAnArchive: "That folder is not a Copyloom export."
    case .incomplete: "That export is incomplete: it has no manifest."
    case .newerVersion: "That export was made by a newer version of Copyloom."
    case .damaged: "That export failed its integrity check, so nothing was imported."
    case .changedDuringImport:
      "That export changed while it was being imported. Clips imported before then were kept; run the import again to finish."
    case nil: "The import could not be completed"
    }
  }

  public func image(for id: UUID) async -> (data: Data, uti: String)? {
    await repository.image(for: id)
  }

  public func setInspectorPresented(_ presented: Bool) {
    guard presented != isInspectorPresented else { return }
    isInspectorPresented = presented
    inspectorOCRGeneration &+= 1
    if selectedClip?.kind == .image || selectedOCRStatus != nil || isOCRStatusUnavailable {
      inspectorObservationRevision &+= 1
    }
    if selectedOCRStatus != nil { selectedOCRStatus = nil }
    if isOCRStatusUnavailable { isOCRStatusUnavailable = false }
  }

  /// The view owns this task. Only a visible, selected pending image polls;
  /// terminal/missing jobs stop, and stale or cancelled reads never publish.
  public func observeSelectedOCRStatus() async {
    guard !Task.isCancelled, isInspectorPresented, let clip = selectedClip, clip.kind == .image
    else { return }
    inspectorOCRGeneration &+= 1
    let generation = inspectorOCRGeneration
    isOCRStatusUnavailable = false
    while isCurrentInspectorObservation(generation, clipID: clip.id) {
      let status: OCRJobStatus?
      do {
        status = try await repository.ocrJob(for: clip.id)?.status
      } catch {
        guard isCurrentInspectorObservation(generation, clipID: clip.id) else { return }
        selectedOCRStatus = nil
        isOCRStatusUnavailable = true
        return
      }
      guard isCurrentInspectorObservation(generation, clipID: clip.id) else { return }
      selectedOCRStatus = status
      guard status == .pending else { return }
      do {
        try await ocrRefreshWait()
      } catch {
        return
      }
    }
  }

  private func isCurrentInspectorObservation(_ generation: Int, clipID: UUID) -> Bool {
    !Task.isCancelled && isInspectorPresented && selectedID == clipID
      && generation == inspectorOCRGeneration
  }

  public func attachmentMeta(for id: UUID) async throws -> ClipAttachment? {
    try await repository.attachment(for: id)
  }

  public func ocrText(for id: UUID) async -> String? {
    try? await repository.ocrText(for: id)
  }

  public func loadThumbnail(for clip: ClipSummary) async -> NSImage? {
    guard clip.kind == .image else { return nil }
    let key = clip.id as NSUUID
    if let cached = thumbnails.object(forKey: key) { return cached }
    guard let data = try? await repository.attachmentData(for: clip.id) else { return nil }
    let cgImage = await Task.detached(priority: .userInitiated) {
      Self.makeThumbnailCGImage(from: data, maxPixelSize: 512)
    }.value
    guard let cgImage else { return nil }
    let thumbnail = NSImage(cgImage: cgImage, size: .zero)
    thumbnails.setObject(thumbnail, forKey: key)
    return thumbnail
  }

  /// Large downsampled image for the inspector. Not cached: only one is on
  /// screen at a time, and downsampling keeps a 25 MB capture from decoding
  /// at full size.
  public func loadPreview(for clip: ClipSummary) async -> NSImage? {
    guard clip.kind == .image,
      let data = try? await repository.attachmentData(for: clip.id)
    else {
      return nil
    }
    let cgImage = await Task.detached(priority: .userInitiated) {
      Self.makeThumbnailCGImage(from: data, maxPixelSize: 1_600)
    }.value
    return cgImage.map { NSImage(cgImage: $0, size: .zero) }
  }

  private nonisolated static func makeThumbnailCGImage(from data: Data, maxPixelSize: Int)
    -> CGImage?
  {
    let options: CFDictionary =
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
      return nil
    }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
  }

  /// Appends the next page for the active listing (history, section, search,
  /// collection, or smart collection) without resetting selection.
  public func loadMore() async {
    guard hasMoreItems, !isLoading, !isLoadingMore, let loader = activePageLoader else { return }
    let generation = requestGeneration
    let offset = fetchedOffset
    isLoadingMore = true
    defer { isLoadingMore = false }
    do {
      let page = try await loader(offset)
      guard generation == requestGeneration else { return }
      fetchedOffset += page.count
      let seen = Set(items.map(\.id))
      let excludedID = pendingDelete?.clip.id
      items.append(contentsOf: page.filter { !seen.contains($0.id) && $0.id != excludedID })
      hasMoreItems = page.count == Self.pageSize
    } catch {
      guard generation == requestGeneration else { return }
      errorMessage = "Unable to load older history"
    }
  }

  private func runCollectionListing(id: UUID) async {
    let loader: @MainActor (Int) async throws -> [ClipSummary] = { [repository] offset in
      try await repository.collectionClips(collectionID: id, limit: Self.pageSize, offset: offset)
    }
    activePageLoader = loader
    await replaceItems(isUnfilteredHistory: false, isSearch: false, highlightTerms: []) {
      try await loader(0)
    }
  }

  private func runSmartListing(id: UUID) async {
    guard let saved = smartQueries.first(where: { $0.id == id }) else {
      activeSmartQueryID = nil
      await refresh()
      return
    }
    guard saved.queryVersion == SavedQuery.currentVersion else {
      _ = advanceGeneration()
      clearListing(error: "This saved query needs an update")
      finishLoading()
      return
    }
    do {
      let query = try parser.parse(
        saved.queryText,
        context: SearchParseContext(now: now(), calendar: calendar)
      )
      await runQuery(text: query.text, filters: query.filters)
    } catch {
      _ = advanceGeneration()
      clearListing(error: "This saved query no longer parses")
      finishLoading()
    }
  }

  private func clearListing(error: String) {
    items = []
    selectedID = nil
    hasMoreItems = false
    isShowingUnfilteredHistory = false
    isShowingSearchResults = false
    settledHighlightTerms = []
    activePageLoader = nil
    fetchedOffset = 0
    errorMessage = error
  }

  private func advanceGeneration(preserving prefetch: Task<[ClipSummary], Error>? = nil) -> Int {
    if activePrefetchTask != prefetch {
      activePrefetchTask?.cancel()
      activePrefetchTask = prefetch
    }
    requestGeneration &+= 1
    return requestGeneration
  }

  @discardableResult
  private func runQuery(
    text: [SearchTextClause],
    filters: [SearchFilter],
    selectFirst: Bool = false,
    isSearch: Bool = false,
    highlightTerms: [String] = [],
    prefetched: Task<[ClipSummary], Error>? = nil
  ) async -> Bool {
    let query = SearchQuery(text: text, filters: filters)
    let loader: @MainActor (Int) async throws -> [ClipSummary] = { [repository] offset in
      try await repository.search(query, limit: Self.pageSize, offset: offset)
    }
    activePageLoader = loader
    let unfilteredHistory =
      !isSearch && section == .history && activeCollectionID == nil && activeSmartQueryID == nil
    return await replaceItems(
      selectFirst: selectFirst,
      isUnfilteredHistory: unfilteredHistory,
      isSearch: isSearch,
      highlightTerms: highlightTerms,
      preservingPrefetch: prefetched
    ) {
      if let prefetched {
        return try await prefetched.value
      }
      return try await loader(0)
    }
  }

  @discardableResult
  private func replaceItems(
    selectFirst: Bool = false,
    isUnfilteredHistory: Bool,
    isSearch: Bool,
    highlightTerms: [String],
    preservingPrefetch: Task<[ClipSummary], Error>? = nil,
    _ operation: () async throws -> [ClipSummary]
  ) async -> Bool {
    let generation = advanceGeneration(preserving: preservingPrefetch)
    isLoading = true
    errorMessage = nil
    do {
      let rawItems = try await operation()
      guard generation == requestGeneration else { return false }
      if activePrefetchTask == preservingPrefetch { activePrefetchTask = nil }
      let excludedID = pendingDelete?.clip.id
      let newItems = excludedID.map { id in rawItems.filter { $0.id != id } } ?? rawItems
      if items != newItems { items = newItems }
      fetchedOffset = rawItems.count
      let nextHasMore = rawItems.count == Self.pageSize
      if hasMoreItems != nextHasMore { hasMoreItems = nextHasMore }
      isShowingUnfilteredHistory = isUnfilteredHistory && !newItems.isEmpty
      if isShowingSearchResults != isSearch { isShowingSearchResults = isSearch }
      if settledHighlightTerms != highlightTerms { settledHighlightTerms = highlightTerms }
      if selectFirst {
        let nextSelection = acceptsDelivery ? newItems.first?.id : nil
        if self.selectedID != nextSelection { self.selectedID = nextSelection }
      } else {
        if let selectedID, !newItems.contains(where: { $0.id == selectedID }) {
          self.selectedID = nil
        }
        // As the clipboard surface, Return always has a clip to deliver.
        if acceptsDelivery, self.selectedID == nil { self.selectedID = newItems.first?.id }
      }
    } catch {
      guard generation == requestGeneration else { return false }
      if activePrefetchTask == preservingPrefetch { activePrefetchTask = nil }
      clearListing(error: "Unable to load local history")
    }
    guard generation == requestGeneration else { return false }
    finishLoading()
    return true
  }
}

private enum DeliverablePayload {
  case clip(ClipSummary)
  case snippet(Snippet)
}

private enum HandBackState {
  case allowed
  case refused
  case started
}

private struct TransformSession {
  let clipID: UUID
  var preview: TransformPreview?
  var message: String?
}
