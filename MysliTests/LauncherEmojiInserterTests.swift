import XCTest
@testable import Mysli

@MainActor
final class LauncherEmojiInserterTests: XCTestCase {
    private enum StubError: Error {
        case unicodeFailed
        case pasteFailed
    }

    private var unicodeSender: FakeUnicodeSender!
    private var pasteboard: FakeEmojiPasteboard!
    private var copied: [String]!
    private var delayedWork: [@MainActor () -> Void]!
    private var launcherIsKey = false

    override func setUp() {
        super.setUp()
        unicodeSender = FakeUnicodeSender()
        pasteboard = FakeEmojiPasteboard()
        copied = []
        delayedWork = []
        launcherIsKey = false
    }

    override func tearDown() {
        unicodeSender = nil
        pasteboard = nil
        copied = nil
        delayedWork = nil
        launcherIsKey = false
        super.tearDown()
    }

    private func makeInserter(
        trusted: Bool,
        immediateDelay: Bool = true
    ) -> LauncherEmojiInserter {
        LauncherEmojiInserter(
            isAccessibilityTrusted: { trusted },
            unicodeSender: unicodeSender,
            pasteboard: pasteboard,
            copyToPasteboard: { [unowned self] text in self.copied.append(text) },
            isLauncherKeyWindow: { [unowned self] in self.launcherIsKey },
            delay: { [unowned self] work in
                if immediateDelay {
                    work()
                } else {
                    self.delayedWork.append(work)
                }
            }
        )
    }

    func testSingleUTF16SymbolUsesUnicodeSenderAfterDelay() {
        let inserter = makeInserter(trusted: true, immediateDelay: false)
        XCTAssertTrue(inserter.canInsertDirectly)

        var outcomes: [Bool] = []
        inserter.insert("⌘") { outcomes.append($0) }

        // Nothing fires before the focus-settle delay elapses.
        XCTAssertEqual(delayedWork.count, 1)
        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertTrue(pasteboard.pasted.isEmpty)
        XCTAssertTrue(copied.isEmpty)

        delayedWork.removeFirst()()

        inserter.insert("→") { outcomes.append($0) }
        XCTAssertEqual(delayedWork.count, 1)
        delayedWork.removeFirst()()

        XCTAssertEqual(unicodeSender.sent, ["⌘", "→"])
        XCTAssertTrue(pasteboard.pasted.isEmpty)
        XCTAssertTrue(copied.isEmpty)
        XCTAssertEqual(outcomes, [true, true])
    }

    func testMultiUTF16EmojiUsesPasteboardAfterDelay() async {
        let inserter = makeInserter(trusted: true, immediateDelay: false)
        let glyphs = ["🔥", "👍🏽", "🧑‍💻"]

        for glyph in glyphs {
            let succeeded = await withCheckedContinuation { continuation in
                inserter.insert(glyph) { result in
                    continuation.resume(returning: result)
                }
                XCTAssertEqual(self.delayedWork.count, 1)
                XCTAssertTrue(self.unicodeSender.sent.isEmpty)
                let work = self.delayedWork.removeFirst()
                work()
            }
            XCTAssertTrue(succeeded)
        }

        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertEqual(pasteboard.pasted.map(\.value), glyphs)
        XCTAssertTrue(copied.isEmpty)
    }

    func testBMPUnicodeFailureFallsBackToPasteboardThenCopy() async {
        unicodeSender.errorToThrow = StubError.unicodeFailed

        // Case 1: Unicode fails, transient pasteboard succeeds.
        let inserter = makeInserter(trusted: true)
        let pasteSucceeded = await withCheckedContinuation { continuation in
            inserter.insert("⌘") { result in
                continuation.resume(returning: result)
            }
        }
        XCTAssertTrue(pasteSucceeded)
        XCTAssertEqual(unicodeSender.sent, ["⌘"])
        XCTAssertEqual(pasteboard.pasted.map(\.value), ["⌘"])
        XCTAssertTrue(copied.isEmpty)

        // Case 2: Both Unicode and pasteboard fail -> falls back to plain clipboard copy.
        pasteboard.errorToThrow = StubError.pasteFailed
        let fellBack = await withCheckedContinuation { continuation in
            inserter.insert("→") { result in
                continuation.resume(returning: result)
            }
        }
        XCTAssertFalse(fellBack)
        XCTAssertEqual(unicodeSender.sent, ["⌘", "→"])
        XCTAssertEqual(pasteboard.pasted.map(\.value), ["⌘", "→"])
        XCTAssertEqual(copied, ["→"])
    }

    func testMultiScalarPasteFailureFallsBackToCopy() async {
        pasteboard.errorToThrow = StubError.pasteFailed
        let inserter = makeInserter(trusted: true)

        let outcome = await withCheckedContinuation { continuation in
            inserter.insert("🔥") { result in
                continuation.resume(returning: result)
            }
        }

        XCTAssertFalse(outcome)
        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertEqual(pasteboard.pasted.map(\.value), ["🔥"])
        XCTAssertEqual(copied, ["🔥"])
    }

    func testUntrustedAccessibilityCopiesImmediatelyWithoutDelayOrEvents() {
        let inserter = makeInserter(trusted: false, immediateDelay: false)
        XCTAssertFalse(inserter.canInsertDirectly)

        var outcomes: [Bool] = []
        inserter.insert("⌘") { outcomes.append($0) }
        inserter.insert("🔥") { outcomes.append($0) }

        XCTAssertTrue(delayedWork.isEmpty)
        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertTrue(pasteboard.pasted.isEmpty)
        XCTAssertEqual(copied, ["⌘", "🔥"])
        XCTAssertEqual(outcomes, [false, false])
    }

    func testCopyAlwaysWritesDirectlyWithoutDelayOrEvents() {
        let inserter = makeInserter(trusted: true, immediateDelay: false)

        inserter.copy("⌘")
        inserter.copy("👍🏽")

        XCTAssertTrue(delayedWork.isEmpty)
        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertTrue(pasteboard.pasted.isEmpty)
        XCTAssertEqual(copied, ["⌘", "👍🏽"])
    }

    func testNewInsertionAndCancelPendingInvalidatePendingTimerAndSkipStaleWork() {
        let inserter = makeInserter(trusted: true, immediateDelay: false)

        // Starting a second insertion before the first delay elapses cancels the first insertion.
        var outcomes: [Bool] = []
        inserter.insert("⌘") { outcomes.append($0) }
        inserter.insert("→") { outcomes.append($0) }
        XCTAssertEqual(delayedWork.count, 2)

        for work in delayedWork { work() }
        delayedWork.removeAll()

        XCTAssertEqual(unicodeSender.sent, ["→"])
        XCTAssertEqual(outcomes, [true])

        // Explicit cancelPending() drops queued work completely.
        inserter.insert("★") { outcomes.append($0) }
        XCTAssertTrue(inserter.hasPendingInsertion)
        inserter.cancelPending()
        XCTAssertFalse(inserter.hasPendingInsertion)
        for work in delayedWork { work() }
        delayedWork.removeAll()

        XCTAssertEqual(unicodeSender.sent, ["→"])
        XCTAssertEqual(outcomes, [true])

        // Real RunLoop Timer path stores and invalidates the 50 ms Timer synchronously without waiting.
        let timerInserter = LauncherEmojiInserter(
            isAccessibilityTrusted: { true },
            unicodeSender: unicodeSender,
            pasteboard: pasteboard,
            copyToPasteboard: { [unowned self] text in self.copied.append(text) },
            isLauncherKeyWindow: { false }
        )
        timerInserter.insert("⌘")
        XCTAssertTrue(timerInserter.hasActivePendingTimer)
        timerInserter.cancelPending()
        XCTAssertFalse(timerInserter.hasActivePendingTimer)
        XCTAssertFalse(timerInserter.hasPendingInsertion)
    }

    func testLauncherPanelBecomingKeyAgainSkipsSyntheticEventsAndFallsBackToCopy() {
        let inserter = makeInserter(trusted: true, immediateDelay: false)

        var outcomes: [Bool] = []
        inserter.insert("⌘") { outcomes.append($0) }
        launcherIsKey = true
        delayedWork.removeFirst()()

        inserter.insert("🔥") { outcomes.append($0) }
        delayedWork.removeFirst()()

        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertTrue(pasteboard.pasted.isEmpty)
        XCTAssertEqual(copied, ["⌘", "🔥"])
        XCTAssertEqual(outcomes, [false, false])
    }
}
