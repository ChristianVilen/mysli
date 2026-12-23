import AppKit
import XCTest
@testable import Mysli

@MainActor
final class MeetingAudioRowTests: XCTestCase {
    private var counts: [(deliver: @MainActor (MeetingAudioUsage?) -> Void, task: Task<Void, Never>)] = []
    private var cleanups: [CheckedContinuation<MeetingAudioCleanupResult?, Never>] = []
    private var cleanedUp: [MeetingAudioUsage] = []
    private var asked: [MeetingAudioUsage] = []
    private var answers: [@MainActor (Bool) -> Void] = []
    private var announced: [String] = []
    private var window: NSWindow!
    private var row: MeetingAudioRow!

    override func setUp() {
        super.setUp()
        row = MeetingAudioRow(services: MeetingAudioServices(
            count: { [unowned self] deliver in
                let task = Task<Void, Never> {}
                counts.append((deliver, task))
                return task
            },
            cleanUp: { [unowned self] usage in
                cleanedUp.append(usage)
                return await withCheckedContinuation { cleanups.append($0) }
            },
            ask: { [unowned self] _, usage, answered in
                asked.append(usage)
                answers.append(answered)
                return { answered(false) }
            }), announce: { [unowned self] text, _ in announced.append(text) })
        window = notesTestWindow(row)
    }

    private func usage(meetings: Int, total: Int64 = 5_000_000, each: Int64 = 1_000_000) -> MeetingAudioUsage {
        let root = URL(fileURLWithPath: "/Users/example/Meetings")
        return MeetingAudioUsage(root: root, totalBytes: total, cleanable: (0..<meetings).map {
            .init(folder: MeetingFolder(url: root.appendingPathComponent("\($0)")), bytes: each)
        })
    }

    private func show(_ usage: MeetingAudioUsage) {
        row.refresh()
        counts.last?.deliver(usage)
    }

    /// Sends the action also when the button is off, as a second click that is already on its way.
    private func click() {
        _ = row.button.sendAction(row.button.action, to: row.button.target)
    }

    private func startCleanup() async {
        click()
        answers.last?(true)
        await waitUntil { !cleanups.isEmpty }
        XCTAssertEqual(cleanups.count, 1)
    }

    /// Ends the cleanup, and waits for the count after it.
    private func endCleanup(_ result: MeetingAudioCleanupResult) async {
        let before = counts.count
        cleanups.first?.resume(returning: result)
        await waitUntil { counts.count > before }
        XCTAssertEqual(counts.count, before + 1)
    }

    func testTwoClicksAskOnceAndCleanOnce() async {
        show(usage(meetings: 2))
        click()
        click()
        XCTAssertEqual(asked.count, 1)

        answers[0](true)
        XCTAssertFalse(row.button.isEnabled, "the cleanup runs")
        await waitUntil { !cleanups.isEmpty }
        row.refresh()
        counts.last?.deliver(usage(meetings: 2))
        XCTAssertFalse(row.button.isEnabled, "the cleanup still runs")
        click()
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(cleanedUp.count, 1)

        await endCleanup(.init(moved: 2))
        XCTAssertFalse(row.button.isEnabled, "the last count is wrong after the cleanup")
        counts.last?.deliver(usage(meetings: 1))
        XCTAssertTrue(row.button.isEnabled)
        XCTAssertTrue(row.note.isHidden, "everything moved")
        XCTAssertEqual(announced, [])
    }

    func testTheCleanupTakesWhatTheQuestionShowed() async {
        let shown = usage(meetings: 1)
        show(shown)
        click()
        show(usage(meetings: 2))

        answers[0](true)
        await waitUntil { !cleanedUp.isEmpty }

        XCTAssertEqual(asked, [shown])
        XCTAssertEqual(cleanedUp, [shown])
        await endCleanup(.init(moved: 1))
    }

    func testCancelAndTheEndOfTheQuestionStartNoCleanup() async {
        show(usage(meetings: 1))
        click()
        answers[0](false)
        click()
        XCTAssertEqual(asked.count, 2, "ready after Cancel")
        row.endQuestion()
        answers.last?(true)
        for _ in 0..<10 { await Task.yield() }

        XCTAssertEqual(cleanedUp, [])
        click()
        XCTAssertEqual(asked.count, 3, "ready after the end of the question")
    }

    func testTheButtonIsOffDuringTheFirstCountAndWithNothingToCleanUp() {
        row.refresh()
        XCTAssertFalse(row.button.isEnabled)
        click()
        counts.last?.deliver(usage(meetings: 0))
        XCTAssertFalse(row.button.isEnabled)
        click()
        XCTAssertEqual(asked, [])

        show(usage(meetings: 1))
        XCTAssertTrue(row.button.isEnabled)
    }

    func testTheButtonKeepsTheFocusAfterCancelAndDuringANewCount() {
        show(usage(meetings: 1))
        window.makeFirstResponder(row.button)
        click()
        XCTAssertTrue(row.button.isEnabled, "the question is open")
        answers[0](false)
        row.refresh()

        XCTAssertTrue(row.button.isEnabled, "counting again")
        XCTAssertTrue(window.firstResponder === row.button)
        counts.last?.deliver(usage(meetings: 1))
        XCTAssertTrue(window.firstResponder === row.button)
    }

    func testTheFirstCountMovesTheFocusToTheButtonOnlyFromTheOtherControl() {
        let other = NSButton(), chosen = NSButton()
        row.addArrangedSubview(other)
        row.addArrangedSubview(chosen)
        for (focused, expected) in [(other, row.button), (chosen, chosen)] {
            row.pageOpened()
            row.takeFocusAfterCount(from: other)
            window.makeFirstResponder(focused)

            counts.last?.deliver(usage(meetings: 1))

            XCTAssertTrue(window.firstResponder === expected)
        }
    }

    func testANewCountCancelsTheOlderOneAndIgnoresIt() {
        row.refresh()
        row.pageOpened()
        XCTAssertEqual(counts.map(\.task.isCancelled), [true, false])

        counts[1].deliver(usage(meetings: 0, total: 0))
        counts[0].deliver(usage(meetings: 7))

        XCTAssertEqual(row.value.stringValue, "None")
    }

    func testAFolderThatCannotBeReadEndsTheCount() {
        row.refresh()
        XCTAssertEqual(row.value.stringValue, "Counting…")

        counts[0].deliver(nil)

        XCTAssertEqual(row.value.stringValue, "\(Bundle.main.appName) cannot read the meetings folder")
        XCTAssertFalse(row.button.isEnabled)
    }

    func testTheNoteOfACleanupStaysWhenThePageOpensDuringIt() async {
        show(usage(meetings: 3))
        await startCleanup()
        row.pageOpened()
        await endCleanup(.init(moved: 4, skipped: 2, failed: 1))

        let text = """
            2 meetings kept the audio, because something changed after the count or the meeting is in use. Wait until \(Bundle.main.appName) finishes its work, then try again.
            \(Bundle.main.appName) could not move all the audio of 1 meeting to the Trash. Try again, or delete the audio in Finder.
            """
        XCTAssertFalse(row.note.isHidden)
        XCTAssertEqual(row.note.stringValue, text)
        XCTAssertEqual(announced, [text])

        row.pageOpened()
        XCTAssertTrue(row.note.isHidden)
    }

    func testACleanupOfAnotherFolderLeavesNoNote() async {
        show(usage(meetings: 3))
        await startCleanup()
        row.folderChanged()
        await endCleanup(.init(skipped: 3))
        XCTAssertTrue(row.note.isHidden)
        XCTAssertEqual(announced, [])

        cleanups = []
        counts.last?.deliver(usage(meetings: 1))
        await startCleanup()
        await endCleanup(.init(skipped: 1))
        XCTAssertFalse(row.note.isHidden, "a cleanup of the new folder")
    }

    func testTheValueGivesTheSpaceAndTheFinishedMeetings() {
        let english = Locale(identifier: "en_US")
        for (usage, text) in [
            (usage(meetings: 0, total: 0), "None"),
            (usage(meetings: 0, total: 12_400_000_000), "12.4 GB · none that can go to the Trash"),
            (usage(meetings: 1, total: 12_400_000_000, each: 290_000_000), "12.4 GB · 290 MB in 1 finished meeting"),
            (usage(meetings: 41, total: 12_400_000_000, each: 200_000_000), "12.4 GB · 8.2 GB in 41 finished meetings")
        ] {
            XCTAssertEqual(MeetingAudioRow.text(for: usage, locale: english), text)
        }
    }

}
