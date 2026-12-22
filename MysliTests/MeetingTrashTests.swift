import AppKit
import XCTest
@testable import Mysli

@MainActor
final class MeetingTrashTests: MeetingNotesTestCase {
    private var trash: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        trash = try makeTemporaryDirectory()
        // A rename into another folder, as `trashItem` does on one volume. Not seen in a real run.
        trashItem = { [unowned self] in
            try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent))
        }
    }

    private func doneMeeting(hour: Int = 9) throws -> MeetingFolder {
        let meeting = try leftoverMeeting(at: localDate(2026, 10, 22, hour, 0), transcript: true)
        try meeting.write("# Sync\nDone.", to: .summary)
        return meeting
    }

    private func refusal(_ meeting: MeetingFolder) -> MeetingTrashError? {
        do {
            try sut.moveToTrash(meeting)
            return nil
        } catch {
            return error
        }
    }

    private func assertStays(_ meeting: MeetingFolder, _ message: String, line: UInt = #line) throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.url.path), message, line: line)
        XCTAssertEqual(try trashed(), [], message, line: line)
    }

    private func trashed() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: trash.path)
    }

    func testTheWholeFolderMovesAndTheMeetingLeavesTheMenu() throws {
        let kept = try doneMeeting(hour: 9)
        let meeting = try doneMeeting(hour: 10)
        sut.menuWillOpen()
        XCTAssertEqual(sut.recentNotesMeetings, [meeting, kept])
        var changes = 0
        sut.onMeetingsChanged = { changes += 1 }
        XCTAssertTrue(sut.canMoveToTrash(meeting))

        XCTAssertNil(refusal(meeting))

        XCTAssertEqual(try trashed(), [meeting.name])
        let moved = MeetingFolder(url: trash.appendingPathComponent(meeting.name))
        XCTAssertEqual(moved.stage(), .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.audioURL(.system).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: meeting.url.path))
        XCTAssertEqual(sut.recentNotesMeetings, [kept])
        XCTAssertEqual(changes, 1)
    }

    func testAMeetingThatRecordsOrIsPausedStays() async throws {
        await recorder.toggleRecording()
        let meeting = try XCTUnwrap(recorder.activeMeeting)

        for phase in [RecorderPhase.recording, .paused] {
            XCTAssertEqual(recorder.phase, phase)
            XCTAssertFalse(sut.canMoveToTrash(meeting))
            XCTAssertEqual(refusal(meeting), .busy)
            hostTime = HostTime(seconds: 1_010)
            recorder.pause()
        }
        try assertStays(meeting, "recording")
    }

    func testAMeetingWithAJobStays() async throws {
        transcriber = SuspendedTranscriber()
        sut = makeController()
        let running = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        let waiting = try leftoverMeeting(at: localDate(2026, 10, 22, 10, 0))
        sut.resumeUnfinished()
        await waitUntil { sut.jobStatus(for: running) == .running("Transcribing") }
        XCTAssertEqual(sut.jobStatus(for: waiting), .waiting)

        for meeting in [running, waiting] {
            XCTAssertFalse(sut.canMoveToTrash(meeting))
            XCTAssertEqual(refusal(meeting), .busy)
            try assertStays(meeting, "job")
        }
    }

    func testAJobThatStartsWhileTheQuestionIsOpenKeepsTheMeeting() throws {
        let meeting = try doneMeeting()
        XCTAssertTrue(sut.canMoveToTrash(meeting))
        sut.updateSummary(meeting)

        XCTAssertEqual(refusal(meeting), .busy)

        try assertStays(meeting, "a job was added")
    }

    func testAMeetingWithUnsavedNotesStays() throws {
        let meeting = try doneMeeting()
        let session = try sut.typedNotes(for: meeting)
        try meeting.write("Changed elsewhere", to: .notes)
        session.setFirstRow("Unsaved draft")
        XCTAssertTrue(session.hasUnsavedChanges)

        XCTAssertFalse(sut.canMoveToTrash(meeting))
        XCTAssertEqual(refusal(meeting), .unsavedNotes)

        try assertStays(meeting, "unsaved notes")
    }

    func testAFolderThatAnotherWriterHoldsStays() throws {
        let meeting = try doneMeeting()

        let folderLock = try meeting.lock()
        XCTAssertEqual(refusal(meeting), .locked)
        folderLock.release()

        let notesLock = try FileLock.acquire(at: meeting.url.appendingPathComponent(".notes.lock"))
        XCTAssertEqual(refusal(meeting), .locked)
        notesLock.release()

        try assertStays(meeting, "locked")
        XCTAssertNil(refusal(meeting), "both locks are free again")
    }

    func testWhenMacOSRefusesTheMeetingAndItsNotesStayInUse() throws {
        let meeting = try doneMeeting()
        let session = try sut.typedNotes(for: meeting)
        trashItem = { _ in throw CocoaError(.featureUnsupported) }
        var changes = 0
        sut.onMeetingsChanged = { changes += 1 }

        XCTAssertEqual(refusal(meeting), .notMoved)

        try assertStays(meeting, "refused")
        XCTAssertEqual(changes, 0)
        session.setFirstRow("Still open")
        XCTAssertEqual(try savedNoteTexts(in: meeting), ["Still open"])
        try meeting.lock().release()
    }

    func testOnlyAMeetingInTheMeetingsFolderMoves() throws {
        let elsewhere = try makeTemporaryDirectory()
        let outside = try MeetingFolder.create(in: elsewhere, startingAt: clock)
        try outside.write("# Sync\nDone.", to: .summary)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let link = MeetingFolder(url: root.appendingPathComponent("Linked"))
        try FileManager.default.createSymbolicLink(at: link.url, withDestinationURL: outside.url)
        let noMeeting = MeetingFolder(url: root.appendingPathComponent("Holiday photos"))
        try FileManager.default.createDirectory(at: noMeeting.url, withIntermediateDirectories: false)

        for folder in [outside, link, noMeeting] {
            XCTAssertEqual(refusal(folder), .notInMeetingsFolder, folder.name)
            try assertStays(folder, folder.name)
        }
        XCTAssertEqual(outside.stage(), .done)
    }

    func testAFolderThatIsAlreadyGoneOnlyLeavesTheList() throws {
        let meeting = try doneMeeting()
        sut.menuWillOpen()
        try FileManager.default.removeItem(at: meeting.url)

        XCTAssertNil(refusal(meeting))

        XCTAssertEqual(sut.recentNotesMeetings, [])
        XCTAssertEqual(try trashed(), [])
    }

    func testTheNotesCloseAndNothingWritesTheFolderAgain() throws {
        let meeting = try doneMeeting()
        let session = try sut.typedNotes(for: meeting)
        session.setFirstRow("Saved")

        XCTAssertNil(refusal(meeting))
        session.setFirstRow("Typed after the move")

        XCTAssertFalse(FileManager.default.fileExists(atPath: meeting.url.path))
        let moved = MeetingFolder(url: trash.appendingPathComponent(meeting.name))
        XCTAssertEqual(try savedNoteTexts(in: moved), ["Saved"])
        XCTAssertFalse(sut.hasUnsavedTypedNotes)
        XCTAssertNoThrow(try FileLock.acquire(at: moved.url.appendingPathComponent(".notes.lock")).release())
    }

    func testAFailureOfTheMeetingIsForgotten() async throws {
        (transcriber as? FakeTranscriber)?.byFileName["them.caf"] = .failure(TestError(errorDescription: "Broken"))
        let meeting = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        sut.resumeUnfinished()
        await sut.waitUntilIdle()
        XCTAssertNotNil(sut.jobStatus(for: meeting))

        XCTAssertNil(refusal(meeting))

        XCTAssertNil(sut.jobStatus(for: meeting))
    }

    // MARK: The question

    func testOnlyAClickMovesAndEscapeCancels() throws {
        final class Clicks: NSObject {
            var buttons: [NSButton] = []
            @objc func click(_ sender: NSButton) { buttons.append(sender) }
        }
        let clicks = Clicks()
        let alert = MeetingTrashAlert.make(title: "Sync")
        alert.layout()
        for button in alert.buttons {
            button.target = clicks
            button.action = #selector(Clicks.click(_:))
        }
        let cancel = try XCTUnwrap(alert.buttons.first { !$0.hasDestructiveAction })
        XCTAssertEqual(alert.buttons.count(where: \.hasDestructiveAction), 1)

        for (characters, keyCode) in [("\u{1b}", UInt16(53)), ("\r", UInt16(36))] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: alert.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
            _ = alert.window.performKeyEquivalent(with: event)
        }

        XCTAssertEqual(clicks.buttons, [cancel], "Escape cancels, and Return does nothing")
    }
}
