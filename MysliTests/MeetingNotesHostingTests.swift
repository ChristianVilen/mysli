import AppKit
import XCTest
@testable import Mysli

@MainActor
final class MeetingNotesHostingTests: MeetingNotesTestCase {
    private var slot: FakeNotesSlot!
    private var shownInViewer: [MeetingFolder] = []
    private var panelReleases = 0
    private var hosting: MeetingNotesHosting!

    override func setUpWithError() throws {
        try super.setUpWithError()
        slot = FakeNotesSlot()
        shownInViewer = []
        panelReleases = 0
        hosting = MeetingNotesHosting(panel: slot, recorder: recorder, notes: sut,
                                      showInViewer: { [unowned self] in shownInViewer.append($0) })
        hosting.onPanelReleasedNotes = { [unowned self] in panelReleases += 1 }
        sut.onStateChange = { [unowned self] in hosting.activeMeetingChanged() }
    }

    private func recordWithNotesInThePanel() async throws -> (MeetingFolder, MeetingTypedNotesView) {
        await recorder.toggleRecording()
        let meeting = try XCTUnwrap(recorder.activeMeeting)
        try hosting.open(meeting)
        return (meeting, try XCTUnwrap(slot.attached))
    }

    private func makeUnsaved(_ view: MeetingTypedNotesView) throws {
        try view.session.meeting.write("Changed elsewhere", to: .notes)
        view.session.setFirstRow("Unsaved draft")
        XCTAssertTrue(view.session.hasUnsavedChanges)
    }

    func testNotesOfTheRecordingMeetingOpenInThePanelAndNeverInTheViewer() async throws {
        let (meeting, view) = try await recordWithNotesInThePanel()

        XCTAssertEqual(view.session.meeting, meeting)
        XCTAssertTrue(shownInViewer.isEmpty)
        XCTAssertNil(try hosting.notesView(for: meeting))
    }

    func testNotesOfAnotherMeetingOpenInTheViewerWithOneViewForTheMeeting() throws {
        let meeting = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))

        try hosting.open(meeting)

        XCTAssertEqual(shownInViewer, [meeting])
        XCTAssertNil(slot.attached)
        let view = try XCTUnwrap(hosting.notesView(for: meeting))
        XCTAssertEqual(view.session.meeting, meeting)
        XCTAssertTrue(try hosting.notesView(for: meeting) === view)
    }

    func testTheViewerGetsNotesThatStayInThePanelAfterStopOnlyWhenThePanelLetsGo() async throws {
        let (meeting, view) = try await recordWithNotesInThePanel()
        try makeUnsaved(view)
        recorder.stopRecording()
        XCTAssertTrue(slot.attached === view)
        XCTAssertNil(try hosting.notesView(for: meeting))

        slot.onCloseNotes?()

        XCTAssertEqual(panelReleases, 1)
        XCTAssertTrue(try hosting.notesView(for: meeting) === view)
    }

    func testOpeningAStoppedMeetingWhoseNotesAreInThePanelMovesThemToTheViewer() async throws {
        let (meeting, view) = try await recordWithNotesInThePanel()
        recorder.stopRecording()

        try hosting.open(meeting)

        XCTAssertNil(slot.attached)
        XCTAssertEqual(shownInViewer, [meeting])
        XCTAssertTrue(try hosting.notesView(for: meeting) === view)
    }

    func testANewRecordingTakesThePanelWithoutOpeningAWindowAndKeepsAnUnsavedDraft() async throws {
        let (first, view) = try await recordWithNotesInThePanel()
        try makeUnsaved(view)
        recorder.stopRecording()

        await recorder.toggleRecording()

        XCTAssertNotEqual(recorder.activeMeeting, first)
        XCTAssertNil(slot.attached)
        XCTAssertTrue(shownInViewer.isEmpty)
        XCTAssertEqual(panelReleases, 1)
        XCTAssertTrue(try hosting.notesView(for: first) === view)
        XCTAssertEqual(view.session.firstRowText, "Unsaved draft")
    }

    func testClosingUnsavedNotesInThePanelKeepsTheDraftForTheNextOpen() async throws {
        let (meeting, view) = try await recordWithNotesInThePanel()
        try makeUnsaved(view)

        slot.onCloseNotes?()
        XCTAssertNil(slot.attached)
        try hosting.open(meeting)

        XCTAssertTrue(slot.attached === view)
    }

    func testClosingSavedNotesInThePanelReleasesTheSessionOnce() async throws {
        let (meeting, view) = try await recordWithNotesInThePanel()

        slot.onCloseNotes?()
        slot.onCloseNotes?()

        XCTAssertNil(slot.attached)
        XCTAssertEqual(panelReleases, 1)
        XCTAssertFalse(try sut.typedNotes(for: meeting) === view.session)
    }

    func testTheNotesOfAMeetingInTheTrashLeaveThePanelAndAPutBackMeetingGetsNewOnes() async throws {
        let (meeting, view) = try await recordWithNotesInThePanel()
        recorder.stopRecording()
        await sut.waitUntilIdle()
        XCTAssertTrue(slot.attached === view)
        let trashed = try makeTemporaryDirectory().appendingPathComponent(meeting.name)
        trashItem = { try FileManager.default.moveItem(at: $0, to: trashed) }

        try sut.moveToTrash(meeting)

        XCTAssertNil(slot.attached)
        try FileManager.default.moveItem(at: trashed, to: meeting.url)
        let next = try XCTUnwrap(hosting.notesView(for: meeting))
        XCTAssertFalse(next === view)
        next.session.setFirstRow("After Put Back")
        XCTAssertEqual(try savedNoteTexts(in: meeting), ["After Put Back"])
    }

    func testWhenTheViewerLeavesAMeetingItReleasesSavedNotesAndKeepsAnUnsavedDraft() throws {
        let saved = try leftoverMeeting(at: localDate(2026, 10, 22, 9, 0))
        let unsaved = try leftoverMeeting(at: localDate(2026, 10, 23, 9, 0))
        let savedView = try XCTUnwrap(hosting.notesView(for: saved))
        hosting.viewerLeft(saved)
        let unsavedView = try XCTUnwrap(hosting.notesView(for: unsaved))
        try makeUnsaved(unsavedView)
        hosting.viewerLeft(unsaved)

        XCTAssertFalse(try hosting.notesView(for: saved) === savedView)
        hosting.viewerLeft(saved)
        XCTAssertTrue(try hosting.notesView(for: unsaved) === unsavedView)
    }
}

@MainActor
private final class FakeNotesSlot: MeetingNotesSlot {
    private(set) var attached: MeetingTypedNotesView?
    var onCloseNotes: (() -> Void)?

    func attachNotes(_ view: MeetingTypedNotesView) { attached = view }
    func detachNotes() { attached = nil }
}
