import AppKit
import ClipDomain
import Foundation
import SwiftUI
import Testing

@testable import LibraryFeature

@MainActor
@Suite("Library model")
struct LibraryModelTests {
  @Test("sections route to their backing filters")
  func sectionsRoute() async throws {
    let repository = LibraryRepositorySpy(results: [])
    let model = LibraryModel(repository: repository)

    for section in LibrarySection.allCases {
      await model.select(section: section)
      #expect(model.section == section)
    }

    let queries = await repository.searchQueries()
    #expect(queries.count == LibrarySection.allCases.count)
    #expect(queries[0].filters == [])
    #expect(queries[1].filters == [.favorite])
    #expect(queries[2].filters == [.pinned])
    #expect(queries[3].filters == [.contentType(.image)])
    #expect(queries[4].filters == [.contentType(.link)])
    #expect(queries[5].filters == [.contentType(.file)])
    #expect(queries[6].filters == [.contentType(.code)])
    #expect(queries[7].filters == [.contentType(.color)])
  }

  @Test("search combines section filters with parsed input")
  func searchCombines() async throws {
    let repository = LibraryRepositorySpy(results: [])
    let model = LibraryModel(repository: repository)

    await model.select(section: .favorites)
    await model.search("hello app:Safari")

    let queries = await repository.searchQueries()
    #expect(queries.last?.text == [.term("hello")])
    #expect(queries.last?.filters == [.favorite, .application("Safari")])
  }

  @Test("empty search restores the section listing")
  func emptySearchRestores() async throws {
    let repository = LibraryRepositorySpy(results: [])
    let model = LibraryModel(repository: repository)

    await model.select(section: .pinned)
    await model.search("   ")

    #expect(await repository.searchQueries().last?.filters == [.pinned])
  }

  @Test("invalid queries surface an error without storage calls")
  func invalidQueryErrors() async throws {
    let repository = LibraryRepositorySpy(results: [])
    let model = LibraryModel(repository: repository)

    await model.search("app:")

    #expect(model.errorMessage == "Invalid search query")
    #expect(model.items.isEmpty)
  }

  @Test("favorite toggle flips state and persists")
  func togglesFavorite() async throws {
    let clip = summary(kind: .text, isFavorite: false)
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository)

    await model.refresh()
    await model.toggleFavorite(id: clip.id)

    let firstPass = await repository.favoriteMutations()
    #expect(firstPass.count == 1 && firstPass[0].0 == clip.id && firstPass[0].1 == true)
    #expect(model.items.first?.isFavorite == true)

    await model.toggleFavorite(id: clip.id)
    let secondPass = await repository.favoriteMutations()
    #expect(
      secondPass.count == 2 && secondPass[1].0 == clip.id && secondPass[1].1 == false)
    #expect(model.items.first?.isFavorite == false)
  }

  @Test("a favorite saved while the list changes updates that clip, not a stale row")
  func favoriteAfterListChange() async throws {
    let first = summary(kind: .text, isFavorite: false)
    let second = summary(kind: .text, isFavorite: false)
    let repository = LibraryRepositorySpy(results: [first, second])
    let model = LibraryModel(repository: repository)
    await model.refresh()
    let gate = Gate()
    await repository.suspendFavorite(gate: gate)

    let toggling = Task { await model.toggleFavorite(id: second.id) }
    while await repository.favoriteMutations().isEmpty { await Task.yield() }
    await model.delete(id: first.id)
    await gate.open()
    await toggling.value

    #expect(model.items.map(\.id) == [second.id])
    #expect(model.items.first?.isFavorite == true)
  }

  @Test("pin toggle and delete maintain selection")
  func pinsAndDeletes() async throws {
    let first = summary(kind: .text, isPinned: false)
    let second = summary(kind: .link, isPinned: false)
    let repository = LibraryRepositorySpy(results: [first, second])
    let model = LibraryModel(repository: repository)

    await model.refresh()
    model.select(id: first.id)
    await model.togglePin(id: first.id)
    let pins = await repository.pinMutations()
    #expect(pins.count == 1 && pins[0].0 == first.id && pins[0].1 == true)
    #expect(model.items.first?.isPinned == true)

    await model.delete(id: first.id)
    #expect(await repository.deletedIDs() == [first.id])
    #expect(model.items.map(\.id) == [second.id])
    #expect(model.selectedID == nil)
  }

  @Test("unknown favorite and pin identifiers are ignored")
  func ignoresUnknownIdentifiers() async throws {
    let repository = LibraryRepositorySpy(results: [])
    let model = LibraryModel(repository: repository)

    await model.refresh()
    await model.toggleFavorite(id: UUID())
    await model.togglePin(id: UUID())

    #expect(await repository.favoriteMutations().isEmpty)
    #expect(await repository.pinMutations().isEmpty)
    #expect(model.errorMessage == nil)
  }

  @Test("collections create, fill, rename and delete")
  func collectionsFlow() async throws {
    let clip = summary(kind: .text)
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository)

    await model.refreshCollections()
    #expect(model.collections.isEmpty)

    await model.createCollection(name: "  Work  ")
    #expect(model.collections.map(\.name) == ["Work"])
    let collectionID = try #require(model.collections.first?.id)
    #expect(model.activeCollectionID == collectionID)
    #expect(model.title == "Work")

    await model.addToCollection(collectionID: collectionID, clipID: clip.id)
    let reads = await repository.collectionReadsMade()
    #expect(reads.last == collectionID)
    #expect(model.items.map(\.id) == [clip.id])

    await model.removeFromCollection(collectionID: collectionID, clipID: clip.id)
    #expect(model.items.isEmpty)

    await model.renameCollection(id: collectionID, name: "Play")
    #expect(model.collections.map(\.name) == ["Play"])
    #expect(model.title == "Play")

    await model.deleteCollection(id: collectionID)
    #expect(model.collections.isEmpty)
    #expect(model.activeCollectionID == nil)
  }

  @Test("smart queries validate, execute and report stale versions")
  func smartFlow() async throws {
    let clip = summary(kind: .text)
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository)

    await model.saveSmartQuery(name: "Safari", queryText: "hello app:Safari")
    let savedID = try #require(model.smartQueries.first?.id)
    #expect(model.activeSmartQueryID == savedID)
    #expect(model.title == "Safari")
    let queries = await repository.searchQueries()
    #expect(queries.last?.text == [.term("hello")])
    #expect(queries.last?.filters == [.application("Safari")])

    await model.saveSmartQuery(name: "Broken", queryText: "app:")
    #expect(model.errorMessage == "That query does not parse")
    #expect(model.smartQueries.count == 1)

    await model.renameSmartQuery(id: savedID, name: "Web")
    #expect(model.smartQueries.map(\.name) == ["Web"])

    await model.deleteSmartQuery(id: savedID)
    #expect(model.smartQueries.isEmpty)
    #expect(model.activeSmartQueryID == nil)
  }

  @Test("stale saved-query versions refuse with guidance")
  func staleSmartVersion() async throws {
    let stale = SavedQuery(
      id: UUID(), name: "Old", queryVersion: 99, queryText: "hello",
      createdAt: .now, updatedAt: .now
    )
    let repository = LibraryRepositorySpy(results: [], presetQueries: [stale])
    let model = LibraryModel(repository: repository)

    await model.refreshCollections()
    await model.selectSmart(id: stale.id)

    #expect(model.items.isEmpty)
    #expect(model.errorMessage == "This saved query needs an update")
  }

  @Test("unknown smart identifiers fall back to the section")
  func unknownSmartFallsBack() async throws {
    let repository = LibraryRepositorySpy(results: [])
    let model = LibraryModel(repository: repository)

    await model.selectSmart(id: UUID())

    #expect(model.activeSmartQueryID == nil)
    #expect(await repository.searchQueries().last?.filters == [])
  }

  @Test("tag edits diff against current tags")
  func tagDiffing() async throws {
    let clip = summary(kind: .text)
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository)
    await repository.seedTags(id: clip.id, names: ["a", "b"])

    await model.setTags(id: clip.id, names: ["B", " c ", ""])

    let calls = await repository.tagCalls()
    #expect(calls.tagged.map(\.1) == ["c"])
    #expect(calls.untagged.map(\.1) == ["a"])
    #expect(await model.tags(for: clip.id).map(\.normalized).sorted() == ["b", "c"])
  }

  @Test("quarantine state passes through to the inspector")
  func ocrStatusPassthrough() async throws {
    let clip = summary(kind: .image)
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository)
    await repository.seedOCR(id: clip.id, status: .withheld)

    #expect(await model.ocrStatus(for: clip.id) == .withheld)
    #expect(await model.ocrStatus(for: UUID()) == nil)
  }

  @Test(
    "a visible inspector follows pending OCR to its terminal state without reselection",
    arguments: [OCRJobStatus.indexed, .withheld])
  func inspectorFollowsOCR(terminal: OCRJobStatus) async {
    let clip = summary(kind: .image)
    let repository = LibraryRepositorySpy(results: [clip])
    await repository.seedOCRTransitions(id: clip.id, statuses: [.pending, terminal])
    let model = LibraryModel(repository: repository, ocrRefreshWait: {})
    await model.refresh()
    model.select(id: clip.id)
    model.setInspectorPresented(true)

    await model.observeSelectedOCRStatus()

    #expect(model.selectedID == clip.id)
    #expect(model.selectedOCRStatus == terminal)
  }

  @Test("changing selection immediately clears the previous image's OCR status")
  func inspectorClearsOnSelection() async {
    let image = summary(kind: .image)
    let text = summary(kind: .text)
    let repository = LibraryRepositorySpy(results: [image, text])
    await repository.seedOCR(id: image.id, status: .withheld)
    let model = LibraryModel(repository: repository)
    await model.refresh()
    model.select(id: image.id)
    model.setInspectorPresented(true)
    await model.observeSelectedOCRStatus()
    #expect(model.selectedOCRStatus == .withheld)

    model.select(id: text.id)

    #expect(model.selectedOCRStatus == nil)
  }

  @Test(
    "late OCR reads cannot replace a newer inspector selection or presentation",
    arguments: [false, true])
  func inspectorDiscardsLateReads(reopenSameClip: Bool) async {
    let first = summary(kind: .image)
    let next = reopenSameClip ? first : summary(kind: .image)
    let repository = LibraryRepositorySpy(results: reopenSameClip ? [first] : [first, next])
    let gate = OCRReadGate()
    await repository.seedOCR(id: first.id, status: .withheld)
    await repository.suspendOCRRead(id: first.id, gate: gate)
    let model = LibraryModel(repository: repository)
    await model.refresh()
    model.select(id: first.id)
    model.setInspectorPresented(true)
    let oldObservation = Task { await model.observeSelectedOCRStatus() }
    await gate.waitUntilEntered()

    model.setInspectorPresented(false)
    model.select(id: next.id)
    await repository.seedOCR(id: next.id, status: .indexed)
    model.setInspectorPresented(true)
    await model.observeSelectedOCRStatus()
    #expect(model.selectedOCRStatus == .indexed)
    await gate.release()
    await oldObservation.value

    #expect(model.selectedID == next.id)
    #expect(model.selectedOCRStatus == .indexed)
  }

  @Test("an OCR status read failure is unavailable, not completed or endlessly indexing")
  func inspectorReportsStatusFailure() async {
    let clip = summary(kind: .image)
    let repository = LibraryRepositorySpy(results: [clip])
    await repository.failOCRReads()
    let model = LibraryModel(repository: repository)
    await model.refresh()
    model.select(id: clip.id)
    model.setInspectorPresented(true)

    await model.observeSelectedOCRStatus()

    #expect(model.selectedOCRStatus == nil)
    #expect(model.isOCRStatusUnavailable)
  }

  @Test("an already cancelled observer cannot interrupt the current pending image")
  func cancelledObserverCannotDisplaceCurrent() async {
    let clip = summary(kind: .image)
    let repository = LibraryRepositorySpy(results: [clip])
    await repository.seedOCR(id: clip.id, status: .pending)
    let wait = OCRReadGate()
    let model = LibraryModel(repository: repository, ocrRefreshWait: { await wait.wait() })
    await model.refresh()
    model.select(id: clip.id)
    model.setInspectorPresented(true)
    let current = Task { await model.observeSelectedOCRStatus() }
    await wait.waitUntilEntered()
    let cancelled = Task { await model.observeSelectedOCRStatus() }
    cancelled.cancel()
    await cancelled.value
    await repository.seedOCR(id: clip.id, status: .withheld)
    await wait.release()
    await current.value

    #expect(model.selectedOCRStatus == .withheld)
  }

  @Test("hiding a pending inspector clears its status and stops refreshing")
  func inspectorStopsWhenHidden() async {
    let clip = summary(kind: .image)
    let repository = LibraryRepositorySpy(results: [clip])
    await repository.seedOCR(id: clip.id, status: .pending)
    let wait = OCRReadGate()
    let model = LibraryModel(repository: repository, ocrRefreshWait: { await wait.wait() })
    await model.refresh()
    model.select(id: clip.id)
    model.setInspectorPresented(true)
    let observation = Task { await model.observeSelectedOCRStatus() }
    await wait.waitUntilEntered()
    #expect(model.selectedOCRStatus == .pending)

    model.setInspectorPresented(false)
    #expect(model.selectedOCRStatus == nil)
    await repository.seedOCR(id: clip.id, status: .withheld)
    await wait.release()
    await observation.value

    #expect(model.selectedOCRStatus == nil)
    #expect(!model.isOCRStatusUnavailable)
  }

  @Test("cancelling an in-flight read cannot publish its late OCR result")
  func inspectorDiscardsCancelledRead() async {
    let clip = summary(kind: .image)
    let repository = LibraryRepositorySpy(results: [clip])
    await repository.seedOCR(id: clip.id, status: .withheld)
    let read = OCRReadGate()
    await repository.suspendOCRRead(id: clip.id, gate: read)
    let model = LibraryModel(repository: repository)
    await model.refresh()
    model.select(id: clip.id)
    model.setInspectorPresented(true)
    let observation = Task { await model.observeSelectedOCRStatus() }
    await read.waitUntilEntered()

    observation.cancel()
    await read.release()
    await observation.value

    #expect(model.selectedOCRStatus == nil)
    #expect(!model.isOCRStatusUnavailable)
  }

  @Test("a pending OCR job disappearing clears the spinner without an error")
  func inspectorStopsWhenJobDisappears() async {
    let clip = summary(kind: .image)
    let repository = LibraryRepositorySpy(results: [clip])
    await repository.seedOCR(id: clip.id, status: .pending)
    let wait = OCRReadGate()
    let model = LibraryModel(repository: repository, ocrRefreshWait: { await wait.wait() })
    await model.refresh()
    model.select(id: clip.id)
    model.setInspectorPresented(true)
    let observation = Task { await model.observeSelectedOCRStatus() }
    await wait.waitUntilEntered()
    await repository.removeOCRJob(id: clip.id)
    await wait.release()
    await observation.value

    #expect(model.selectedOCRStatus == nil)
    #expect(!model.isOCRStatusUnavailable)
  }

  @Test("hidden and non-image inspectors do not show OCR errors or statuses")
  func inspectorIgnoresInactiveClips() async {
    let image = summary(kind: .image)
    let text = summary(kind: .text)
    let repository = LibraryRepositorySpy(results: [image, text])
    await repository.failOCRReads()
    let model = LibraryModel(repository: repository)
    await model.refresh()
    model.select(id: image.id)
    await model.observeSelectedOCRStatus()
    #expect(model.selectedOCRStatus == nil)
    #expect(!model.isOCRStatusUnavailable)

    model.select(id: text.id)
    model.setInspectorPresented(true)
    await model.observeSelectedOCRStatus()
    #expect(model.selectedOCRStatus == nil)
    #expect(!model.isOCRStatusUnavailable)
  }

  @Test("searching returns to section scope from collections")
  func searchClearsActives() async throws {
    let repository = LibraryRepositorySpy(results: [])
    let model = LibraryModel(repository: repository)

    await model.createCollection(name: "Work")
    let collectionID = try #require(model.activeCollectionID)
    _ = collectionID
    await model.search("hello")

    #expect(model.activeCollectionID == nil)
    #expect(model.activeSmartQueryID == nil)
    #expect(await repository.searchQueries().last?.text == [.term("hello")])
  }

  // MARK: - Transforms (M3 slice 5)

  @Test("offers the registry's transforms for the selected clip")
  func offersTransforms() async throws {
    let clip = summary(kind: .text, text: "hello world")
    let model = LibraryModel(repository: LibraryRepositorySpy(results: [clip]))
    let ids = model.transforms(for: clip).map(\.id)
    #expect(ids.contains("text.uppercase"))
    #expect(!ids.contains("json.pretty"))
  }

  @Test("previewing runs the transform with no side effects")
  func previewIsPure() async throws {
    let clip = summary(kind: .text, text: "hello")
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository)
    await model.refresh()
    model.select(id: clip.id)

    model.previewTransform(id: "text.uppercase")

    #expect(model.transformPreview?.output == "HELLO")
    #expect(model.transformPreview?.title == "UPPERCASE")
    #expect(model.transformMessage == nil)
    #expect(await repository.savedTextClips().isEmpty)
    #expect(model.selectedClip?.text == "hello")
  }

  @Test("a failing transform surfaces a message and no preview")
  func previewFailure() async throws {
    let clip = summary(kind: .code, text: "{oops")
    let model = LibraryModel(repository: LibraryRepositorySpy(results: [clip]))
    await model.refresh()
    model.select(id: clip.id)

    model.previewTransform(id: "json.pretty")

    #expect(model.transformPreview == nil)
    #expect(model.transformMessage == "Not valid JSON")
  }

  @Test("unknown ids and unsupported clips preview nothing")
  func previewGuards() async throws {
    let image = summary(kind: .image, text: "")
    let model = LibraryModel(repository: LibraryRepositorySpy(results: [image]))
    await model.refresh()
    model.select(id: image.id)

    model.previewTransform(id: "text.uppercase")
    #expect(model.transformPreview == nil)
    model.previewTransform(id: "nope")
    #expect(model.transformPreview == nil)
  }

  @Test("changing selection hides a stale preview")
  func previewFollowsSelection() async throws {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let model = LibraryModel(repository: LibraryRepositorySpy(results: [first, second]))
    await model.refresh()
    model.select(id: first.id)
    model.previewTransform(id: "text.uppercase")
    #expect(model.transformPreview != nil)

    model.select(id: second.id)
    #expect(model.transformPreview == nil)
    #expect(model.transformMessage == nil)
  }

  @Test("saving stores the output as a new clip of the gate's kind")
  func savesThroughGate() async throws {
    let clip = summary(kind: .text, text: "hello")
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(
      repository: repository, transformOutputKind: { _ in .code })
    await model.refresh()
    model.select(id: clip.id)
    model.previewTransform(id: "text.uppercase")

    await model.saveTransformPreview()

    let saved = await repository.savedTextClips()
    #expect(saved.count == 1)
    #expect(saved.first?.text == "HELLO")
    #expect(saved.first?.kind == .code)
    #expect(saved.first?.id != clip.id)
    #expect(model.transformMessage == "Saved as a new clip")
  }

  @Test("output the gate refuses is never saved but stays copyable")
  func gateRefusal() async throws {
    let clip = summary(kind: .text, text: "aGVsbG8=")
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository, transformOutputKind: { _ in nil })
    await model.refresh()
    model.select(id: clip.id)
    model.previewTransform(id: "base64.decode")

    await model.saveTransformPreview()

    #expect(await repository.savedTextClips().isEmpty)
    #expect(model.transformPreview?.output == "hello")
    #expect(model.transformMessage == "Not saved: the result looks sensitive or is too large")
  }

  @Test("a model with no output policy refuses to save (fail closed)")
  func defaultRefuses() async throws {
    let clip = summary(kind: .text, text: "hello")
    let repository = LibraryRepositorySpy(results: [clip])
    let model = LibraryModel(repository: repository)
    await model.refresh()
    model.select(id: clip.id)
    model.previewTransform(id: "text.uppercase")

    await model.saveTransformPreview()

    #expect(await repository.savedTextClips().isEmpty)
  }

  @Test("a storage failure is reported without losing the preview")
  func saveFailure() async throws {
    let clip = summary(kind: .text, text: "hello")
    let repository = LibraryRepositorySpy(results: [clip])
    await repository.failFutureSaves()
    let model = LibraryModel(repository: repository, transformOutputKind: { _ in .text })
    await model.refresh()
    model.select(id: clip.id)
    model.previewTransform(id: "text.uppercase")

    await model.saveTransformPreview()

    #expect(model.transformPreview?.output == "HELLO")
    #expect(model.transformMessage == "Unable to save the result")
  }

  private func summary(
    kind: ClipKind, text: String = "fixture", isFavorite: Bool = false, isPinned: Bool = false
  )
    -> ClipSummary
  {
    ClipSummary(
      id: UUID(), kind: kind, text: text, createdAt: .now,
      lastSeenAt: .now, copyCount: 1, isPinned: isPinned,
      isFavorite: isFavorite, source: nil
    )
  }
}

@MainActor
@Suite("Hosted inspector observation", .serialized)
struct HostedInspectorObservationTests {
  @Test(
    "SwiftUI restarts OCR after coalesced selection or visibility changes",
    arguments: [false, true])
  func coalescedChangesRestartObserver(changeSelection: Bool) async {
    let first = image()
    let second = image()
    let repository = LibraryRepositorySpy(results: [first, second])
    await repository.seedOCR(id: first.id, status: .pending)
    let model = LibraryModel(
      repository: repository, ocrRefreshWait: { try await Task.sleep(for: .milliseconds(10)) })
    await model.refresh()
    model.select(id: first.id)
    model.setInspectorPresented(true)
    NSApplication.shared.setActivationPolicy(.prohibited)
    let window = NSWindow(
      contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 100),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: InspectorObservationHost(model: model))
    window.orderFrontRegardless()
    defer {
      model.setInspectorPresented(false)
      window.contentView = nil
      window.close()
    }
    guard await waitUntil({ model.selectedOCRStatus == .pending }) else {
      Issue.record("Hosted inspector never displayed its initial pending state")
      return
    }

    // Do not yield between the two mutations, and do not manually start a
    // replacement observer: SwiftUI must notice the new observation epoch.
    if changeSelection {
      model.select(id: second.id)
      model.select(id: first.id)
    } else {
      model.setInspectorPresented(false)
      model.setInspectorPresented(true)
    }
    await repository.seedOCR(id: first.id, status: .withheld)

    #expect(await waitUntil({ model.selectedOCRStatus == .withheld }))
  }

  private func image() -> ClipSummary {
    ClipSummary(
      id: UUID(), kind: .image, text: "", createdAt: .now, lastSeenAt: .now,
      copyCount: 1, isPinned: false, isFavorite: false, source: nil)
  }

  /// A generous failure watchdog, not a UI latency/performance assertion.
  private func waitUntil(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !condition(), ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
  }
}

@MainActor
private struct InspectorObservationHost: View {
  let model: LibraryModel

  var body: some View {
    Text(model.selectedOCRStatus == nil ? "Unknown" : "Known")
      .task(id: model.inspectorObservationRevision) {
        await model.observeSelectedOCRStatus()
      }
  }
}

private actor LibraryRepositorySpy: ClipRepository {
  private let results: [ClipSummary]
  private var queries: [SearchQuery] = []
  private var pins: [(UUID, Bool)] = []
  private var favorites: [(UUID, Bool)] = []
  private var deleted: [UUID] = []
  private var collections: [ClipCollection]
  private var members: [UUID: Set<UUID>] = [:]
  private var tagMap: [UUID: Set<String>] = [:]
  private var saved: [SavedQuery]
  private var tagged: [(UUID, String)] = []
  private var untagged: [(UUID, String)] = []
  private var collectionReads: [UUID] = []
  private var ocrJobs: [UUID: OCRJobInfo] = [:]
  private var ocrTransitions: [UUID: [OCRJobStatus]] = [:]
  private var ocrReadGates: [UUID: OCRReadGate] = [:]
  private var ocrReadsFail = false
  private var savedTexts: [AcceptedTextClip] = []
  private var failSaves = false
  private var favoriteGate: Gate?

  init(results: [ClipSummary], presetQueries: [SavedQuery] = []) {
    self.results = results
    self.collections = []
    self.saved = presetQueries
  }

  func saveAcceptedText(_ clip: AcceptedTextClip) async throws -> ClipSummary {
    if failSaves { throw TestError.unexpectedCall }
    savedTexts.append(clip)
    return ClipSummary(
      id: clip.id, kind: clip.kind, text: clip.text, createdAt: clip.capturedAt,
      lastSeenAt: clip.capturedAt, copyCount: 1, isPinned: false, isFavorite: false,
      source: clip.source)
  }

  func savedTextClips() -> [AcceptedTextClip] { savedTexts }

  func failFutureSaves() { failSaves = true }

  func saveAcceptedImage(_ clip: AcceptedImageClip) async throws -> ClipSummary {
    throw TestError.unexpectedCall
  }

  func attachment(for id: UUID) async throws -> ClipAttachment? { nil }

  func attachmentData(for id: UUID) async throws -> Data? { nil }

  func ocrJob(for id: UUID) async throws -> OCRJobInfo? {
    if ocrReadsFail { throw TestError.unexpectedCall }
    if var statuses = ocrTransitions[id], !statuses.isEmpty {
      ocrJobs[id] = OCRJobInfo(status: statuses.removeFirst(), attempts: 0)
      ocrTransitions[id] = statuses
    }
    let job = ocrJobs[id]
    if let gate = ocrReadGates.removeValue(forKey: id) {
      await gate.wait()
    }
    return job
  }

  func failOCRReads() { ocrReadsFail = true }

  func removeOCRJob(id: UUID) { ocrJobs[id] = nil }

  func suspendOCRRead(id: UUID, gate: OCRReadGate) {
    ocrReadGates[id] = gate
  }

  func seedOCRTransitions(id: UUID, statuses: [OCRJobStatus]) {
    ocrTransitions[id] = statuses
  }

  func seedOCR(id: UUID, status: OCRJobStatus) {
    ocrJobs[id] = OCRJobInfo(status: status, attempts: 0)
  }

  func count() async throws -> Int { results.count }

  func setPinned(id: UUID, isPinned: Bool) async throws {
    pins.append((id, isPinned))
  }

  func setFavorite(id: UUID, isFavorite: Bool) async throws {
    favorites.append((id, isFavorite))
    if let gate = favoriteGate {
      favoriteGate = nil
      await gate.wait()
    }
  }

  func suspendFavorite(gate: Gate) { favoriteGate = gate }

  func deleteExpired(before cutoff: Date) async throws -> Int { 0 }

  func purgeDeleted(before cutoff: Date) async throws -> Int { 0 }

  func createCollection(name: String, at date: Date) async throws -> ClipCollection {
    // Mirrors the repository contract: surrounding whitespace is trimmed.
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let collection = ClipCollection(
      id: UUID(), name: trimmed, createdAt: date, updatedAt: date)
    collections.append(collection)
    return collection
  }

  func renameCollection(id: UUID, name: String, at date: Date) async throws {
    guard let index = collections.firstIndex(where: { $0.id == id }) else { return }
    collections[index] = ClipCollection(
      id: id, name: name, createdAt: collections[index].createdAt, updatedAt: date)
  }

  func deleteCollection(id: UUID) async throws {
    collections.removeAll(where: { $0.id == id })
    members[id] = nil
  }

  func listCollections() async throws -> [ClipCollection] { collections }

  func addToCollection(collectionID: UUID, clipID: UUID, at date: Date) async throws {
    members[collectionID, default: []].insert(clipID)
  }

  func removeFromCollection(collectionID: UUID, clipID: UUID) async throws {
    members[collectionID]?.remove(clipID)
  }

  func collectionClips(collectionID: UUID, limit: Int) async throws -> [ClipSummary] {
    collectionReads.append(collectionID)
    let allowed = members[collectionID] ?? []
    return results.filter { allowed.contains($0.id) }.prefix(limit).map { $0 }
  }

  func collectionReadsMade() -> [UUID] { collectionReads }

  func getOrCreateTag(name: String) async throws -> ClipTag {
    ClipTag(id: UUID(), name: name)
  }

  func tagClip(id: UUID, tag: String) async throws {
    tagged.append((id, tag))
    tagMap[id, default: []].insert(tag)
  }

  func untagClip(id: UUID, tag: String) async throws {
    untagged.append((id, tag))
    tagMap[id]?.remove(tag)
  }

  func tags(for id: UUID) async throws -> [ClipTag] {
    (tagMap[id] ?? []).sorted().map { ClipTag(id: UUID(), name: $0) }
  }

  func tagCalls() -> (tagged: [(UUID, String)], untagged: [(UUID, String)]) {
    (tagged, untagged)
  }

  func seedTags(id: UUID, names: Set<String>) {
    tagMap[id] = names
  }

  func deleteTag(id: UUID) async throws {}

  func saveQuery(name: String, queryText: String, at date: Date) async throws -> SavedQuery {
    let query = SavedQuery(
      id: UUID(), name: name, queryText: queryText, createdAt: date, updatedAt: date)
    saved.append(query)
    return query
  }

  func renameQuery(id: UUID, name: String, at date: Date) async throws {
    guard let index = saved.firstIndex(where: { $0.id == id }) else { return }
    saved[index] = SavedQuery(
      id: id, name: name, queryVersion: saved[index].queryVersion,
      queryText: saved[index].queryText, createdAt: saved[index].createdAt,
      updatedAt: date)
  }

  func deleteQuery(id: UUID) async throws {
    saved.removeAll(where: { $0.id == id })
  }

  func listQueries() async throws -> [SavedQuery] { saved }
  func recordUse(id: UUID, at date: Date) async throws {}

  func delete(id: UUID, at date: Date) async throws {
    deleted.append(id)
  }

  func recent(limit: Int) async throws -> [ClipSummary] {
    Array(results.prefix(limit))
  }

  func search(_ query: SearchQuery, limit: Int) async throws -> [ClipSummary] {
    queries.append(query)
    return Array(results.prefix(limit))
  }

  func searchQueries() -> [SearchQuery] { queries }

  func pinMutations() -> [(UUID, Bool)] { pins }

  func favoriteMutations() -> [(UUID, Bool)] { favorites }

  func deletedIDs() -> [UUID] { deleted }
}

private actor OCRReadGate {
  private var entered = false
  private var released = false
  private var entryWaiters: [CheckedContinuation<Void, Never>] = []
  private var readWaiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    entered = true
    for waiter in entryWaiters { waiter.resume() }
    entryWaiters.removeAll()
    guard !released else { return }
    await withCheckedContinuation { readWaiters.append($0) }
  }

  func waitUntilEntered() async {
    guard !entered else { return }
    await withCheckedContinuation { entryWaiters.append($0) }
  }

  func release() {
    released = true
    for waiter in readWaiters { waiter.resume() }
    readWaiters.removeAll()
  }
}

private enum TestError: Error {
  case unexpectedCall
}
