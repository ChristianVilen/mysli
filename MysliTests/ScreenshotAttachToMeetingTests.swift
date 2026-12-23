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

    func testEditorAttachWithBlurRedactionOverwritesStoredFileAndClipboard() async throws {
        let striped = Self.makeStripedCGImage(width: 100, height: 80)
        let mockFiles = MockFileManager()
        let mockClipboard = MockClipboard()
        let imageStore = ImageStore(fileManager: mockFiles, clipboard: mockClipboard)
        let captured = try imageStore.store(cgImage: striped, pointScale: 2)
        XCTAssertEqual(captured.image.size, NSSize(width: 50, height: 40))

        await recorder.toggleRecording()
        let active = try XCTUnwrap(recorder.activeMeeting)
        let screens = FakeScreens(
            all: [ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                                 visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 800))],
            mainIndex: 0
        )

        let editor = EditorWindow(
            image: captured.image,
            fileURL: captured.fileURL,
            store: imageStore,
            screens: screens,
            liveText: StubEditorLiveText(),
            activation: .fake(),
            canAttachToMeeting: true,
            onAttachToMeeting: { [unowned self] image, _ in
                try self.sut.attachScreenshotToActiveMeeting(image)
            }
        )
        defer { editor.close() }

        // Blur the top half in 50x40 pt view coordinates -> top-down pixels y: 4..36.
        editor.activeTool = .blur
        editor.drawingView.beginDrag(at: CGPoint(x: 4, y: 22))
        editor.drawingView.drag(to: CGPoint(x: 46, y: 38))
        editor.drawingView.endDrag()
        editor.attachToMeetingTapped()

        XCTAssertEqual(mockFiles.writtenFiles.count, 2, "initial capture write plus redacted overwrite on attach")
        XCTAssertEqual(mockFiles.writtenFiles.last?.url, captured.fileURL)

        let diskData = try XCTUnwrap(mockFiles.writtenFiles.last?.data)
        let clipboardData = try XCTUnwrap(mockClipboard.lastPngData)
        let entries = MeetingNoteDocument.parse(try active.read(.notes))
        let attachmentName = try XCTUnwrap(entries.first?.attachments.first)
        let attachedData = try XCTUnwrap(MeetingScreenshotStore(meeting: active).read(named: attachmentName))

        for (label, pngData) in [("disk", diskData), ("clipboard", clipboardData), ("meeting", attachedData)] {
            let rep = try XCTUnwrap(NSBitmapImageRep(data: pngData), label)
            XCTAssertEqual(rep.pixelsWide, 100, label)
            XCTAssertEqual(rep.pixelsHigh, 80, label)
            let blurred = try XCTUnwrap(rep.colorAt(x: 50, y: 18)?.usingColorSpace(.deviceRGB), label)
            XCTAssertGreaterThan(blurred.redComponent, 0.2, label)
            XCTAssertLessThan(blurred.redComponent, 0.8, label)
            XCTAssertGreaterThan(blurred.greenComponent, 0.2, label)
            XCTAssertLessThan(blurred.greenComponent, 0.8, label)
        }

        let diskRep = try XCTUnwrap(NSBitmapImageRep(data: diskData))
        XCTAssertEqual(diskRep.size.width, 50, accuracy: 0.1)
        XCTAssertEqual(diskRep.size.height, 40, accuracy: 0.1)
    }

    private static func makeStripedCGImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        for x in 0..<width {
            if x.isMultiple(of: 2) {
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            } else {
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            }
            context.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        return context.makeImage()!
    }
}

@MainActor
private final class StubEditorLiveText: EditorLiveText {
    let isSupported = false
    let overlayView = NSView()
    func attach(to contentView: NSView, image: NSImage) {}
    func setEnabled(_ enabled: Bool) {}
    func stop() {}
}
