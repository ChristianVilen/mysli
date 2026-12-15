import XCTest
@testable import Mysli

@MainActor
final class LauncherEmojiInserterTests: XCTestCase {
    private enum StubError: Error {
        case unicodeFailed
        case pasteFailed
    }

    private final class FakeUnicodeSender: UnicodeKeystrokeSending {
        var sent: [String] = []
        var errorToThrow: Error?

        func sendUnicode(_ text: String) throws {
            sent.append(text)
            if let errorToThrow {
                throw errorToThrow
            }
        }
    }

    @MainActor
    private final class FakePasteboard: DictationPasting {
        var isBusy = false
        var pasted: [PasteText] = []
        var errorToThrow: Error?

        func paste(_ text: PasteText) async throws {
            pasted.append(text)
            if let errorToThrow {
                throw errorToThrow
            }
        }

        func whenIdle() async {}
    }

    private var unicodeSender: FakeUnicodeSender!
    private var pasteboard: FakePasteboard!
    private var copied: [String]!
    private var delayedWork: [@MainActor () -> Void]!

    override func setUp() {
        super.setUp()
        unicodeSender = FakeUnicodeSender()
        pasteboard = FakePasteboard()
        copied = []
        delayedWork = []
    }

    override func tearDown() {
        unicodeSender = nil
        pasteboard = nil
        copied = nil
        delayedWork = nil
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
        inserter.insert("→") { outcomes.append($0) }

        // Nothing fires before the focus-settle delay elapses.
        XCTAssertEqual(delayedWork.count, 2)
        XCTAssertTrue(unicodeSender.sent.isEmpty)
        XCTAssertTrue(pasteboard.pasted.isEmpty)
        XCTAssertTrue(copied.isEmpty)

        for work in delayedWork { work() }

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
}
