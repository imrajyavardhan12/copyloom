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

  // MARK: - Library as the clipboard surface (trial, ADR 0009)

  private struct Surface {
    let model: LibraryModel
    let repository: LibraryRepositorySpy
    /// Retained here because `LibraryModel.delivery` is weak.
    let delivery: LibraryDeliverySpy
  }

  private func makeSurface(
    _ results: [ClipSummary],
    filtersByText: Bool = false,
    onDismiss: @escaping @MainActor (Bool) -> Void = { _ in }
  ) -> Surface {
    let repository = LibraryRepositorySpy(results: results, filtersByText: filtersByText)
    let delivery = LibraryDeliverySpy()
    let model = LibraryModel(repository: repository)
    model.setDelivery(delivery, onDismiss: onDismiss)
    return Surface(model: model, repository: repository, delivery: delivery)
  }

  @Test("a summon opens History with the first result selected, whatever was open before")
  func summonResetsToHistory() async {
    let pinned = summary(kind: .text, text: "pinned", isPinned: true)
    let recent = summary(kind: .text, text: "recent")
    let surface = makeSurface([pinned, recent])
    await surface.model.select(section: .images)
    surface.model.select(id: recent.id)

    await surface.model.summon().value

    #expect(surface.model.section == .history)
    #expect(surface.model.selectedID == pinned.id)
    #expect(await surface.repository.searchQueries().last?.filters == [])
  }

  @Test("Return delivers the selection, records a use and dismisses")
  func deliveryRecordsUse() async {
    let clip = summary(kind: .text, text: "hello")
    var dismissed = false
    let surface = makeSurface([clip]) { _ in dismissed = true }
    await surface.model.summon().value

    await surface.model.activateSelected(mode: .copyOnly)

    #expect(surface.delivery.delivered.map(\.id) == [clip.id])
    #expect(surface.delivery.modes == [.copyOnly])
    #expect(await surface.repository.usedIDs() == [clip.id])
    #expect(dismissed)
  }

  @Test("a delivery that fails, such as a missing image, records no use and stays open")
  func failedDeliveryRecordsNoUse() async {
    let image = summary(kind: .image)
    var dismissed = false
    let surface = makeSurface([image]) { _ in dismissed = true }
    surface.delivery.fails = true
    await surface.model.summon().value

    await surface.model.activateSelected(mode: .primary)

    #expect(await surface.repository.usedIDs().isEmpty)
    #expect(!dismissed)
    #expect(surface.model.deliveryError != nil)
  }

  @Test("Return pressed before a summon's results land pastes the first new result")
  func returnDuringSummonLoad() async {
    let clip = summary(kind: .text, text: "newest")
    let surface = makeSurface([clip])

    let load = surface.model.summon()
    await surface.model.activateSelected()
    await load.value

    #expect(surface.delivery.delivered.map(\.id) == [clip.id])
  }

  @Test(
    "warm summon keeps History rows visible while blocking arrows and selecting the fresh top clip"
  )
  func warmSummonReusesRowsSafely() async {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let newest = summary(kind: .text, text: "newest")
    let surface = makeSurface([first, second])
    await surface.model.summon().value
    surface.model.select(id: second.id)

    await surface.repository.replaceResults([newest, first, second])
    let load = surface.model.summon()
    // Existing History rows remain mounted, but arrows cannot move while loading.
    #expect(surface.model.isLoading)
    #expect(surface.model.items.map(\.id) == [first.id, second.id])
    #expect(surface.model.selectedID == first.id)
    surface.model.moveSelection(by: 1)
    #expect(surface.model.selectedID == first.id)

    await load.value
    #expect(!surface.model.isLoading)
    #expect(surface.model.items.map(\.id) == [newest.id, first.id, second.id])
    #expect(surface.model.selectedID == newest.id)
  }

  @Test("summoning from another section drops its stale list immediately")
  func summonDropsNonHistoryList() async {
    let clip = summary(kind: .text, text: "one")
    let surface = makeSurface([clip])
    await surface.model.select(section: .images)

    let load = surface.model.summon()
    surface.model.moveSelection(by: 1)

    #expect(surface.model.items.isEmpty)
    #expect(surface.model.isLoading)
    #expect(surface.model.selectedID == nil)
    await load.value
  }

  @Test("Return and ⌘1 during a warm summon wait and deliver the fresh top clip")
  func warmSummonDeliveryWaitsForFreshTopClip() async {
    let old = summary(kind: .text, text: "old")
    let newest = summary(kind: .text, text: "newest")
    let surface = makeSurface([old])
    await surface.model.summon().value

    let gate = Gate()
    await surface.repository.replaceResults([newest, old])
    await surface.repository.suspendSearch(call: 2, gate: gate)

    let load = surface.model.summon()
    #expect(surface.model.items.map(\.id) == [old.id])
    #expect(surface.model.selectedID == old.id)

    let deliver = Task { await surface.model.activate(index: 0) }
    await Task.yield()
    await gate.open()
    await load.value
    await deliver.value

    #expect(surface.delivery.delivered.map(\.id) == [newest.id])
  }

  @Test("summoning after a direct search drops stale search results and resets settled terms")
  func summonDropsDirectSearchList() async {
    let alpha = summary(kind: .text, text: "alpha")
    let beta = summary(kind: .text, text: "beta")
    let surface = makeSurface([alpha, beta])
    await surface.model.summon().value
    await surface.model.search("beta")

    #expect(surface.model.isShowingSearchResults)
    #expect(surface.model.settledHighlightTerms == ["beta"])

    let load = surface.model.summon()
    #expect(surface.model.items.isEmpty)
    #expect(!surface.model.isShowingSearchResults)
    #expect(surface.model.settledHighlightTerms.isEmpty)
    await load.value
    #expect(surface.model.items.map(\.id) == [alpha.id, beta.id])
  }

  @Test("deleting the selected clip selects its neighbour, so Return still has a clip")
  func deleteKeepsASelection() async {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let third = summary(kind: .text, text: "three")
    let surface = makeSurface([first, second, third])
    await surface.model.summon().value
    surface.model.select(id: second.id)

    await surface.model.delete(id: second.id)
    #expect(surface.model.selectedID == third.id)
    await surface.model.delete(id: third.id)
    #expect(surface.model.selectedID == first.id)
  }

  @Test("scheduled delete can be undone without deleting from the repository")
  func scheduledDeleteUndoRestoresClip() async {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let surface = makeSurface([first, second])
    await surface.model.summon().value

    await surface.model.scheduleDelete(id: first.id, timeout: .seconds(60))
    #expect(surface.model.items.map(\.id) == [second.id])
    #expect(surface.model.selectedID == second.id)
    #expect(surface.model.pendingDelete?.clip.id == first.id)
    #expect(await surface.repository.deletedIDs().isEmpty)

    surface.model.undoPendingDelete()
    #expect(surface.model.pendingDelete == nil)
    #expect(surface.model.items.map(\.id) == [first.id, second.id])
    #expect(surface.model.selectedID == first.id)
    #expect(await surface.repository.deletedIDs().isEmpty)
  }

  @Test("scheduling a second delete commits the first immediately")
  func secondScheduledDeleteCommitsFirst() async {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let surface = makeSurface([first, second])
    await surface.model.summon().value

    await surface.model.scheduleDelete(id: first.id, timeout: .seconds(60))
    await surface.model.scheduleDelete(id: second.id, timeout: .seconds(60))
    #expect(await surface.repository.deletedIDs() == [first.id])

    await surface.model.commitPendingDelete()
    #expect(await surface.repository.deletedIDs() == [first.id, second.id])
    #expect(surface.model.pendingDelete == nil)
  }

  @Test("switching sections auto-commits a pending delete instead of leaking it across scopes")
  func scopeChangeCommitsPendingDelete() async {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let surface = makeSurface([first, second])
    await surface.model.summon().value

    await surface.model.scheduleDelete(id: first.id, timeout: .seconds(60))
    #expect(surface.model.pendingDelete?.clip.id == first.id)

    await surface.model.select(section: .images)
    #expect(surface.model.pendingDelete == nil)
    #expect(await surface.repository.deletedIDs() == [first.id])
  }

  @Test("a superseded summon still commits its pending delete and never resurrects the clip")
  func supersededSummonStillCommitsPendingDelete() async {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let surface = makeSurface([first, second])
    await surface.model.summon().value

    await surface.model.scheduleDelete(id: first.id, timeout: .seconds(60))
    let firstSummon = surface.model.summon()
    let secondSummon = surface.model.summon()
    await firstSummon.value
    await secondSummon.value

    #expect(surface.model.pendingDelete == nil)
    #expect(await surface.repository.deletedIDs() == [first.id])
  }

  @Test("snippets support CRUD, search filtering, arrow navigation, and dynamic token delivery")
  func snippetsWorkflowAndDelivery() async {
    let repo = LibraryRepositorySpy(results: [summary(kind: .text, text: "history")])
    let delivery = LibraryDeliverySpy()
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let fixedDate = calendar.date(
      from: DateComponents(year: 2026, month: 12, day: 7, hour: 8, minute: 30))!
    var dismissed = false
    let model = LibraryModel(
      repository: repo,
      now: { fixedDate },
      calendar: calendar,
      clipboardRead: { .text("copied {{date}}") }
    )
    model.setDelivery(delivery) { _ in dismissed = true }

    await model.selectSnippets()
    #expect(model.isShowingSnippets)
    #expect(model.title == "Snippets")

    let createdFirst = await model.createSnippet(
      title: "Standup", keyword: ";su", body: "Date {{date}} — {{clipboard}}", isCode: false)
    let createdSecond = await model.createSnippet(
      title: "SQL", keyword: nil, body: "SELECT 1; type:json", isCode: true)
    #expect(createdFirst && createdSecond)
    #expect(model.filteredSnippets.count == 2)

    // Duplicate keyword reports fixed form error without overwriting existing snippet.
    let duplicate = await model.createSnippet(
      title: "Dup", keyword: ";SU", body: "nope", isCode: false)
    #expect(!duplicate)
    #expect(model.snippetFormError == "That keyword is already used by another snippet")

    // Arrow navigation moves selection within filtered snippets.
    let initialSelected = model.selectedSnippetID
    model.moveSelection(by: 1)
    #expect(model.selectedSnippetID != initialSelected)

    // Search filters snippets including key:value tokens (not stripped as clip filters).
    await model.search("type:json")
    #expect(model.filteredSnippets.count == 1)
    #expect(model.filteredSnippets[0].title == "SQL")
    #expect(model.settledHighlightTerms == ["type:json"])

    // Creating a non-matching snippet while filtered does not select an invisible ID.
    let createdHidden = await model.createSnippet(
      title: "Hidden", keyword: nil, body: "unrelated", isCode: false)
    #expect(createdHidden)
    #expect(model.selectedSnippetID == model.filteredSnippets[0].id)

    // ⇧↩ queuing returns nil in Snippets; ⌘1 activates by index.
    #expect(await model.settledSelectionID() == nil)
    await model.search(";su")
    #expect(model.filteredSnippets.count == 1)
    await model.activate(index: 0)
    #expect(delivery.delivered.map(\.text) == ["Date 2026-12-07 — copied {{date}}"])
    #expect(await repo.snippetUsedIDs() == [model.filteredSnippets[0].id])
    #expect(model.filteredSnippets[0].useCount == 1)
    #expect(dismissed)

    // Deleting the selected snippet selects its neighbor.
    await model.search("")
    let firstID = model.filteredSnippets[0].id
    let secondID = model.filteredSnippets[1].id
    model.selectSnippet(id: firstID)
    await model.deleteSnippet(id: firstID)
    #expect(model.selectedSnippetID == secondID)

    // Summon always returns to clean History.
    await model.summon().value
    #expect(!model.isShowingSnippets)
    #expect(model.section == .history)
  }

  @Test("creating a snippet from History preserves active search and cycling includes Snippets")
  func snippetCreationPreservesHistoryAndCyclingIncludesSnippets() async {
    let alpha = summary(kind: .text, text: "alpha note")
    let beta = summary(kind: .text, text: "beta note")
    let repo = LibraryRepositorySpy(results: [alpha, beta], filtersByText: true)
    let model = LibraryModel(repository: repo)
    await model.search("alpha")
    model.select(id: alpha.id)

    let created = await model.createSnippet(
      title: "From History", keyword: nil, body: alpha.text, isCode: false)
    #expect(created)
    #expect(!model.isShowingSnippets)
    #expect(model.items.map(\.id) == [alpha.id])
    #expect(model.isShowingSearchResults)
    #expect(model.settledHighlightTerms == ["alpha"])
    #expect(model.selectedID == alpha.id)

    // ⌘[ from History wraps to Snippets; ⌘] returns to History.
    await model.cycleSection(by: -1)
    #expect(model.isShowingSnippets)
    await model.cycleSection(by: 1)
    #expect(!model.isShowingSnippets)
    #expect(model.section == .history)
  }

  @Test("snippet delivery reports protected, empty, oversized, and failed deliveries cleanly")
  func snippetDeliveryErrors() async {
    @MainActor final class Box {
      var value: SnippetClipboardRead = .protected
    }
    let repo = LibraryRepositorySpy(results: [])
    let delivery = LibraryDeliverySpy()
    let clipboard = Box()
    let model = LibraryModel(repository: repo, clipboardRead: { clipboard.value })
    var dismissed = false
    model.setDelivery(delivery) { _ in dismissed = true }
    await model.selectSnippets()

    _ = await model.createSnippet(
      title: "Clip Ref", keyword: nil, body: "{{clipboard}}", isCode: false)
    await model.activateSelected()
    #expect(model.deliveryError == "Clipboard holds protected content; snippet was not pasted")
    #expect(delivery.delivered.isEmpty)
    #expect(!dismissed)

    clipboard.value = .empty
    await model.activateSelected()
    #expect(model.deliveryError == "Nothing to paste from this snippet")

    clipboard.value = .tooLarge
    await model.activateSelected()
    #expect(model.deliveryError == "Rendered snippet is too large to paste")

    clipboard.value = .text("ok")
    delivery.fails = true
    await model.activateSelected()
    #expect(model.deliveryError == "Unable to deliver the selected snippet")
    #expect(await repo.snippetUsedIDs().isEmpty)
  }

  @Test("confirming an import while viewing Snippets refreshes the snippet list")
  func confirmImportRefreshesSnippetsWhenActive() async {
    let repo = LibraryRepositorySpy(results: [])
    let plan = LibraryImportSummary(
      clipsInArchive: 0, clipsAdded: 0, clipsAlreadyPresent: 0, imagesQueuedForOCR: 0,
      rejectedByPrivacy: 0, rejectedInvalid: 0, collectionsAdded: 0, queriesAdded: 0,
      queriesSkipped: 0, snippetsAdded: 1, retentionAtRisk: 0, unlistedFiles: 0)
    let model = LibraryModel(
      repository: repo,
      libraryImportPlanner: { _, _ in plan },
      libraryImporter: { _, _ in
        _ = try await repo.createSnippet(
          title: "Imported", keyword: ";imp", body: "Hello {{date}}", isCode: false, at: .now)
        return plan
      }
    )
    await model.selectSnippets()
    #expect(model.filteredSnippets.isEmpty)

    let folder = URL(fileURLWithPath: "/tmp/archive")
    await model.prepareImport(from: folder)
    await model.confirmImport()

    #expect(model.isShowingSnippets)
    #expect(model.filteredSnippets.map(\.title) == ["Imported"])
  }

  @Test(
    "Return right after typing delivers the typed query's result, never the old selection",
    arguments: [ClipDeliveryMode.primary, .copyOnly])
  func returnAfterTypingUsesCurrentQuery(mode: ClipDeliveryMode) async {
    let alpha = summary(kind: .text, text: "alpha")
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([alpha, bravo], filtersByText: true)
    await surface.model.summon().value
    #expect(surface.model.selectedID == alpha.id)

    surface.model.updateQuery("bravo")  // still inside the debounce
    await surface.model.activateSelected(mode: mode)

    #expect(surface.delivery.delivered.map(\.id) == [bravo.id])
    #expect(surface.delivery.modes == [mode])
  }

  @Test("Return after typing a query with no matches writes nothing and stays open")
  func returnAfterTypingNoMatches() async {
    let alpha = summary(kind: .text, text: "alpha")
    var dismissed = false
    let surface = makeSurface([alpha], filtersByText: true) { _ in dismissed = true }
    await surface.model.summon().value

    surface.model.updateQuery("zulu")
    await surface.model.activateSelected()

    #expect(surface.delivery.delivered.isEmpty)
    #expect(await surface.repository.usedIDs().isEmpty)
    #expect(!dismissed)
  }

  @Test("⌘1–9 right after typing counts rows of the typed query's results")
  func numberAfterTypingUsesCurrentQuery() async {
    let alpha = summary(kind: .text, text: "alpha")
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([alpha, bravo], filtersByText: true)
    await surface.model.summon().value

    surface.model.updateQuery("bravo")
    await surface.model.activate(index: 1)
    #expect(surface.delivery.delivered.isEmpty)

    await surface.model.activate(index: 0)
    #expect(surface.delivery.delivered.map(\.id) == [bravo.id])
  }

  @Test(
    "Return still delivers when another History load (the view's first show) supersedes the summon's"
  )
  func supersededSummonLoad() async {
    let clip = summary(kind: .text, text: "newest")
    let surface = makeSurface([clip])

    let gate = Gate()
    await surface.repository.suspendSearch(call: 2, gate: gate)

    let load = surface.model.summon()
    await load.value  // ensure summon's search is call 1 before starting viewRefresh (call 2)
    let load2 = surface.model.summon()
    // Re-trigger: call 2 is held; viewRefresh will be call 3 (unheld) or hold call 2 directly:
    let viewRefresh = Task { await surface.model.refresh() }
    let paste = Task { await surface.model.activateSelected() }
    await Task.yield()
    await gate.open()
    await load2.value
    await viewRefresh.value
    await paste.value

    #expect(surface.delivery.delivered.map(\.id) == [clip.id])
  }

  @Test("Return right after opening a collection waits for its items")
  func returnAfterOpeningCollection() async throws {
    let recent = summary(kind: .text, text: "recent")
    let saved = summary(kind: .text, text: "saved")
    let surface = makeSurface([recent, saved])
    await surface.model.summon().value
    await surface.model.createCollection(name: "Snippets")
    let collectionID = try #require(surface.model.collections.first?.id)
    await surface.model.addToCollection(collectionID: collectionID, clipID: saved.id)

    let gate = OCRReadGate()
    await surface.repository.suspendNextCollectionRead(gate: gate)

    let open = Task { await surface.model.selectCollection(id: collectionID) }
    await gate.waitUntilEntered()
    try #require(surface.model.isLoading)  // the collection's load is in flight
    let paste = Task { await surface.model.activateSelected() }
    await Task.yield()
    await gate.release()
    await open.value
    await paste.value

    #expect(surface.delivery.delivered.map(\.id) == [saved.id])
  }

  @Test("text typed after Return doesn't change the clip Return picked")
  func typingAfterReturn() async throws {
    let alpha = summary(kind: .text, text: "alpha")
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([alpha, bravo], filtersByText: true)
    await surface.model.summon().value

    surface.model.updateQuery("bravo")
    let paste = Task { await surface.model.activateSelected() }
    await Task.yield()
    try #require(surface.model.isDelivering)  // Return is waiting for "bravo"
    surface.model.updateQuery("bravo next words")
    await paste.value

    #expect(surface.delivery.delivered.map(\.id) == [bravo.id])
  }

  @Test("⇧↩ right after typing queues the typed query's selection")
  func queueAfterTypingUsesCurrentQuery() async {
    let alpha = summary(kind: .text, text: "alpha")
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([alpha, bravo], filtersByText: true)
    await surface.model.summon().value

    surface.model.updateQuery("bravo")

    #expect(await surface.model.settledSelectionID() == bravo.id)
  }

  @Test(
    "picking a collection cancels and clears a pending typed search, so Return uses the collection")
  func collectionClearsTypedSearch() async throws {
    let alpha = summary(kind: .text, text: "alpha")
    let saved = summary(kind: .text, text: "saved")
    let surface = makeSurface([alpha, saved], filtersByText: true)
    await surface.model.summon().value
    await surface.model.createCollection(name: "Snippets")
    let collectionID = try #require(surface.model.collections.first?.id)
    await surface.model.addToCollection(collectionID: collectionID, clipID: saved.id)
    surface.model.updateQuery("alp")
    let clears = surface.model.searchClearRevision

    await surface.model.selectCollection(id: collectionID)
    #expect(surface.model.searchClearRevision == clears + 1)
    surface.model.updateQuery("")  // the view clears its field
    await surface.model.activateSelected()

    #expect(surface.delivery.delivered.map(\.id) == [saved.id])
  }

  @Test("⇧↩ queues the selection for the text at the press, not text typed after it")
  func queueSnapshotsTypedText() async {
    let alpha = summary(kind: .text, text: "alpha")
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([alpha, bravo], filtersByText: true)
    await surface.model.summon().value

    surface.model.updateQuery("bravo")
    let queued = Task { await surface.model.settledSelectionID() }
    await Task.yield()  // if it hadn't started waiting, the later text would win
    surface.model.updateQuery("bravo next words")

    #expect(await queued.value == bravo.id)
  }

  @Test("a Return pressed while ⇧↩ waits for results still delivers")
  func returnWhileQueueWaits() async {
    let alpha = summary(kind: .text, text: "alpha")
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([alpha, bravo], filtersByText: true)
    await surface.model.summon().value

    surface.model.updateQuery("bravo")
    let queued = Task { await surface.model.settledSelectionID() }
    await Task.yield()
    await surface.model.activateSelected()

    #expect(await queued.value == bravo.id)
    #expect(surface.delivery.delivered.map(\.id) == [bravo.id])
  }

  @Test("a second ⇧↩ while the first waits queues nothing more")
  func secondQueueWhileWaiting() async {
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([bravo], filtersByText: true)
    await surface.model.summon().value

    surface.model.updateQuery("bravo")
    let first = Task { await surface.model.settledSelectionID() }
    await Task.yield()
    let second = await surface.model.settledSelectionID()

    #expect(await first.value == bravo.id)
    #expect(second == nil)
  }

  @Test("a failed delivery keeps its error even if the person typed meanwhile")
  func failedDeliveryKeepsErrorAfterTyping() async {
    let alpha = summary(kind: .text, text: "alpha")
    let surface = makeSurface([alpha], filtersByText: true)
    surface.delivery.fails = true
    await surface.model.summon().value
    surface.delivery.during = { surface.model.updateQuery("al") }

    await surface.model.activateSelected()

    #expect(surface.model.deliveryError != nil)
  }

  @Test("text typed during a paste that closed the window still applies when sent again")
  func droppedTypingAppliesLater() async {
    let alpha = summary(kind: .text, text: "alpha")
    let bravo = summary(kind: .text, text: "bravo")
    let surface = makeSurface([alpha, bravo], filtersByText: true)
    await surface.model.summon().value
    surface.delivery.during = { surface.model.updateQuery("bravo") }
    await surface.model.activateSelected()  // pastes alpha; "bravo" is dropped
    surface.delivery.during = nil

    surface.model.updateQuery("bravo")  // the field still reads "bravo"
    await surface.model.activateSelected()

    #expect(surface.delivery.delivered.map(\.id) == [alpha.id, bravo.id])
  }

  @Test("focus leaving Copyloom mid-delivery refuses the hand-back and doesn't restore focus")
  func focusLossStopsHandBack() async {
    let clip = summary(kind: .text, text: "hello")
    var restoredFocus: Bool?
    let surface = makeSurface([clip]) { restoredFocus = $0 }
    await surface.model.summon().value
    var handedBack: Bool?
    // The person switches apps while the payload or permission is read.
    surface.delivery.during = {
      surface.model.appDidResignActive()
      handedBack = surface.model.beginHandBack()
    }

    await surface.model.activateSelected()

    #expect(handedBack == false)
    #expect(restoredFocus == false)
    #expect(surface.model.pasteTargetName == nil)
  }

  @Test("the planned hand-back to the target isn't mistaken for the person leaving")
  func plannedHandBack() async {
    let clip = summary(kind: .text, text: "hello")
    var restoredFocus: Bool?
    let surface = makeSurface([clip]) { restoredFocus = $0 }
    await surface.model.summon().value
    var handedBack: Bool?
    // The coordinator asks, then activating the target deactivates Copyloom.
    surface.delivery.during = {
      handedBack = surface.model.beginHandBack()
      surface.model.appDidResignActive()
    }

    await surface.model.activateSelected()

    #expect(handedBack == true)
    #expect(restoredFocus == true)
  }

  @Test("arrows move within the results; ⌘1–9 on a row that doesn't exist does nothing")
  func keyboardSelection() async {
    let first = summary(kind: .text, text: "one")
    let second = summary(kind: .text, text: "two")
    let surface = makeSurface([first, second])
    await surface.model.summon().value

    surface.model.moveSelection(by: 1)
    #expect(surface.model.selectedID == second.id)
    surface.model.moveSelection(by: 5)
    #expect(surface.model.selectedID == second.id)
    surface.model.moveSelection(by: -1)
    #expect(surface.model.selectedID == first.id)

    await surface.model.activate(index: 2)
    #expect(surface.delivery.delivered.isEmpty)
    #expect(surface.model.selectedID == first.id)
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
  private var results: [ClipSummary]
  private var queries: [SearchQuery] = []
  private var pins: [(UUID, Bool)] = []
  private var favorites: [(UUID, Bool)] = []
  private var deleted: [UUID] = []
  private var uses: [UUID] = []
  private var collections: [ClipCollection]
  private var members: [UUID: Set<UUID>] = [:]
  private var tagMap: [UUID: Set<String>] = [:]
  private var saved: [SavedQuery]
  private var snippets: [Snippet] = []
  private var snippetUses: [UUID] = []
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
  private var searchGates: [Int: Gate] = [:]
  private var collectionGate: OCRReadGate?

  private let filtersByText: Bool

  init(results: [ClipSummary], presetQueries: [SavedQuery] = [], filtersByText: Bool = false) {
    self.results = results
    self.filtersByText = filtersByText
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

  func replaceResults(_ newResults: [ClipSummary]) {
    results = newResults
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

  /// Holds the `call`-th search (1-based) until the gate opens.
  func suspendSearch(call: Int, gate: Gate) { searchGates[call] = gate }

  /// Holds the next `collectionClips` read until the gate releases.
  func suspendNextCollectionRead(gate: OCRReadGate) { collectionGate = gate }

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
    if let gate = collectionGate {
      collectionGate = nil
      await gate.wait()
    }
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

  func createSnippet(
    title: String, keyword: String?, body: String, isCode: Bool, at date: Date
  ) async throws -> Snippet {
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = Snippet.normalizeKeyword(keyword)
    guard !trimmedTitle.isEmpty, !body.isEmpty else { throw SnippetError.emptyTitleOrBody }
    if let normalized, snippets.contains(where: { $0.keyword == normalized }) {
      throw SnippetError.duplicateKeyword
    }
    let snippet = Snippet(
      id: UUID(), title: trimmedTitle, keyword: normalized, body: body, isCode: isCode,
      createdAt: date, updatedAt: date)
    snippets.insert(snippet, at: 0)
    return snippet
  }

  func updateSnippet(
    id: UUID, title: String, keyword: String?, body: String, isCode: Bool, at date: Date
  ) async throws -> Snippet {
    guard let index = snippets.firstIndex(where: { $0.id == id }) else {
      throw SnippetError.notFound(id)
    }
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = Snippet.normalizeKeyword(keyword)
    guard !trimmedTitle.isEmpty, !body.isEmpty else { throw SnippetError.emptyTitleOrBody }
    if let normalized, snippets.contains(where: { $0.id != id && $0.keyword == normalized }) {
      throw SnippetError.duplicateKeyword
    }
    let existing = snippets[index]
    let updated = Snippet(
      id: id, title: trimmedTitle, keyword: normalized, body: body, isCode: isCode,
      useCount: existing.useCount, createdAt: existing.createdAt, updatedAt: date,
      lastUsedAt: existing.lastUsedAt)
    snippets[index] = updated
    return updated
  }

  func deleteSnippet(id: UUID) async throws {
    snippets.removeAll(where: { $0.id == id })
  }

  func listSnippets() async throws -> [Snippet] { snippets }

  func recordSnippetUse(id: UUID, at date: Date) async throws {
    snippetUses.append(id)
  }

  func snippetUsedIDs() -> [UUID] { snippetUses }

  func recordUse(id: UUID, at date: Date) async throws {
    uses.append(id)
  }

  func usedIDs() -> [UUID] { uses }

  func delete(id: UUID, at date: Date) async throws {
    deleted.append(id)
  }

  func recent(limit: Int) async throws -> [ClipSummary] {
    Array(results.prefix(limit))
  }

  func search(_ query: SearchQuery, limit: Int) async throws -> [ClipSummary] {
    queries.append(query)
    if let gate = searchGates.removeValue(forKey: queries.count) { await gate.wait() }
    let terms = query.text.map {
      switch $0 {
      case .term(let text), .phrase(let text): text.lowercased()
      }
    }
    let matches =
      filtersByText
      ? results.filter { clip in terms.allSatisfy { clip.text.lowercased().contains($0) } }
      : results
    return Array(matches.prefix(limit))
  }

  func searchQueries() -> [SearchQuery] { queries }

  func pinMutations() -> [(UUID, Bool)] { pins }

  func favoriteMutations() -> [(UUID, Bool)] { favorites }

  func deletedIDs() -> [UUID] { deleted }
}

@MainActor
private final class LibraryDeliverySpy: ClipDelivering {
  struct Failure: Error {}
  var delivered: [ClipSummary] = []
  var modes: [ClipDeliveryMode] = []
  var fails = false
  /// Runs mid-delivery: the person switching apps, or the coordinator's hand-back.
  var during: (@MainActor () -> Void)?

  func deliver(_ clip: ClipSummary, mode: ClipDeliveryMode) async throws {
    during?()
    if fails { throw Failure() }
    delivered.append(clip)
    modes.append(mode)
  }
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
