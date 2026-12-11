import Cocoa
import XCTest
@testable import Mysli

@MainActor
final class ScreenshotAttachToMeetingTests: MeetingNotesTestCase {
    private func makeImage(width: Int = 40, height: Int = 20) -> NSImage {
        let cg = MockScreenCapture.makeImage(width: width, height: height)
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    func testAttachReturnsFalseWhenNoMeetingIsActive() throws {
        XCTAssertFalse(try sut.attachScreenshotToActiveMeeting(makeImage()))
        XCTAssertFalse(sut.hasUnsavedTypedNotes)
    }

    func testAttachWhileRecordingSavesToActiveMeetingAndKeepsSummaryPixelFree() async throws {
        await recorder.toggleRecording()
        let active = try XCTUnwrap(recorder.activeMeeting)
        hostTime = HostTime(seconds: 1_042)

        XCTAssertTrue(try sut.attachScreenshotToActiveMeeting(makeImage()))
        XCTAssertFalse(sut.hasUnsavedTypedNotes, "unopened session should close after atomic save")

        let notes = try active.read(.notes)
        let entries = MeetingNoteDocument.parse(notes)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].time, .recording(42))
        XCTAssertEqual(entries[0].attachments.count, 1)

        let attachmentName = entries[0].attachments[0]
        XCTAssertTrue(MeetingScreenshotStore.isValidName(attachmentName))
        XCTAssertNotNil(MeetingScreenshotStore(meeting: active).read(named: attachmentName))

        let summaryInput = MeetingNoteDocument.summaryText(entries)
        XCTAssertEqual(summaryInput, "**0:42**\n![Screenshot](attachments/\(attachmentName))")
    }

    func testAttachWhilePausedUsesPausedTimestampAndStaysBoundToActiveMeeting() async throws {
        let originalRoot = try XCTUnwrap(root)
        await recorder.toggleRecording()
        let active = try XCTUnwrap(recorder.activeMeeting)
        hostTime = HostTime(seconds: 1_015)
        recorder.pause()
        hostTime = HostTime(seconds: 1_090)

        // Changing the meetings folder in Settings must not redirect the attachment.
        let otherRoot = originalRoot.deletingLastPathComponent().appendingPathComponent("OtherMeetings", isDirectory: true)
        root = otherRoot
        sut.meetingsFolderChanged()

        XCTAssertTrue(try sut.attachScreenshotToActiveMeeting(makeImage()))

        XCTAssertFalse(FileManager.default.fileExists(atPath: otherRoot.path))
        let entries = MeetingNoteDocument.parse(try active.read(.notes))
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].time, .recording(15))
        XCTAssertEqual(entries[0].attachments.count, 1)
        XCTAssertNotNil(MeetingScreenshotStore(meeting: active).read(named: entries[0].attachments[0]))
    }

    func testAttachUpdatesOpenNotesSessionInPlaceAndSupportsUndo() async throws {
        await recorder.toggleRecording()
        let active = try XCTUnwrap(recorder.activeMeeting)
        let session = try sut.typedNotes(for: active)
        session.undoManager.groupsByEvent = false
        hostTime = HostTime(seconds: 1_010)
        session.updateEntry(id: session.entries[0].id, text: "Agenda")

        var changeCount = 0
        session.onChange = { changeCount += 1 }
        hostTime = HostTime(seconds: 1_035)

        session.undoManager.beginUndoGrouping()
        XCTAssertTrue(try sut.attachScreenshotToActiveMeeting(makeImage()))
        session.undoManager.endUndoGrouping()

        XCTAssertGreaterThan(changeCount, 0)
        XCTAssertEqual(session.entries.count, 2)
        XCTAssertEqual(session.entries[0].text, "Agenda")
        XCTAssertEqual(session.entries[0].time, .recording(10))
        XCTAssertEqual(session.entries[1].time, .recording(35))
        XCTAssertEqual(session.entries[1].attachments.count, 1)

        session.undoManager.undo()
        XCTAssertEqual(session.entries.count, 1)
        XCTAssertEqual(session.entries[0].text, "Agenda")

        session.undoManager.redo()
        XCTAssertEqual(session.entries.count, 2)
        XCTAssertEqual(session.entries[1].time, .recording(35))
        XCTAssertEqual(session.entries[1].attachments.count, 1)
    }

    func testFailedSaveOnUnopenedSessionDoesNotLeaveUnsavedDraftOrOrphanPNG() async throws {
        await recorder.toggleRecording()
        let active = try XCTUnwrap(recorder.activeMeeting)
        // Fill notes.md right up to the 64 KiB cap so adding a new row fails validation.
        try active.write(String(repeating: "a", count: MeetingTypedNotesFile.maximumBytes), to: .notes)

        XCTAssertThrowsError(try sut.attachScreenshotToActiveMeeting(makeImage()))
        XCTAssertFalse(sut.hasUnsavedTypedNotes)
        let attachmentsDir = active.url.appendingPathComponent("attachments")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: attachmentsDir.path)) ?? []
        XCTAssertTrue(files.isEmpty, "failed attach on an unopened session must not leave an orphaned PNG: \(files)")
    }
}
