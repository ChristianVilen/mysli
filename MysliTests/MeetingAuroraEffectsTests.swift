import XCTest
@testable import Mysli

@MainActor
final class MeetingAuroraEffectsTests: XCTestCase {
    func testAuroraRimRotatesOnlyWhileRecordingWithoutReduceMotion() {
        let rim = MeetingAuroraRimView()
        rim.frame = NSRect(x: 0, y: 0, width: 300, height: 42)
        rim.layoutSubtreeIfNeeded()

        rim.setMode(.recording, reducedMotion: false)
        XCTAssertEqual(rim.mode, .recording)
        XCTAssertTrue(rim.isRotating)

        rim.setMode(.recording, reducedMotion: true)
        XCTAssertFalse(rim.isRotating)

        rim.setMode(.paused, reducedMotion: false)
        XCTAssertEqual(rim.mode, .paused)
        XCTAssertFalse(rim.isRotating)

        rim.setMode(.saved, reducedMotion: false)
        XCTAssertEqual(rim.mode, .saved)
        XCTAssertFalse(rim.isRotating)

        rim.setMode(.hidden, reducedMotion: false)
        XCTAssertEqual(rim.mode, .hidden)
        XCTAssertFalse(rim.isRotating)
    }

    func testAuroraSeamShimmersOnlyWhenActiveWithoutReduceMotion() {
        let seam = MeetingAuroraSeamView(frame: NSRect(x: 0, y: 0, width: 380, height: 2))
        seam.layoutSubtreeIfNeeded()

        seam.setActive(true, reducedMotion: false)
        XCTAssertTrue(seam.isShimmering)

        seam.setActive(true, reducedMotion: true)
        XCTAssertFalse(seam.isShimmering)

        seam.setActive(false, reducedMotion: false)
        XCTAssertFalse(seam.isShimmering)
    }

    func testProcessingCardTracksStepChanges() {
        let card = MeetingProcessingCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
        card.show(step: .transcribing, reducedMotion: false)
        XCTAssertEqual(card.step, .transcribing)

        card.show(step: .summarizing, reducedMotion: true)
        XCTAssertEqual(card.step, .summarizing)
    }

    func testTranscriptTextFindsNearestRowRangeForTimestampJump() {
        var text = TranscriptText()
        let rows = [
            LiveRow(at: 5, content: .speech(.me, text: "First line", isFinal: true)),
            LiveRow(at: 20, content: .speech(.them, text: "Second line", isFinal: true)),
            LiveRow(at: 45, content: .speech(.me, text: "Third line", isFinal: true)),
        ]
        let rendered = text.update(to: rows, shown: "")
        let full = rendered.text.string as NSString

        let range = text.rangeForRow(nearestTo: 25)
        XCTAssertNotNil(range)
        XCTAssertTrue(full.substring(with: range!).contains("Second line"))

        let beforeFirst = text.rangeForRow(nearestTo: 1)
        XCTAssertNotNil(beforeFirst)
        XCTAssertTrue(full.substring(with: beforeFirst!).contains("First line"))
    }
}
