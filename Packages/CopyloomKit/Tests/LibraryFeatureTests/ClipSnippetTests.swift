import ClipDomain
import Foundation
import Testing

@Suite("Clip snippet formatting")
struct ClipSnippetTests {
  private func clip(kind: ClipKind, text: String) -> ClipSummary {
    ClipSummary(
      id: UUID(), kind: kind, text: text, createdAt: .now, lastSeenAt: .now,
      copyCount: 1, isPinned: false, isFavorite: false, source: nil)
  }

  @Test("collapses leading blanks, tabs and newlines in code and text")
  func collapsesWhitespace() {
    let snippet = ClipSnippet.rowTitle(
      for: clip(kind: .code, text: "\n\n    func greet() {\n        return \"hi\"\n    }"))
    #expect(snippet == "func greet() { return \"hi\" }")
  }

  @Test("shows filenames for single and multi-file copies")
  func formatsFileReferences() {
    let single = ClipSnippet.rowTitle(
      for: clip(kind: .file, text: "/Users/rvs/Developer/README.md"))
    let multiple = ClipSnippet.rowTitle(
      for: clip(kind: .file, text: "/tmp/a.png\n/tmp/b.png\n/tmp/c.png"))
    #expect(single == "README.md")
    #expect(multiple == "a.png (+2)")
  }

  @Test("strips scheme and trailing slash from links")
  func formatsLinks() {
    let url = ClipSnippet.rowTitle(
      for: clip(kind: .link, text: "https://www.example.com/docs/guide/"))
    #expect(url == "example.com/docs/guide")
  }

  @Test("extracts highlight terms while ignoring structured filters")
  func extractsHighlightTerms() {
    let terms = ClipSnippet.highlightTerms(
      from: #"app:Safari type:code "swift 6" postgres https://example.com"#)
    #expect(terms == ["swift 6", "postgres", "https://example.com"])
  }
}
