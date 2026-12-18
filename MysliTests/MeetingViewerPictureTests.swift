import AppKit
import XCTest
@testable import Mysli

#if DEBUG
@MainActor
final class MeetingViewerPictureTests: XCTestCase {
    /// Writes one PNG per viewer state, in light and dark, when MYSLI_MEETING_VIEWER_SNAPSHOTS names a folder.
    /// The pictures show the content below the toolbar:
    ///
    ///     TEST_RUNNER_MYSLI_MEETING_VIEWER_SNAPSHOTS="$HOME/meeting-viewer-snapshots" xcodebuild -project Mysli.xcodeproj \
    ///         -scheme Mysli test -only-testing:MysliTests/MeetingViewerPictureTests
    func testWritesAPictureOfEachState() async throws {
        let folder = try pictureFolder("MYSLI_MEETING_VIEWER_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_MEETING_VIEWER_SNAPSHOTS for meeting viewer pictures.")
        let root = try makeTemporaryDirectory()
        let states: [(name: String, state: MeetingViewerSample.State, pane: MeetingViewerPane)] = [
            ("done-transcript", .done, .transcript),
            ("needs-update-notes", .needsUpdateNotes, .transcript),
            ("done-notes", .done, .notes),
            ("recording", .recording, .transcript),
            ("summary-not-ready", .waitingForSummary, .transcript),
            ("failed", .failedSummary, .transcript),
        ]
        for (name, state, pane) in states {
            let meeting = try MeetingViewerSample.meeting(state, in: root)
            let detail = MeetingViewerDetailController(services: MeetingViewerSample.services(
                root: root, recording: state == .recording ? meeting : nil, notesView: MeetingViewerSample.notesView(for:)))
            detail.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 648)
            await detail.show(meeting, pane: pane)?.value
            try writePictures(of: detail.view, named: name, in: folder)
            if state == .done && pane == .transcript {
                detail.executiveSummaryView.toggle()
                detail.view.layoutSubtreeIfNeeded()
                try writePictures(of: detail.view, named: "done-executive-expanded", in: folder)
            }
            detail.leave()
        }

        // Also capture an older meeting with only ## Summary (fallback into Executive Summary card).
        let legacy = try MeetingFolder.create(in: root, startingAt: Date(timeIntervalSince1970: 1_796_700_000))
        try legacy.saveDisplayTitle("Legacy sync (fallback)")
        FileManager.default.createFile(atPath: legacy.audioURL(.microphone).path, contents: Data())
        try legacy.write("""
            # Legacy sync (fallback)

            ## Summary
            Beta export testing runs through Wednesday. The version 2.4 release moves to Monday 20 January so support can review the migration guide.

            ## Decisions
            - Ship version 2.4 on 20 January.
            - Keep the legacy CSV format for one more release.
            """, to: .summary)
        let detail = MeetingViewerDetailController(services: MeetingViewerSample.services(
            root: root, recording: nil, notesView: MeetingViewerSample.notesView(for:)))
        detail.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 648)
        await detail.show(legacy, pane: .transcript)?.value
        try writePictures(of: detail.view, named: "done-fallback-collapsed", in: folder)
        detail.leave()
    }

    /// The sidebar and the meeting, with the sample meetings at `MeetingViewerSample.libraryNow`.
    /// Off screen, the glass of the sidebar draws nothing, so the backdrop shows behind it, and the
    /// selection material of the selected row draws black, also in a window that is not on screen.
    func testWritesAPictureOfTheLibrary() async throws {
        let folder = try pictureFolder("MYSLI_MEETING_VIEWER_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_MEETING_VIEWER_SNAPSHOTS for meeting viewer pictures.")
        let pictures: [(name: String, filter: String, empty: Bool)] = [
            ("library", "", false),
            ("library-filter", "release", false),
            ("library-no-matches", "standup", false),
            ("library-empty", "", true),
        ]
        for (name, filter, empty) in pictures {
            let root = try makeTemporaryDirectory()
            let sample = empty ? nil : try MeetingViewerSample.library(in: root)
            let content = MeetingViewerSample.libraryContent(root: root, recording: sample?.recording)
            content.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 648)
            if let sample { content.show(sample.selected, pane: .transcript) }
            await content.reload().value
            content.sidebar.filter(by: filter)
            try writePictures(of: content.view, named: name, in: folder)
            content.leave()
        }
    }

    func testWritesAPictureOfAskAcrossMeetingsStates() async throws {
        let folder = try pictureFolder("MYSLI_MEETING_VIEWER_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_MEETING_VIEWER_SNAPSHOTS for meeting viewer pictures.")
        let root = try makeTemporaryDirectory()
        let sample = try MeetingViewerSample.library(in: root)
        let content = MeetingViewerSample.libraryContent(root: root, recording: sample.recording)
        content.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 648)
        content.show(sample.selected, pane: .transcript)
        await content.reload().value

        let doneMeetings = content.sidebar.rows.filter { $0.state == .done }.map(\.meeting)
        let cited = Array(doneMeetings.prefix(3))

        content.showAsk()
        content.detail.askView.setQuestion("What did we decide about version 2.4 and slow sync?")
        content.detail.askView.showState(.answered(MeetingViewerSample.sampleAskAnswer(meetings: cited)))
        content.view.layoutSubtreeIfNeeded()
        try writePictures(of: content.view, named: "ask-answered", in: folder)

        content.detail.askView.showState(.loading)
        content.view.layoutSubtreeIfNeeded()
        try writePictures(of: content.view, named: "ask-loading", in: folder)

        content.detail.askView.showState(.failed("Claude API has no API key. Add one in Settings → AI."))
        content.view.layoutSubtreeIfNeeded()
        try writePictures(of: content.view, named: "ask-failed", in: folder)

        content.leave()
    }
}
#endif
