import AppKit
import XCTest
@testable import Mysli

@MainActor
final class MeetingCombinedPanelTests: XCTestCase {
    func testNativeTypingSplitAndTypingUndoAndRedoAsSeparateActions() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: localDate(2026, 11, 3, 10, 0))
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let view = MeetingTypedNotesView(session: session, requestUpdate: {})
        let window = notesTestWindow(view)
        defer { window.close() }
        session.undoManager.groupsByEvent = false
        func event(_ action: () -> Void) {
            session.undoManager.beginUndoGrouping()
            action()
            session.undoManager.endUndoGrouping()
        }
        let first = try XCTUnwrap(descendants(view).compactMap { $0 as? NoteRowTextView }.first)
        event { first.insertText("First", replacementRange: first.selectedRange()) }
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        event { first.keyDown(with: enter) }
        let second = try XCTUnwrap(descendants(view).compactMap { $0 as? NoteRowTextView }.last)
        event { second.insertText("Second", replacementRange: second.selectedRange()) }

        session.undoManager.undo()
        XCTAssertEqual(session.entries.map(\.text), ["First", ""])
        session.undoManager.undo()
        XCTAssertEqual(session.entries.map(\.text), ["First"])
        session.undoManager.undo()
        XCTAssertEqual(try MeetingTypedNotesFile.read(in: meeting), "")
        session.undoManager.redo()
        session.undoManager.redo()
        session.undoManager.redo()
        XCTAssertEqual(session.entries.map(\.text), ["First", "Second"])
        XCTAssertEqual(MeetingNoteDocument.parse(try meeting.read(.notes)).map(\.text), ["First", "Second"])
        XCTAssertTrue(descendants(view).contains { $0 === second })
    }

    func testAppendingRowKeepsExistingScreenshotViewAndEditor() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: localDate(2026, 11, 3, 10, 0))
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let view = MeetingTypedNotesView(session: session, requestUpdate: {})
        let window = notesTestWindow(view)
        defer { window.close() }
        let editor = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTextView }.first)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 10, pixelsHigh: 10,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let image = try MeetingScreenshot.decode(XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
        try session.addScreenshot(image, to: XCTUnwrap(session.entries.first?.id))
        let preview = try XCTUnwrap(descendants(view).compactMap { $0 as? NSImageView }.first)
        XCTAssertNotNil(session.splitEntry(id: session.entries[0].id, selection: NSRange(location: 0, length: 0)))
        XCTAssertEqual(session.entries.count, 2)
        XCTAssertTrue(descendants(view).contains { $0 === preview })
        XCTAssertTrue(descendants(view).contains { $0 === editor })
    }

    func testNotesRemainAfterStopAndNoticeExpires() async throws {
        let root = try makeTemporaryDirectory()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let live = FakeLiveTranscriber()
        var expire: (() -> Void)?
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }, requestMicrophoneAccess: { true }),
            root: { root }, capture: FakeMeetingAudioCapture(), liveTranscriber: live,
            notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer(), alertStartFailure: { _, _ in .dismiss },
            hostNow: { HostTime(seconds: 1_000) }, closeSavedNoticeLater: { expire = $0 })
        let panel = MeetingControlsPanel(recorder: recorder, settings: settings, screens: CombinedTestScreens(),
                                         liveTranslator: FixedLiveTranslator.sample, displayOptions: { (true, true) })
        panel.bindRecorder()
        await recorder.toggleRecording()
        let meeting = try XCTUnwrap(recorder.activeMeeting)
        let session = try MeetingTypedNotesSession(meeting: meeting)
        session.noteTime = { recorder.noteTime(for: meeting) }
        let view = MeetingTypedNotesView(session: session, requestUpdate: {})
        var closed = 0
        panel.onCloseNotes = {
            closed += 1
            panel.detachNotes()
        }
        panel.openTranscript()
        panel.attachNotes(view)
        XCTAssertNotNil(view.onTimestampClick)
        let drawer = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? MeetingTranscriptDrawer }.first)
        XCTAssertFalse(drawer.isHidden)
        XCTAssertGreaterThan(drawer.frame.height, 0)
        live.send(.started)
        live.send(.result(LiveResult(track: .system, start: 0, end: 2,
                                    text: "We can start the work tomorrow.", isFinal: true, finalizedThrough: 2)))
        await waitUntil { recorder.livePreview?.rows.isEmpty == false }
        let editorBefore = try XCTUnwrap(descendants(view).compactMap { $0 as? NoteRowTextView }.first)
        editorBefore.insertText("Decisions and action items", replacementRange: editorBefore.selectedRange())
        editorBefore.setSelectedRange(NSRange(location: 3, length: 2))
        panel.cancelOperation(nil)
        XCTAssertEqual(panel.frame.height, 42)
        XCTAssertTrue(view.isHidden)
        XCTAssertEqual(closed, 0)
        let notesButton = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Write meeting notes" })
        notesButton.performClick(nil)
        XCTAssertFalse(view.isHidden)
        XCTAssertEqual(editorBefore.selectedRange(), NSRange(location: 3, length: 2))
        XCTAssertTrue(editorBefore.undoManager?.canUndo == true)
        XCTAssertTrue(drawer.isHidden)
        let transcriptButton = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Show live transcript" })
        transcriptButton.performClick(nil)
        XCTAssertFalse(view.isHidden)
        XCTAssertFalse(drawer.isHidden)
        XCTAssertEqual(closed, 0)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(panel.frame.width, 460)
        XCTAssertGreaterThan(editorBefore.visibleRect.width, 0)
        XCTAssertGreaterThan(editorBefore.visibleRect.height, 0)
        try capture(panel, name: "combined")
        recorder.stopRecording()
        XCTAssertNil(view.onTimestampClick)
        expire?()
        try capture(panel, name: "after-stop")
        XCTAssertTrue(panel.isVisible)
        let grip = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? MeetingDrawerGrip }
            .first { $0.accessibilityLabel() == "Resize meeting notes" })
        XCTAssertFalse(grip.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(grip.visibleRect.height, 0)
        let oldFrame = panel.frame
        grip.onBegan?()
        grip.onMoved?(CGSize(width: -100, height: -40))
        grip.onEnded?()
        XCTAssertGreaterThan(panel.frame.width, oldFrame.width)
        XCTAssertGreaterThan(panel.frame.height, oldFrame.height)
        XCTAssertTrue(descendants(try XCTUnwrap(panel.contentView)).contains { $0 === view })
        let editor = try XCTUnwrap(descendants(view).compactMap { $0 as? NoteRowTextView }.first)
        editor.insertText(" after stop", replacementRange: editor.selectedRange())
        XCTAssertTrue(session.entries.first?.text.contains("after stop") == true)
        panel.cancelOperation(nil)
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(view.isHidden)
        XCTAssertFalse(descendants(try XCTUnwrap(panel.contentView)).contains { $0 === view })
        panel.close()
    }

    func testHiddenNotesAreReleasedAtStopSoSavedNoticeExpiresCleanly() async throws {
        let root = try makeTemporaryDirectory()
        var expire: (() -> Void)?
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }, requestMicrophoneAccess: { true }),
            root: { root }, capture: FakeMeetingAudioCapture(), liveTranscriber: FakeLiveTranscriber(),
            notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer(), alertStartFailure: { _, _ in .dismiss },
            closeSavedNoticeLater: { expire = $0 })
        let panel = MeetingControlsPanel(recorder: recorder,
                                        settings: Settings(defaults: UserDefaults(suiteName: UUID().uuidString)!, loginItem: FakeLoginItem()),
                                        screens: CombinedTestScreens(), liveTranslator: FixedLiveTranslator.sample,
                                        displayOptions: { (true, true) })
        panel.bindRecorder()
        await recorder.toggleRecording()
        let view = MeetingTypedNotesView(session: try MeetingTypedNotesSession(meeting: XCTUnwrap(recorder.activeMeeting)), requestUpdate: {})
        var closed = 0
        panel.onCloseNotes = {
            closed += 1
            panel.detachNotes()
        }
        panel.attachNotes(view)
        panel.cancelOperation(nil)
        XCTAssertEqual(closed, 0)
        XCTAssertTrue(view.isHidden)

        recorder.stopRecording()
        XCTAssertEqual(closed, 1)
        XCTAssertTrue(panel.isVisible, "saved notice remains visible until timer expires")
        XCTAssertFalse(view.isHidden)
        XCTAssertNil(view.onTimestampClick)

        expire?()
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(closed, 1)
        panel.close()
    }

    private func recordingPanelWithNotes(capture: FakeMeetingAudioCapture = FakeMeetingAudioCapture()) async throws
        -> (recorder: MeetingRecorder, panel: MeetingControlsPanel, notes: MeetingTypedNotesView) {
        let root = try makeTemporaryDirectory()
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }, requestMicrophoneAccess: { true }),
            root: { root }, capture: capture, liveTranscriber: FakeLiveTranscriber(),
            notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer(),
            closeSavedNoticeLater: { _ in })
        let panel = MeetingControlsPanel(recorder: recorder,
                                         settings: Settings(defaults: UserDefaults(suiteName: UUID().uuidString)!, loginItem: FakeLoginItem()),
                                         screens: CombinedTestScreens(), liveTranslator: FixedLiveTranslator.sample,
                                         displayOptions: { (true, true) })
        panel.bindRecorder()
        await recorder.toggleRecording()
        let session = try MeetingTypedNotesSession(meeting: XCTUnwrap(recorder.activeMeeting))
        let notes = MeetingTypedNotesView(session: session, requestUpdate: {})
        panel.attachNotes(notes)
        return (recorder, panel, notes)
    }

    func testNotesStayHiddenAfterStopUntilTheShareEnds() async throws {
        let (recorder, panel, notes) = try await recordingPanelWithNotes()
        defer { panel.close() }
        recorder.setScreenSharing(true)
        XCTAssertFalse(panel.isVisible)

        recorder.stopRecording()
        XCTAssertFalse(panel.isVisible)

        recorder.setScreenSharing(false)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(notes.isHiddenOrHasHiddenAncestor)
    }

    func testAnInterruptionDuringAShareShowsOnlyItsNoticeAndKeepsTheNotesForLater() async throws {
        let capture = FakeMeetingAudioCapture()
        let (recorder, panel, notes) = try await recordingPanelWithNotes(capture: capture)
        defer { panel.close() }
        var closed = 0
        panel.onCloseNotes = { closed += 1 }
        recorder.setScreenSharing(true)

        capture.interrupt(reason: "The display was disconnected.")
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(notes.isHiddenOrHasHiddenAncestor)

        try XCTUnwrap(descendants(XCTUnwrap(panel.contentView)).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Close" }).performClick(nil)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(closed, 0)

        recorder.setScreenSharing(false)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(notes.isHiddenOrHasHiddenAncestor)
    }

    func testOpeningTheNotesWhileTheControlsAreHiddenShowsTheControls() async throws {
        let (recorder, panel, notes) = try await recordingPanelWithNotes()
        defer { panel.close(); recorder.shutDown() }
        recorder.setScreenSharing(true)

        panel.attachNotes(notes)
        recorder.onControlsChange?()

        XCTAssertTrue(panel.isVisible, "the next tick does not take the notes away again")
        XCTAssertFalse(notes.isHiddenOrHasHiddenAncestor)
    }

    func testClosingNotesThatAreNotSavedLeavesTheNoticeThatOpensThem() async throws {
        let (recorder, panel, _) = try await recordingPanelWithNotes()
        defer { panel.close() }
        recorder.hasUnsavedNotes = { _ in true }
        panel.onCloseNotes = { panel.detachNotes() }
        recorder.stopRecording()

        try XCTUnwrap(descendants(XCTUnwrap(panel.contentView)).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Close" }).performClick(nil)

        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(recorder.controls?.hasUnsavedNotes, true)
    }

    func testExplicitCloseReleasesNotesOnce() async throws {
        let root = try makeTemporaryDirectory()
        var expire: (() -> Void)?
        let recorder = MeetingRecorder(
            permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                            microphoneAccess: { .granted }, requestMicrophoneAccess: { true }),
            root: { root }, capture: FakeMeetingAudioCapture(), liveTranscriber: FakeLiveTranscriber(),
            notifier: FakeNotifier(), sleepPreventer: FakeSleepPreventer(), alertStartFailure: { _, _ in .dismiss },
            closeSavedNoticeLater: { expire = $0 })
        let panel = MeetingControlsPanel(recorder: recorder,
                                        settings: Settings(defaults: UserDefaults(suiteName: UUID().uuidString)!, loginItem: FakeLoginItem()),
                                        screens: CombinedTestScreens(), liveTranslator: FixedLiveTranslator.sample,
                                        displayOptions: { (true, true) })
        panel.bindRecorder()
        await recorder.toggleRecording()
        let view = MeetingTypedNotesView(session: try MeetingTypedNotesSession(meeting: XCTUnwrap(recorder.activeMeeting)), requestUpdate: {})
        var closed = 0
        panel.onCloseNotes = {
            closed += 1
            panel.detachNotes()
        }
        panel.openTranscript()
        panel.attachNotes(view)
        recorder.stopRecording()
        expire?()
        let close = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Close" })
        close.performClick(nil)
        close.performClick(nil)
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(panel.isVisible)
        panel.close()
    }
    func testEditingAndUndoSurviveRehostingTheSameView() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: localDate(2026, 11, 3, 10, 0))
        let session = try MeetingTypedNotesSession(meeting: meeting)
        session.noteTime = { .recording(12) }
        let view = MeetingTypedNotesView(session: session, requestUpdate: {})
        let first = notesTestWindow(view)
        defer { first.close() }
        let editor = try XCTUnwrap(descendants(view).compactMap { $0 as? NSTextView }.first)
        first.makeFirstResponder(editor)
        editor.insertText("Decision", replacementRange: editor.selectedRange())
        XCTAssertTrue(descendants(view).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "0:12" })
        XCTAssertEqual(session.entries.first?.text, "Decision")
        XCTAssertEqual(MeetingNoteDocument.parse(try meeting.read(.notes)).first?.text, "Decision")
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        first.contentView = nil
        let second = notesTestWindow(view)
        defer { second.close() }
        second.makeFirstResponder(editor)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 2))
        editor.undoManager?.undo()
        XCTAssertEqual(session.entries.first?.text, "")
        XCTAssertEqual(try MeetingTypedNotesFile.read(in: meeting), "")
        XCTAssertEqual(session.entries.first?.time, .recording(12))
    }

    func testShiftEnterAddsALineBreakInTheSameRow() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: localDate(2026, 11, 3, 10, 0))
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let view = MeetingTypedNotesView(session: session, requestUpdate: {})
        let window = notesTestWindow(view)
        defer { window.close() }
        let editor = try XCTUnwrap(descendants(view).compactMap { $0 as? NoteRowTextView }.first)
        window.makeFirstResponder(editor)
        editor.insertText("First", replacementRange: editor.selectedRange())
        let shiftEnter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
                                                        windowNumber: window.windowNumber, context: nil,
                                                        characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        editor.keyDown(with: shiftEnter)
        XCTAssertEqual(session.entries.map(\.text), ["First\n"])
    }

    func testPastingScreenshotSavesImageAndShowsPreview() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: localDate(2026, 11, 3, 10, 0))
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let view = MeetingTypedNotesView(session: session, requestUpdate: {})
        let window = notesTestWindow(view)
        defer { window.close() }
        let editor = try XCTUnwrap(descendants(view).compactMap { $0 as? NoteRowTextView }.first)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                     isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let board = NSPasteboard.withUniqueName()
        board.declareTypes([.png], owner: nil)
        board.setData(png, forType: .png)
        XCTAssertTrue(editor.pasteImage(from: board))
        let name = try XCTUnwrap(session.entries.first?.attachments.first)
        XCTAssertNotNil(MeetingScreenshotStore(meeting: meeting).read(named: name))
        XCTAssertTrue(try meeting.read(.notes).contains("attachments/" + name))
        XCTAssertFalse(descendants(view).compactMap { $0 as? NSImageView }.isEmpty)
        editor.undoManager?.undo()
        XCTAssertEqual(session.entries.first?.attachments, [])
        XCTAssertNotNil(MeetingScreenshotStore(meeting: meeting).read(named: name))
        board.releaseGlobally()
    }

    func testDroppingFileImportsPngIntoOriginalMeeting() throws {
        let root = try makeTemporaryDirectory()
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 11, 3, 10, 0))
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let view = MeetingTypedNotesView(session: session, requestUpdate: {})
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                     isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let source = root.appendingPathComponent("dragged.png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: source)
        let board = NSPasteboard.withUniqueName()
        board.writeObjects([source as NSURL])
        XCTAssertTrue(view.dropImage(from: board))
        let name = try XCTUnwrap(session.entries.first?.attachments.first)
        XCTAssertNotNil(MeetingScreenshotStore(meeting: meeting).read(named: name))
        XCTAssertTrue(try meeting.read(.notes).contains("attachments/" + name))
        board.releaseGlobally()
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func capture(_ panel: NSWindow, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_COMBINED_SNAPSHOTS"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let view = try XCTUnwrap(panel.contentView)
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            panel.appearance = NSAppearance(named: appearance)
            view.layoutSubtreeIfNeeded()
            view.needsDisplay = true
            view.displayIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            panel.appearance?.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
            let image = NSImage(size: view.bounds.size, flipped: false) { rect in
                (appearance == .darkAqua ? NSColor.darkGray : NSColor.lightGray).setFill()
                rect.fill()
                bitmap.draw(in: rect)
                return true
            }
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let data = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try data.write(to: directory.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }
}

private final class CombinedTestScreens: Screens {
    let all = [ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                              visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))]
    let mainIndex: Int? = 0
}
