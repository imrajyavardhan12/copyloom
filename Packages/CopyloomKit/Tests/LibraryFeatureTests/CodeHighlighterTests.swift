import Foundation
import Testing

@testable import LibraryFeature

@Suite("Lightweight code highlighter (ADR 0006)")
struct CodeHighlighterTests {
  private let highlighter = LightweightCodeHighlighter()

  @Test("detects and highlights JSON, Swift, JavaScript, Python, SQL, and Shell")
  func highlightsKnownLanguages() {
    let samples: [(String, CodeLanguage, Set<CodeTokenKind>)] = [
      (
        #"{"name": "Copyloom", "count": 42, "local": true}"#,
        .json, [.string, .number, .keyword]
      ),
      (
        "struct Clip { let count = 1 // note\n func run() -> Bool { return true } }",
        .swift, [.keyword, .number, .comment]
      ),
      (
        "export const sum = (a, b) => a + 10; // add",
        .javascript, [.keyword, .number, .comment]
      ),
      (
        "def greet(name):\n    # hello\n    return 'hi' if name is not None else ''",
        .python, [.keyword, .comment, .string]
      ),
      (
        "SELECT id, title FROM clips WHERE count > 5 -- active",
        .sql, [.keyword, .number, .comment]
      ),
      (
        "#!/usr/bin/env bash\nexport PATH=\"/usr/local/bin:$PATH\"\necho \"ready\" # ok",
        .shell, [.comment, .keyword, .string]
      ),
    ]

    for (code, expectedLanguage, expectedKinds) in samples {
      let result = highlighter.highlight(code, maxCharacters: 20_000)
      #expect(result.language == expectedLanguage)
      let kinds = Set(result.spans.map(\.kind))
      #expect(expectedKinds.isSubset(of: kinds))
      // Every span must be a valid in-bounds slice preserving exact plain text (VoiceOver).
      for span in result.spans {
        #expect(span.range.lowerBound >= code.startIndex)
        #expect(span.range.upperBound <= code.endIndex)
        #expect(!code[span.range].isEmpty)
      }
    }
  }

  @Test("returns no highlighting when language is unknown")
  func unknownTextProducesNoSpans() {
    let prose =
      "Meeting notes: None of the protocol interface options changed; function as expected."
    #expect(highlighter.highlight(prose, maxCharacters: 20_000) == .none)
  }

  @Test("terminates line comments cleanly at CRLF line endings")
  func handlesCRLFComments() {
    let crlf = "#!/usr/bin/env bash\r\necho \"hello\"\r\n"
    let result = highlighter.highlight(crlf, maxCharacters: 20_000)
    #expect(result.language == .shell)
    let kinds = result.spans.map(\.kind)
    #expect(kinds.contains(.comment))
    #expect(kinds.contains(.keyword))
    #expect(kinds.contains(.string))
  }

  @Test("caps scanning to maxCharacters in linear time on a 5 MiB hostile input")
  func capsAndScans5MiBLinearly() {
    let chunk = "func f() { let s = \"\\\\\\\"test\\\\\\\"\" + 12345 // comment\n}\n"
    let fiveMiB = String(repeating: chunk, count: 5_242_880 / chunk.utf8.count)
    #expect(fiveMiB.utf8.count >= 5_000_000)

    let start = ContinuousClock.now
    let result = highlighter.highlight(fiveMiB, maxCharacters: 20_000)
    let elapsed = ContinuousClock.now - start

    #expect(result.language == .swift)
    #expect(!result.spans.isEmpty)
    #expect(elapsed < .milliseconds(500))
  }

  @Test("stops promptly when invoked from a cancelled task")
  func respectsTaskCancellation() async {
    let sample = "func test() -> Bool { return true }"
    let task = Task {
      await Task.yield()
      return highlighter.highlight(sample, maxCharacters: 20_000)
    }
    task.cancel()
    let result = await task.value
    #expect(result == .none)
  }
}
