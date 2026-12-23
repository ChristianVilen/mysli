import AppKit
import XCTest
@testable import Mysli

/// Frames that the test steps by hand.
@MainActor
private final class HandTicks {
    private var tick: ((CFTimeInterval) -> Void)?
    private var now: CFTimeInterval = 100
    var isRunning: Bool { tick != nil }

    func start(_ tick: @escaping @MainActor (CFTimeInterval) -> Void) -> () -> Void {
        self.tick = tick
        return { self.tick = nil }
    }

    func step(_ frames: Int = 1) {
        for _ in 0..<frames {
            now += 1.0 / 60
            tick?(now)
        }
    }

    /// Every motion must end by itself.
    func finish(file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<600 where isRunning { step() }
        XCTAssertFalse(isRunning, "the ticker still runs", file: file, line: line)
    }
}

@MainActor
final class MeetingTranscriptMotionTests: XCTestCase {
    private var reduceMotion = false
    private let ticks = HandTicks()
    private var window: NSWindow!
    private var drawer: MeetingTranscriptDrawer!

    override func setUp() {
        drawer = MeetingTranscriptDrawer(mouseLocation: { .zero }, reduceMotion: { [unowned self] in reduceMotion },
                                         frameTicks: { [ticks] in ticks.start($1) })
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 280),
                         styleMask: [.nonactivatingPanel], backing: .buffered, defer: true)
        window.contentView = drawer
    }

    private func open(with rows: [LiveRow]) {
        drawer.showRows(rows)
        drawer.layoutSubtreeIfNeeded()
        drawer.opened()
        drawer.isHidden = false
        XCTAssertFalse(ticks.isRunning, "rows that are there when the drawer opens do not move")
    }

    private func speech(_ time: TimeInterval, _ speaker: Speaker, _ text: String, final: Bool = true,
                        translation: String? = nil) -> LiveRow {
        LiveRow(at: time, content: .speech(speaker, text: text, isFinal: final), translation: translation)
    }

    private func rows(_ count: Int) -> [LiveRow] {
        (0..<count).map { speech(Double($0) * 4, $0.isMultiple(of: 2) ? .them : .me, "Row \($0) has enough words to wrap onto a second line.") }
    }

    private func views(in view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap { views(in: $0) } }
    private var text: NSTextView { views(in: drawer).lazy.compactMap { $0 as? NSTextView }.first! }
    private var clip: NSClipView { text.enclosingScrollView!.contentView }
    private var distanceToEnd: CGFloat { text.bounds.maxY + clip.contentInsets.bottom - clip.bounds.maxY }
    private var showsReturnToLive: Bool {
        views(in: drawer).contains { ($0 as? NSButton)?.title.hasPrefix("Return to live") == true && !$0.isHidden }
    }

    private func colors(of string: String) -> (temporary: NSColor?, stored: NSColor?) {
        let place = (text.string as NSString).range(of: string)
        guard place.location != NSNotFound else { return (nil, nil) }
        return (text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: place.location, effectiveRange: nil) as? NSColor,
                text.textStorage?.attribute(.foregroundColor, at: place.location, effectiveRange: nil) as? NSColor)
    }

    private func opacity(of string: String) -> CGFloat? { colors(of: string).temporary?.alphaComponent }
    private var hasTemporaryColor: Bool {
        (0..<(text.string as NSString).length).contains {
            text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: $0, effectiveRange: nil) != nil
        }
    }

    func testANewRowFadesInAndLeavesNoTemporaryColor() throws {
        open(with: [speech(1, .them, "First.")])
        drawer.showRows([speech(1, .them, "First."), speech(3, .me, "Second.")])

        XCTAssertNil(opacity(of: "First."))
        XCTAssertEqual(opacity(of: "0:03"), 0)
        XCTAssertEqual(opacity(of: "Second."), 0)
        ticks.step(5)
        let early = try XCTUnwrap(opacity(of: "Second."))
        XCTAssertGreaterThan(early, 0)
        XCTAssertNotEqual(colors(of: "0:03").temporary?.withAlphaComponent(1), colors(of: "Second.").temporary?.withAlphaComponent(1))
        XCTAssertEqual(colors(of: "Second.").stored, .labelColor)
        ticks.step(3)
        XCTAssertGreaterThan(try XCTUnwrap(opacity(of: "Second.")), early)
        ticks.finish()

        XCTAssertFalse(hasTemporaryColor)
    }

    func testARewriteGoesOnFromTheOpacityOnScreenAndDoesNotFadeAgain() throws {
        let first = speech(1, .them, "First.")
        open(with: [first])
        drawer.showRows([first, speech(3, .me, "Mira", final: false)])
        ticks.step(5)
        let shown = try XCTUnwrap(opacity(of: "Mira"))
        XCTAssertGreaterThan(shown, 0)

        // The start of a phrase can move when the analyzer hears more, and again in the final result.
        drawer.showRows([first, speech(3.2, .me, "Mira will check", final: false)])
        XCTAssertEqual(try XCTUnwrap(opacity(of: "Mira will")), shown, accuracy: 0.001)
        drawer.showRows([speech(2.9, .me, "Mira will check."), first])
        // The final text is darker than a draft.
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(opacity(of: "Mira will")), shown)
        XCTAssertLessThan(try XCTUnwrap(opacity(of: "Mira will")), 0.85)
        XCTAssertNil(opacity(of: "First."))
        ticks.finish()

        drawer.showRows([speech(2.9, .me, "Mira will check.", translation: "Mira prüft."), first])
        XCTAssertFalse(hasTemporaryColor)
        XCTAssertFalse(ticks.isRunning)
    }

    func testAPhraseThatSplitsInTwoDoesNotFadeTheWordsThatWereThere() {
        open(with: [speech(1, .them, "We start tomorrow then we ship on Friday", final: false)])
        drawer.showRows([speech(1, .them, "We start tomorrow.", final: false), speech(4, .them, "Then we ship on Friday.", final: false)])
        XCTAssertFalse(hasTemporaryColor)

        drawer.showRows([speech(1, .them, "We start tomorrow.", final: false), speech(4, .them, "Then we ship on Friday.", final: false),
                         speech(8, .them, "And we rest.", final: false)])
        XCTAssertEqual(opacity(of: "And we rest."), 0)
        XCTAssertNil(opacity(of: "Then we ship"))
    }

    func testTheViewGlidesToTheEndAndANewRowInTheMiddleMakesNoJump() {
        open(with: rows(12))
        let start = clip.bounds.minY
        drawer.showRows(rows(13))
        XCTAssertEqual(clip.bounds.minY, start)
        ticks.step(3)
        let middle = clip.bounds.minY
        XCTAssertGreaterThan(middle, start)
        XCTAssertGreaterThan(distanceToEnd, 1)

        drawer.showRows(rows(14))
        drawer.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, middle)
        ticks.step()
        XCTAssertGreaterThan(clip.bounds.minY, middle)
        XCTAssertGreaterThan(distanceToEnd, 1)
        XCTAssertFalse(showsReturnToLive)
        ticks.finish()

        XCTAssertLessThan(abs(distanceToEnd), 1)
        XCTAssertFalse(showsReturnToLive)
    }

    func testAScrollUpInTheMiddleStopsTheGlide() {
        open(with: rows(12))
        drawer.showRows(rows(13))
        ticks.step(2)
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 30))
        let place = clip.bounds.minY
        XCTAssertTrue(showsReturnToLive)
        ticks.finish()
        XCTAssertEqual(clip.bounds.minY, place)

        drawer.returnToLive()
        XCTAssertEqual(clip.bounds.minY, place)
        XCTAssertFalse(showsReturnToLive)
        ticks.step(2)
        XCTAssertGreaterThan(clip.bounds.minY, place)
        ticks.finish()
        XCTAssertLessThan(abs(distanceToEnd), 1)
    }

    func testASelectionInTheMiddleStopsTheGlide() {
        open(with: rows(12))
        drawer.showRows(rows(13))
        ticks.step(2)
        let place = clip.bounds.minY
        text.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertTrue(showsReturnToLive)
        ticks.finish()
        XCTAssertEqual(clip.bounds.minY, place)
    }

    func testAResizeInTheMiddleEndsTheGlideAtTheEnd() {
        open(with: rows(12))
        drawer.showRows(rows(13))
        ticks.step(2)
        window.setContentSize(NSSize(width: 380, height: 240))
        drawer.layoutSubtreeIfNeeded()
        XCTAssertLessThan(abs(distanceToEnd), 1)
        XCTAssertFalse(showsReturnToLive)
    }

    func testTheTextStaysInPlaceWhenTheRestIsLaidOutAfterAMotionOfThePanel() throws {
        open(with: rows(200))
        let manager = try XCTUnwrap(text.layoutManager)
        for width in [CGFloat(460), 380] {
            drawer.isPanelMoving = true
            window.setContentSize(NSSize(width: width, height: 280))
            drawer.layoutSubtreeIfNeeded()
            XCTAssertLessThan(manager.firstUnlaidCharacterIndex(), (text.string as NSString).length)
            XCTAssertLessThan(abs(distanceToEnd), 1)
            if width == 460 { drawer.isPanelMoving = false }
            XCTAssertLessThan(abs(distanceToEnd), 1)
            XCTAssertFalse(showsReturnToLive)
        }

        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 60))
        XCTAssertTrue(showsReturnToLive)
        func placeOfLastRow() -> CGFloat {
            let glyph = manager.glyphIndexForCharacter(at: (text.string as NSString).range(of: "Row 199").location)
            return manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY - clip.bounds.minY
        }
        let place = placeOfLastRow()
        drawer.isPanelMoving = false

        XCTAssertEqual(manager.firstUnlaidCharacterIndex(), (text.string as NSString).length)
        XCTAssertEqual(placeOfLastRow(), place, accuracy: 1)
        clip.scroll(to: .zero)
        XCTAssertEqual(text.bounds.height, ceil(manager.usedRect(for: text.textContainer!).height) + 20, accuracy: 1)
    }

    func testReduceMotionShowsTheEndAndTheNewRowAtOnce() {
        reduceMotion = true
        open(with: rows(12))
        drawer.showRows(rows(13))
        XCTAssertFalse(hasTemporaryColor)
        XCTAssertLessThan(abs(distanceToEnd), 1)
        clip.scroll(to: .zero)
        drawer.returnToLive()
        XCTAssertLessThan(abs(distanceToEnd), 1)
        XCTAssertFalse(ticks.isRunning)
    }

    func testClearingOrLeavingTheWindowStopsEverything() {
        open(with: rows(12))
        drawer.showRows(rows(13))
        XCTAssertTrue(ticks.isRunning)
        drawer.clear()
        XCTAssertFalse(ticks.isRunning)
        XCTAssertEqual(text.string, "")

        drawer.showRows(rows(2))
        XCTAssertTrue(ticks.isRunning)
        window.contentView = NSView()
        XCTAssertFalse(ticks.isRunning)
        XCTAssertFalse(hasTemporaryColor)
    }
}
