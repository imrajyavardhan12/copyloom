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
      clipboard: .text("literal {{date}} {{clipboard}}"),
      makeUUID: { fixedID }
    )

    let body =
      "Date={{date}} Time={{time}} Full={{datetime}} ID={{uuid}} Clip={{clipboard}} Keep={{unknown}} Broken={{foo {{date}} Tail={{unclosed"
    let rendered = SnippetRenderer.render(body, context: context)
    #expect(
      rendered
        == .rendered(
          "Date=2026-12-07 Time=09:05 Full=2026-12-07 09:05 ID=12345678-1234-1234-1234-123456789abc Clip=literal {{date}} {{clipboard}} Keep={{unknown}} Broken={{foo 2026-12-07 Tail={{unclosed"
        )
    )
    #expect(SnippetRenderer.containsClipboardToken(body))
    #expect(
      SnippetRenderer.dynamicTokens(in: body) == [
        "{{date}}", "{{time}}", "{{datetime}}", "{{uuid}}", "{{clipboard}}",
      ])
    #expect(!SnippetRenderer.containsClipboardToken("plain {{unknown}}"))
    #expect(!SnippetRenderer.containsClipboardToken("{{{clipboard}}}"))
    #expect(
      SnippetRenderer.render("{{{clipboard}}}", context: context) == .rendered("{{{clipboard}}}"))
    #expect(SnippetRenderer.dynamicTokens(in: "plain {{unknown}}").isEmpty)
  }

  @Test(
    "renderer stays linear on hostile braces, fails closed on protected clipboard, and caps expansion"
  )
  func rendererHandlesHostileInputsAndBounds() {
    // 50k unclosed "{{" followed by "}}" must scan in O(n) with bounded lookahead.
    let hostile = String(repeating: "{{", count: 50_000) + "}}"
    #expect(SnippetRenderer.dynamicTokens(in: hostile).isEmpty)
    #expect(SnippetRenderer.render(hostile, context: SnippetRenderContext()) == .rendered(hostile))

    // Protected clipboard blocks templates containing {{clipboard}}, but not plain templates.
    let protectedContext = SnippetRenderContext(clipboard: .protected)
    #expect(
      SnippetRenderer.render("Hello {{clipboard}}", context: protectedContext)
        == .protectedClipboard)
    #expect(
      SnippetRenderer.render("Plain text", context: protectedContext) == .rendered("Plain text"))

    // Expansion bomb is capped before allocating unbounded memory.
    let bomb = String(repeating: "{{clipboard}}", count: 2_000)
    let oneKB = String(repeating: "x", count: 1_024)
    #expect(
      SnippetRenderer.render(
        bomb,
        context: SnippetRenderContext(clipboard: .text(oneKB)),
        maxBytes: Snippet.maxRenderedBytes
      ) == .outputTooLarge)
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
    await #expect(throws: SnippetError.duplicateKeyword) {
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

    // Updating a snippet with its own keyword succeeds; colliding with another fails; missing throws notFound.
    _ = try await repo.updateSnippet(
      id: first.id, title: "Daily Standup", keyword: ";standup", body: "Updated", isCode: false,
      at: t2)
    _ = try await repo.updateSnippet(
      id: second.id, title: "SQL snippet", keyword: ";sql", body: "SELECT 1;", isCode: true, at: t2)
    await #expect(throws: SnippetError.duplicateKeyword) {
      try await repo.updateSnippet(
        id: second.id, title: "SQL snippet", keyword: ";STANDUP", body: "SELECT 1;", isCode: true,
        at: t2)
    }
    let missingID = UUID()
    await #expect(throws: SnippetError.notFound(missingID)) {
      try await repo.updateSnippet(
        id: missingID, title: "Ghost", keyword: nil, body: "x", isCode: false, at: t2)
    }

    // Invalid empty/oversized fields throw distinct SnippetError cases.
    await #expect(throws: SnippetError.emptyTitleOrBody) {
      try await repo.createSnippet(title: "   ", keyword: nil, body: "ok", isCode: false, at: t2)
    }
    await #expect(throws: SnippetError.emptyTitleOrBody) {
      try await repo.createSnippet(title: "Title", keyword: nil, body: "", isCode: false, at: t2)
    }
    await #expect(throws: SnippetError.titleTooLong) {
      try await repo.createSnippet(
        title: String(repeating: "a", count: Snippet.maxTitleLength + 1),
        keyword: nil, body: "ok", isCode: false, at: t2)
    }
    await #expect(throws: SnippetError.bodyTooLarge) {
      try await repo.createSnippet(
        title: "Huge", keyword: nil, body: String(repeating: "b", count: Snippet.maxBodyBytes + 1),
        isCode: false, at: t2)
    }
    await #expect(throws: SnippetError.keywordTooLong) {
      try await repo.createSnippet(
        title: "Long key", keyword: String(repeating: "k", count: Snippet.maxKeywordLength + 1),
        body: "ok", isCode: false, at: t2)
    }
  }
}
