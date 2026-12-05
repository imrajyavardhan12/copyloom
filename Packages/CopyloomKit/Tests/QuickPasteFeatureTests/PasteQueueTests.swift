import ClipDomain
import Foundation
import Testing

@testable import QuickPasteFeature

@Suite("Paste Queue value")
struct PasteQueueValueTests {
  @Test("adds in order, allows duplicates, advances and clears")
  func basics() {
    let a = UUID()
    let b = UUID()
    var queue = PasteQueue()
    #expect(queue.isEmpty)
    #expect(queue.next == nil)

    queue.add(a)
    queue.add(b)
    queue.add(a)
    #expect(queue.remaining == [a, b, a])
    #expect(queue.next == a)

    queue.advance()
    #expect(queue.remaining == [b, a])

    queue.remove(at: 1)
    #expect(queue.remaining == [b])
    queue.remove(at: 5)
    #expect(queue.remaining == [b])

    queue.clear()
    #expect(queue.isEmpty)
    queue.advance()
    #expect(queue.isEmpty)
  }
}

@MainActor
@Suite("Paste Queue model")
struct PasteQueueModelTests {
  @Test("pastes the head, records use, advances, and reports what is left")
  func pastesInOrder() async {
    let first = fixture("first")
    let second = fixture("second")
    let repository = QuickPasteRepositorySpy(clips: [first, second])
    let delivery = QueueDeliverySpy(result: .pasted)
    let usedAt = Date(timeIntervalSince1970: 1_800_000_000)
    let model = PasteQueueModel(repository: repository, delivery: delivery, now: { usedAt })
    model.add(first.id)
    model.add(second.id)

    #expect(await model.pasteNext() == .delivered(.pasted, kind: .text, remaining: 1, skipped: 0))
    #expect(await model.pasteNext() == .delivered(.pasted, kind: .text, remaining: 0, skipped: 0))
    #expect(await model.pasteNext() == .empty)

    #expect(delivery.delivered.map(\.id) == [first.id, second.id])
    #expect(
      await repository.recordedUses() == [
        .init(id: first.id, date: usedAt), .init(id: second.id, date: usedAt),
      ])
  }

  @Test("a copy-only delivery still advances, so the next press offers the next item")
  func copyOnlyAdvances() async {
    let first = fixture("first")
    let second = fixture("second")
    let delivery = QueueDeliverySpy(result: .copied)
    let model = PasteQueueModel(
      repository: QuickPasteRepositorySpy(clips: [first, second]), delivery: delivery)
    model.add(first.id)
    model.add(second.id)

    #expect(
      await model.pasteNext()
        == .delivered(.copied, kind: .text, remaining: 1, skipped: 0))
    #expect(model.queue.next == second.id)
  }

  @Test("a clip deleted after it was queued is skipped and never delivered")
  func skipsDeletedClips() async throws {
    let gone = fixture("deleted after queueing")
    let kept = fixture("still here")
    let repository = QuickPasteRepositorySpy(clips: [gone, kept])
    let delivery = QueueDeliverySpy(result: .pasted)
    let model = PasteQueueModel(repository: repository, delivery: delivery)
    model.add(gone.id)
    model.add(kept.id)
    try await repository.delete(id: gone.id, at: .now)

    #expect(await model.pasteNext() == .delivered(.pasted, kind: .text, remaining: 0, skipped: 1))
    #expect(delivery.delivered.map(\.id) == [kept.id])
  }

  @Test("a queue whose clips were all deleted ends empty without delivering")
  func exhaustsDeletedClips() async throws {
    let gone = fixture("gone")
    let repository = QuickPasteRepositorySpy(clips: [gone])
    let delivery = QueueDeliverySpy(result: .pasted)
    let model = PasteQueueModel(repository: repository, delivery: delivery)
    model.add(gone.id)
    model.add(gone.id)
    try await repository.delete(id: gone.id, at: .now)

    #expect(await model.pasteNext() == .exhausted(skipped: 2))
    #expect(model.queue.isEmpty)
    #expect(delivery.delivered.isEmpty)
  }

  @Test("an undeliverable clip (image file gone) is skipped instead of blocking the queue")
  func skipsUnavailable() async {
    let broken = fixture("image whose file is gone")
    let next = fixture("next")
    let delivery = QueueDeliverySpy(result: .pasted, unavailable: [broken.id])
    let model = PasteQueueModel(
      repository: QuickPasteRepositorySpy(clips: [broken, next]), delivery: delivery)
    model.add(broken.id)
    model.add(next.id)

    #expect(await model.pasteNext() == .delivered(.pasted, kind: .text, remaining: 0, skipped: 1))
    #expect(delivery.delivered.map(\.id) == [next.id])
  }

  @Test(
    "a refused delivery (keys held, Copyloom frontmost, target changed) keeps the item and records no use",
    arguments: [PasteQueueRefusal.keysHeld, .copyloomFrontmost, .targetChanged])
  func refusalKeepsItem(reason: PasteQueueRefusal) async {
    let clip = fixture("not yet")
    let repository = QuickPasteRepositorySpy(clips: [clip])
    let model = PasteQueueModel(
      repository: repository, delivery: QueueDeliverySpy(result: .refused(reason)))
    model.add(clip.id)

    #expect(await model.pasteNext() == .refused(reason, remaining: 1, skipped: 0))
    #expect(await model.pasteNext() == .refused(reason, remaining: 1, skipped: 0))
    #expect(model.queue.next == clip.id)
    #expect(await repository.recordedUses().isEmpty)
  }

  @Test("a failed delivery keeps the item at the head for a retry")
  func failureKeepsItem() async {
    let clip = fixture("retry me")
    let delivery = QueueDeliverySpy(result: .pasted, fails: true)
    let model = PasteQueueModel(
      repository: QuickPasteRepositorySpy(clips: [clip]), delivery: delivery)
    model.add(clip.id)

    #expect(await model.pasteNext() == .failed(remaining: 1, skipped: 0))
    #expect(model.queue.next == clip.id)

    delivery.fails = false
    #expect(await model.pasteNext() == .delivered(.pasted, kind: .text, remaining: 0, skipped: 0))
  }

  @Test("a second press while a paste is running is ignored")
  func ignoresReentrantPress() async {
    let first = fixture("first")
    let second = fixture("second")
    let delivery = QueueDeliverySpy(result: .pasted, suspends: true)
    let model = PasteQueueModel(
      repository: QuickPasteRepositorySpy(clips: [first, second]), delivery: delivery)
    model.add(first.id)
    model.add(second.id)

    let running = Task { await model.pasteNext() }
    await delivery.waitUntilSuspended()
    #expect(await model.pasteNext() == .busy)
    delivery.resume()
    #expect(await running.value == .delivered(.pasted, kind: .text, remaining: 1, skipped: 0))
    #expect(delivery.delivered.map(\.id) == [first.id])
  }

  @Test("clearing during a paste does not drop an item queued after the clear")
  func clearDuringPasteKeepsNewItems() async {
    let first = fixture("first")
    let fresh = fixture("queued after clear")
    let delivery = QueueDeliverySpy(result: .pasted, suspends: true)
    let model = PasteQueueModel(
      repository: QuickPasteRepositorySpy(clips: [first, fresh]), delivery: delivery)
    model.add(first.id)

    let running = Task { await model.pasteNext() }
    await delivery.waitUntilSuspended()
    model.clear()
    model.add(fresh.id)
    delivery.resume()

    // The in-flight clip was still delivered; only the queue was replaced.
    #expect(await running.value == .delivered(.pasted, kind: .text, remaining: 1, skipped: 0))
    #expect(model.queue.remaining == [fresh.id])
  }

  @Test("Collect Mode appends accepted copies, tracks privacy skips, and stops on paste or clear")
  func collectModeLifecycle() async {
    let first = fixture("field one")
    let second = fixture("field two")
    let repository = QuickPasteRepositorySpy(clips: [first, second])
    let queue = PasteQueueModel(repository: repository, delivery: QueueDeliverySpy(result: .pasted))

    // Inactive: captures and skips are ignored.
    #expect(!queue.recordCapturedClip(first.id))
    queue.recordCollectSkip()
    #expect(queue.count == 0)
    #expect(queue.collectSkippedCount == 0)

    queue.startCollecting()
    #expect(queue.isCollecting)
    #expect(queue.recordCapturedClip(first.id))
    queue.recordCollectSkip()
    #expect(queue.recordCapturedClip(second.id))
    #expect(queue.count == 2)
    #expect(queue.collectedCount == 2)
    #expect(queue.collectSkippedCount == 1)

    // Starting Paste Next ends Collect Mode automatically.
    _ = await queue.pasteNext()
    #expect(!queue.isCollecting)
    #expect(!queue.recordCapturedClip(first.id))

    // Clear resets collect counts and stops collecting.
    queue.startCollecting()
    #expect(queue.collectedCount == 0)
    #expect(queue.collectSkippedCount == 0)
    queue.clear()
    #expect(!queue.isCollecting)
    #expect(queue.count == 0)
  }

  private func fixture(_ text: String) -> ClipSummary {
    ClipSummary(
      id: UUID(), kind: .text, text: text, createdAt: .now, lastSeenAt: .now, copyCount: 1,
      isPinned: false, isFavorite: false, source: nil)
  }
}

@MainActor
private final class QueueDeliverySpy: PasteQueueDelivering {
  struct Failure: Error {}

  private(set) var delivered: [ClipSummary] = []
  let result: PasteQueueDeliveryResult
  var fails: Bool
  private let suspends: Bool
  private let unavailable: Set<UUID>
  private var continuation: CheckedContinuation<Void, Never>?
  private var suspendedWaiter: CheckedContinuation<Void, Never>?

  init(
    result: PasteQueueDeliveryResult, fails: Bool = false, suspends: Bool = false,
    unavailable: Set<UUID> = []
  ) {
    self.result = result
    self.fails = fails
    self.suspends = suspends
    self.unavailable = unavailable
  }

  func deliverQueued(_ clip: ClipSummary) async throws -> PasteQueueDeliveryResult {
    if fails { throw Failure() }
    if unavailable.contains(clip.id) { return .unavailable }
    if suspends {
      await withCheckedContinuation { continuation in
        self.continuation = continuation
        suspendedWaiter?.resume()
        suspendedWaiter = nil
      }
    }
    delivered.append(clip)
    return result
  }

  func waitUntilSuspended() async {
    guard continuation == nil else { return }
    await withCheckedContinuation { suspendedWaiter = $0 }
  }

  func resume() {
    continuation?.resume()
    continuation = nil
  }
}

private actor QuickPasteRepositorySpy: ClipRepository {
  struct Use: Equatable, Sendable {
    let id: UUID
    let date: Date
  }

  private var clips: [ClipSummary]
  private var uses: [Use] = []

  init(clips: [ClipSummary]) {
    self.clips = clips
  }

  func saveAcceptedText(_ clip: AcceptedTextClip) async throws -> ClipSummary {
    throw SpyError.unexpectedCall
  }
  func saveAcceptedImage(_ clip: AcceptedImageClip) async throws -> ClipSummary {
    throw SpyError.unexpectedCall
  }
  func attachment(for id: UUID) async throws -> ClipAttachment? { nil }
  func attachmentData(for id: UUID) async throws -> Data? { nil }
  func count() async throws -> Int { clips.count }
  func setPinned(id: UUID, isPinned: Bool) async throws {}
  func setFavorite(id: UUID, isFavorite: Bool) async throws {}
  func deleteExpired(before cutoff: Date) async throws -> Int { 0 }
  func purgeDeleted(before cutoff: Date) async throws -> Int { 0 }
  func createCollection(name: String, at date: Date) async throws -> ClipCollection {
    throw SpyError.unexpectedCall
  }
  func renameCollection(id: UUID, name: String, at date: Date) async throws {}
  func deleteCollection(id: UUID) async throws {}
  func listCollections() async throws -> [ClipCollection] { [] }
  func addToCollection(collectionID: UUID, clipID: UUID, at date: Date) async throws {}
  func removeFromCollection(collectionID: UUID, clipID: UUID) async throws {}
  func collectionClips(collectionID: UUID, limit: Int) async throws -> [ClipSummary] { [] }
  func getOrCreateTag(name: String) async throws -> ClipTag { throw SpyError.unexpectedCall }
  func tagClip(id: UUID, tag: String) async throws {}
  func untagClip(id: UUID, tag: String) async throws {}
  func tags(for id: UUID) async throws -> [ClipTag] { [] }
  func deleteTag(id: UUID) async throws {}
  func saveQuery(name: String, queryText: String, at date: Date) async throws -> SavedQuery {
    throw SpyError.unexpectedCall
  }
  func renameQuery(id: UUID, name: String, at date: Date) async throws {}
  func deleteQuery(id: UUID) async throws {}
  func listQueries() async throws -> [SavedQuery] { [] }
  func recordUse(id: UUID, at date: Date) async throws {
    uses.append(Use(id: id, date: date))
  }
  func clip(id: UUID) async throws -> ClipSummary? {
    clips.first { $0.id == id }
  }
  func delete(id: UUID, at date: Date) async throws {
    clips.removeAll { $0.id == id }
  }
  func recent(limit: Int) async throws -> [ClipSummary] {
    Array(clips.prefix(limit))
  }
  func search(_ query: SearchQuery, limit: Int) async throws -> [ClipSummary] { [] }
  func recordedUses() -> [Use] { uses }
}

private enum SpyError: Error {
  case unexpectedCall
}
