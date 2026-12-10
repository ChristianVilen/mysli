import XCTest
@testable import Mysli

final class StatusItemDescriptionTests: XCTestCase {
    func testEachProblemIsNamedInTheLabelAndTheTooltip() {
        XCTAssertEqual(describe(.idle, warning: .shortcutsUnavailable),
                       ["Mysli, shortcuts unavailable", "Mysli: shortcuts unavailable"])
        XCTAssertEqual(describe(.idle, warning: .accessibilityMissing),
                       ["Mysli, Accessibility permission missing", "Mysli: Accessibility permission missing"])
        XCTAssertEqual(describe(.idle, warning: [.shortcutsUnavailable, .accessibilityMissing, .screenRecordingMissing]),
                       ["Mysli, shortcuts unavailable, Accessibility permission missing, Screen Recording permission missing",
                        "Mysli: shortcuts unavailable, Accessibility permission missing, Screen Recording permission missing"])
    }

    func testTheProblemsFollowTheRecordingAndDictationParts() {
        XCTAssertEqual(describe(.paused, dictationListening: true, warning: .screenRecordingMissing),
                       ["Mysli, recording paused, dictation listening, Screen Recording permission missing",
                        "Mysli: recording paused, Screen Recording permission missing"])
        XCTAssertEqual(describe(.idle, warning: []), ["Mysli", nil])
    }

    /// The VoiceOver label, then the tooltip.
    private func describe(_ phase: RecorderPhase, dictationListening: Bool = false,
                          warning: StatusWarning) -> [String?] {
        let description = StatusItemDescription(phase: phase, dictationListening: dictationListening, warning: warning)
        return [description.accessibilityLabel, description.toolTip]
    }
}
