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

        seam.isHidden = true
        XCTAssertFalse(seam.isShimmering)

        seam.isHidden = false
        XCTAssertTrue(seam.isShimmering)

        seam.setActive(true, reducedMotion: true)
        XCTAssertFalse(seam.isShimmering)

        seam.setActive(false, reducedMotion: false)
        XCTAssertFalse(seam.isShimmering)
    }

    func testProcessingCardTracksStepHideAndReduceMotion() {
        let card = MeetingProcessingCardView()
        card.isHidden = true
        XCTAssertFalse(card.isShimmering)

        // Matches MeetingViewerDetailController.updateLayout(): show() runs before unhiding and layout.
        card.show(step: .summarizing, reducedMotion: false)
        card.isHidden = false
        card.frame = NSRect(x: 0, y: 0, width: 420, height: 140)
        card.layoutSubtreeIfNeeded()
        XCTAssertEqual(card.step, .summarizing)
        XCTAssertTrue(card.isShimmering)

        card.isHidden = true
        XCTAssertFalse(card.isShimmering)

        card.isHidden = false
        XCTAssertTrue(card.isShimmering)

        card.show(step: .transcribing, reducedMotion: true)
        XCTAssertEqual(card.step, .transcribing)
        XCTAssertFalse(card.isShimmering)
    }

    func testProcessingCardShimmerWrapsWithoutLoopSeam() throws {
        let card = MeetingProcessingCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
        card.appearance = NSAppearance(named: .darkAqua)
        card.show(step: .summarizing, reducedMotion: false)
        card.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(card.sweepPeriod, 0)

        let atStart = try renderPixels(of: card, translationX: 0)
        let midCycle = try renderPixels(of: card, translationX: card.sweepPeriod * 0.4)
        let atWrap = try renderPixels(of: card, translationX: card.sweepPeriod)

        XCTAssertGreaterThan(maxChannelDifference(atStart, midCycle), 4,
                             "The Aurora wave should visibly move across the card during a cycle.")
        XCTAssertLessThanOrEqual(maxChannelDifference(atStart, atWrap), 1,
                                 "Start and end of the repeating sweep must match so the loop never snaps.")
    }

    private func renderPixels(of card: MeetingProcessingCardView, translationX: CGFloat) throws -> [UInt8] {
        let scale: CGFloat = 0.25
        let width = Int(card.bounds.width * scale)
        let height = Int(card.bounds.height * scale)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        try pixels.withUnsafeMutableBytes { rawBuffer in
            let baseAddress = try XCTUnwrap(rawBuffer.baseAddress)
            let context = try XCTUnwrap(CGContext(
                data: baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(red: 0.10, green: 0.10, blue: 0.11, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: scale, y: scale)
            card.renderShimmerForTesting(in: context, translationX: translationX)
        }
        return pixels
    }

    private func maxChannelDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
        zip(lhs, rhs).reduce(0) { current, pair in
            max(current, abs(Int(pair.0) - Int(pair.1)))
        }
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
