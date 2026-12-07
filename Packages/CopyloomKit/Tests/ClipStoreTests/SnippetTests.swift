import ClipDomain
import Foundation
import Testing

@testable import ClipStore

@Suite("Snippets")
struct SnippetTests {
  @Test("renders built-in placeholders deterministically without recursive expansion")
  func rendersPlaceholdersSafely() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let date = calendar.date(
      from: DateComponents(year: 2026, month: 12, day: 7, hour: 9, minute: 5))!
    let fixedID = UUID(uuidString: "12345678-1234-1234-1234-123456789abc")!

    let context = SnippetRenderContext(
      now: date,
      calendar: calendar,
      clipboardText: "literal {{date}} {{clipboard}}",
      makeUUID: { fixedID }
    )

    let body =
      "Date={{date}} Time={{time}} Full={{datetime}} ID={{uuid}} Clip={{clipboard}} Keep={{unknown}} Broken={{foo {{date}} Tail={{unclosed"
    let rendered = SnippetRenderer.render(body, context: context)
    #expect(
      rendered
        == "Date=2026-12-07 Time=09:05 Full=2026-12-07 09:05 ID=12345678-1234-1234-1234-123456789abc Clip=literal {{date}} {{clipboard}} Keep={{unknown}} Broken={{foo 2026-12-07 Tail={{unclosed"
    )
    #expect(SnippetRenderer.containsClipboardToken(body))
    #expect(
      SnippetRenderer.dynamicTokens(in: body) == [
        "{{date}}", "{{time}}", "{{datetime}}", "{{uuid}}", "{{clipboard}}",
      ])
    #expect(!SnippetRenderer.containsClipboardToken("plain {{unknown}}"))
    #expect(SnippetRenderer.dynamicTokens(in: "plain {{unknown}}").isEmpty)
  }

  @Test("stores, updates, orders by use, enforces unique keywords, and survives retention sweeps")
  func snippetCRUDAndRetentionImmunity() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let database = try AppDatabase.open(at: directory.appending(path: "copyloom.sqlite"))
    defer { try? database.close() }
    let repo = database.repository

    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = t0.addingTimeInterval(60)
    let t2 = t0.addingTimeInterval(120)

    let first = try await repo.createSnippet(
      title: "  Standup  ", keyword: " ;SU ", body: "Today: {{date}}", isCode: false, at: t0)
    #expect(first.title == "Standup")
    #expect(first.keyword == ";su")

    // Case-insensitive duplicate keyword fails cleanly; multiple nil keywords succeed.
    await #expect(throws: ClipStoreError.duplicateSnippetKeyword) {
      try await repo.createSnippet(
        title: "Dup", keyword: ";SU", body: "x", isCode: false, at: t1)
    }
    let second = try await repo.createSnippet(
      title: "SQL snippet", keyword: "   ", body: "SELECT 1;", isCode: true, at: t1)
    let third = try await repo.createSnippet(
      title: "Another no-keyword", keyword: nil, body: "hello", isCode: false, at: t1)
    #expect(second.keyword == nil)
    #expect(third.keyword == nil)

    // Updating preserves use count and updates fields.
    try await repo.recordSnippetUse(id: first.id, at: t2)
    let updated = try await repo.updateSnippet(
      id: first.id, title: "Daily Standup", keyword: ";standup", body: "Updated", isCode: false,
      at: t2)
    #expect(updated.title == "Daily Standup")
    #expect(updated.keyword == ";standup")
    #expect(updated.useCount == 1)

    // Recently used snippet sorts first.
    let listed = try await repo.listSnippets()
    #expect(listed.first?.id == first.id)

    // Retention expiry/purge on clips never touches snippets.
    _ = try await repo.deleteExpired(before: .distantFuture)
    _ = try await repo.purgeDeleted(before: .distantFuture)
    #expect(try await repo.listSnippets().count == 3)

    // Delete removes the snippet cleanly.
    try await repo.deleteSnippet(id: third.id)
    #expect(try await repo.listSnippets().count == 2)

    // Invalid empty title/body rejected.
    await #expect(throws: ClipStoreError.invalidSnippet) {
      try await repo.createSnippet(title: "   ", keyword: nil, body: "ok", isCode: false, at: t2)
    }
    await #expect(throws: ClipStoreError.invalidSnippet) {
      try await repo.createSnippet(title: "Title", keyword: nil, body: "", isCode: false, at: t2)
    }
  }
}
