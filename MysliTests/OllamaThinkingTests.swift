import XCTest
@testable import Mysli

/// `OllamaClientTests` checks that nothing is removed when the thinking has its own field.
final class OllamaThinkingTests: XCTestCase {
    private func assertAnswers(_ cases: [(content: String, answer: String?)], line: UInt = #line) {
        for (content, answer) in cases {
            XCTAssertEqual(OllamaThinking.removed(from: content), answer, content, line: line)
        }
    }

    func testABlockAtTheStartIsRemovedAndMustClose() {
        assertAnswers([
            ("\n<think>\n## Plan\nUse `x`.\n</think>\n## Summary", "\n## Summary"),
            ("[THINK]Hmm[/THINK]## Summary", "## Summary"),
            ("<think>Hmm", nil),
            ("[THINK]Hmm</think>## Summary", nil),
        ])
    }

    func testAClosingMarkerWithoutAnOpeningOneEndsPlainTextOnly() {
        assertAnswers([
            ("The user wants notes on #1.</think>\n\n## Summary", "\n\n## Summary"),
            ("Hmm[/THINK]## Summary", "## Summary"),
            ("Ship Friday.\n<think>x</think>\nDone", nil),
            ("Hmm\n  ### Plan\n</think>\nDone", nil),
            ("Use `x`.</think>\nDone", nil),
        ])
    }

    func testAnyMarkerThatIsLeftIsAFailure() {
        assertAnswers([
            ("## Summary\nNo tags.", "## Summary\nNo tags."),
            ("<think>a</think>b</think>## Summary", nil),
            ("Hmm</think>## Summary\n[THINK]", nil),
            ("## Summary\nFriday <think>", nil),
            ("<think>Hmm</think>## Summary\nThe tag `</think>` ends it.", nil),
        ])
    }
}
