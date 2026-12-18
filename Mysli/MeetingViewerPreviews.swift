#if DEBUG
import AppKit
import SwiftUI

// The toolbar is part of the window, so these previews show only the content below it.

#Preview("Meeting viewer · Transcript", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.preview(.done, pane: .transcript)
}

#Preview("Meeting viewer · Needs Update Notes", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.preview(.needsUpdateNotes, pane: .transcript)
}

#Preview("Meeting viewer · Notes", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.preview(.done, pane: .notes)
}

#Preview("Meeting viewer · Recording", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.preview(.recording, pane: .transcript)
}

#Preview("Meeting viewer · Summary not ready", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.preview(.waitingForSummary, pane: .transcript)
}

#Preview("Meeting viewer · Failed", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.preview(.failedSummary, pane: .transcript)
}

#Preview("Meeting library", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.libraryPreview()
}

#Preview("Meeting library · Filter", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.libraryPreview(filter: "release")
}

#Preview("Meeting library · No meetings", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.libraryPreview(empty: true)
}

#Preview("Meeting library · Ask answered", traits: .fixedLayout(width: 1100, height: 650)) {
    MeetingViewerSample.askPreview()
}

/// Sample meetings for the viewer's previews and pictures.
@MainActor
enum MeetingViewerSample {
    enum State: CaseIterable {
        case done
        /// Done, and `learnedWords` learned a word of its questions.
        case needsUpdateNotes
        case recording
        case waitingForSummary
        case failedSummary
    }

    /// Writes the files of a meeting in `state` to a new folder in `root`.
    static func meeting(_ state: State, in root: URL) throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: root, startingAt: Date(timeIntervalSince1970: 1_796_725_800))
        try meeting.saveDisplayTitle("Release planning (2.4)")
        FileManager.default.createFile(atPath: meeting.audioURL(.microphone).path, contents: Data())
        FileManager.default.createFile(atPath: meeting.audioURL(.system).path, contents: Data())
        try meeting.write(MeetingNoteDocument.render(notes(in: meeting)), to: .notes)
        guard state != .recording else { return meeting }
        try meeting.write(transcript, to: .transcript)
        if state == .done || state == .needsUpdateNotes { try meeting.write(summary, to: .summary) }
        if state == .needsUpdateNotes {
            try meeting.write(#"{"questions": [{"heard": "slow sync", "kind": "term", "quote": "What about the slow sync that the beta testers reported?"}]}"#,
                              to: .questions)
        }
        if state == .failedSummary {
            try meeting.write(MeetingProcessor.failureText(
                step: .summarize,
                message: "claude took too long and was stopped\n"
                    + "gemini exited with status 1: Quota exceeded for **gemini-2.5-pro**. Try again in 1 hour.",
                at: Date(timeIntervalSince1970: 1_796_729_400)), to: .failure)
        }
        return meeting
    }

    /// Inert services. The notes view of the meeting is made at the first ask, as in the app.
    static func services(root: URL, recording: MeetingFolder?, wordsToCheck: Int = 0,
                         notesView: @escaping (MeetingFolder) throws -> MeetingTypedNotesView?) -> MeetingViewerServices {
        MeetingViewerServices(
            meetingsFolder: { root }, recordingMeeting: { recording }, hasJob: { _ in false },
            wordsToCheck: { _ in wordsToCheck }, knownWords: { learnedWords }, checkWords: { _ in },
            canUpdateSummary: { _ in false }, updateSummary: { _, _ in }, updateNotes: { _ in },
            canRetry: { if case .failed? = $0.stage() { true } else { false } }, retry: { _ in },
            notesView: notesView, leftNotes: { _ in }, openURL: { _ in }, showInFinder: { _ in }, copy: { _ in })
    }

    static let learnedWords = KnownWordsList(markdown: "- slow sync → **SlowSync** ✓\n")

    /// The "now" of the library samples: Tuesday 8 December 2026 at 15:00, local time.
    static let libraryNow = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 15))!

    /// Writes eight meetings to `root`, with each state. "Release planning (2.4)" has every file.
    static func library(in root: URL) throws -> (selected: MeetingFolder, recording: MeetingFolder) {
        let selected = try meeting(.done, in: root)
        func at(_ day: Int, _ hour: Int, _ minute: Int, year: Int = 2026, month: Int = 12) -> Date {
            Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        }
        let recording = try libraryMeeting("Design review", at: at(8, 14, 0), state: .recording, in: root)
        try libraryMeeting("Weekly sync with the support team, the product owners, and the designers",
                           at: at(7, 16, 0), state: .inProgress, in: root)
        try libraryMeeting("Customer call: Acme", at: at(4, 13, 0), state: .failed, in: root)
        try libraryMeeting("1:1 with Maikki", at: at(3, 9, 30), state: .done, in: root)
        try libraryMeeting("Budget", at: at(2, 11, 0), state: .done, in: root)
        try libraryMeeting(nil, at: at(27, 15, 0, month: 11), state: .done, in: root)
        try libraryMeeting("Release retro", at: at(12, 10, 0, year: 2025), state: .done, in: root)
        return (selected, recording)
    }

    @discardableResult
    private static func libraryMeeting(_ title: String?, at start: Date, state: MeetingLibraryRow.State,
                                       in root: URL) throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: root, startingAt: start)
        if let title { try meeting.saveDisplayTitle(title) }
        FileManager.default.createFile(atPath: meeting.audioURL(.microphone).path, contents: Data())
        switch state {
        case .recording: break
        case .inProgress: try meeting.write("**[00:00:01] Me:** Hello", to: .transcript)
        case .failed: try meeting.write("# Transcription Failed", to: .failure)
        case .done: try meeting.write(SummaryDocument.markdown(title: meeting.title, body: "## Summary\nA short meeting."),
                                      to: .summary)
        }
        return meeting
    }

    /// The split view with inert services, at `libraryNow`.
    static func libraryContent(root: URL, recording: MeetingFolder?, keeping owner: AnyObject? = nil) -> MeetingViewerSplitController {
        MeetingViewerSplitController(services: services(root: root, recording: recording) { meeting in
            _ = owner // The closure keeps the sample folder for as long as the preview lives.
            return try notesView(for: meeting)
        }, now: { libraryNow })
    }

    static func libraryPreview(filter: String = "", empty: Bool = false) -> NSViewController {
        let folder = SampleFolder()
        do {
            let sample = empty ? nil : try library(in: folder.url)
            let content = libraryContent(root: folder.url, recording: sample?.recording, keeping: folder)
            content.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 650)
            if let sample { content.show(sample.selected, pane: .transcript) } else { content.reload() }
            content.sidebar.filter(by: filter)
            return content
        } catch {
            let label = NSTextField(wrappingLabelWithString: error.localizedDescription)
            return AppKitPreview.host(label, size: NSSize(width: 360, height: 80))
        }
    }

    static func sampleAskAnswer(meetings: [MeetingFolder]) -> MeetingAskAnswer {
        let sources = meetings.enumerated().map { index, meeting in
            MeetingAskSource(number: index + 1, meeting: meeting, title: meeting.title,
                             start: meeting.start(calendar: .current))
        }
        return MeetingAskAnswer(
            markdown: """
            Version 2.4 moves to **Tuesday 16 December** so the new export format gets a full test round [1].

            - **Old export format:** stays supported for one more version while users migrate [1].
            - **Slow sync (>10,000 files):** deferred to version 2.5 rather than blocking 2.4 [1][2].
            """,
            sources: sources,
            usedFallback: false,
            checkedSummaryCount: max(sources.count, 5)
        )
    }

    static func askPreview() -> NSViewController {
        let folder = SampleFolder()
        do {
            let sample = try library(in: folder.url)
            let content = libraryContent(root: folder.url, recording: sample.recording, keeping: folder)
            content.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 650)
            content.show(sample.selected, pane: .transcript)
            let rows = MeetingLibrary.load(from: folder.url, recording: sample.recording, calendar: .current)
                .filter { $0.state == .done }
            let cited = Array(rows.prefix(2).map(\.meeting))
            content.showAsk()
            content.detail.askView.setQuestion("What did we decide about version 2.4 and slow sync?")
            content.detail.askView.showState(.answered(sampleAskAnswer(meetings: cited)))
            return content
        } catch {
            let label = NSTextField(wrappingLabelWithString: error.localizedDescription)
            return AppKitPreview.host(label, size: NSSize(width: 360, height: 80))
        }
    }

    static func notesView(for meeting: MeetingFolder) throws -> MeetingTypedNotesView {
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let snapshot = session.savedText
        session.context = { (.idle, .updated(snapshot: snapshot)) }
        return MeetingTypedNotesView(session: session, requestUpdate: {}, confirmReload: { _ in false })
    }

    static func preview(_ state: State, pane: MeetingViewerPane) -> NSViewController {
        let folder = SampleFolder()
        do {
            let meeting = try meeting(state, in: folder.url)
            let detail = MeetingViewerDetailController(services: services(root: folder.url,
                                                                          recording: state == .recording ? meeting : nil) { meeting in
                _ = folder // The closure keeps the sample folder for as long as the preview lives.
                let view = try notesView(for: meeting)
                view.showSampleNotesOnly()
                return view
            })
            detail.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 650)
            detail.show(meeting, pane: pane)
            return detail
        } catch {
            let label = NSTextField(wrappingLabelWithString: error.localizedDescription)
            return AppKitPreview.host(label, size: NSSize(width: 360, height: 80))
        }
    }

    private static func notes(in meeting: MeetingFolder) throws -> [MeetingNoteEntry] {
        var entries = [
            MeetingNoteEntry(time: .recording(755), text: "Mention the keyboard shortcut and export format in the release notes."),
            MeetingNoteEntry(time: .recording(771), text: "Maikki will send the release checklist."),
        ]
        let image = NSImage(size: NSSize(width: 260, height: 100), flipped: false) { rect in
            NSColor.systemIndigo.withAlphaComponent(0.15).setFill()
            rect.fill()
            ("Release checklist" as NSString).draw(at: NSPoint(x: 16, y: 60), withAttributes: [
                .font: NSFont.boldSystemFont(ofSize: 16), .foregroundColor: NSColor.labelColor,
            ])
            ("Review notes   ·   Check export   ·   Publish" as NSString).draw(at: NSPoint(x: 16, y: 32), withAttributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
            ])
            return true
        }
        if let data = image.tiffRepresentation {
            let attachment = try MeetingScreenshotStore(meeting: meeting).write(MeetingScreenshot.decode(data))
            entries.append(MeetingNoteEntry(time: .afterRecording, text: "Checklist from the call.", attachments: [attachment]))
        }
        return entries
    }

    private static let summary = SummaryDocument.markdown(title: "Release planning (2.4)", body: """
        ## Executive summary
        - Version 2.4 moves to **Tuesday 16 December** so the new export format gets a full test round.
        - Maikki owns the release checklist; Jon finishes the keyboard shortcut and release notes.
        - Slow sync on large folders (>10,000 files) is not a regression and moves to version 2.5.

        ## Summary
        The team agreed to ship version 2.4 on 16 December, one week later than planned, so that the new \
        export format can go through a full test round. Maikki owns the release checklist. Jon finishes the \
        keyboard shortcut and updates the release notes. The beta reports about slow sync are **not** a blocker.

        ## Decisions
        - Version 2.4 ships on Tuesday 16 December.
        - The new export format goes in the release. The old format stays for one more version.
        - Slow sync on very large folders moves to version 2.5.

        ## Action items
        - [x] Maikki: Send the release checklist to the team.
        - [ ] Jon: Finish the keyboard shortcut for export and add it to the release notes.
        - [x] **Me:** Book the release review for Monday 15 December.
        - [ ] Maikki: Ask support for the three most common export questions.
        - [ ] Unclear: Write a migration note for users of the old `export.csv` format.

        ## Key points
        - The beta had 214 testers. 9 of them reported problems with the export.
        - Sync is slow only for folders with more than 10,000 files. It is *not* a regression.
          - Folders that large are rare: about 2 % of the users have one.
        - Support wants the migration note one week before the release. See [the support plan](https://example.com/support).
        """)

    private static var transcript: String {
        let maikki = TeamsSpeakerName("Maikki").map(Speaker.teams) ?? .them
        let jon = TeamsSpeakerName("Jon").map(Speaker.teams) ?? .them
        let lines: [(Speaker, TimeInterval, String)] = [
            (.me, 4, "Okay, let's start. The main question today is whether 2.4 can still go out on the ninth."),
            (maikki, 12, "I don't think so. The export format needs one more full test round, and that takes at least four days."),
            (jon, 25, "Agreed. I'd rather move the date than ship the export half tested."),
            (.me, 33, "So what date would work?"),
            (maikki, 37, "Tuesday the sixteenth. That gives us the test round and a buffer for fixes."),
            (.me, 46, "Fine with me. Let's call that the decision. Jon, where is the keyboard shortcut?"),
            (jon, 53, "The code is done. I still need to add it to the release notes and the help page."),
            (.me, 64, "Good. What about the slow sync that the beta testers reported?"),
            (maikki, 70, "It only happens with very large folders, more than ten thousand files. I'd move it to 2.5."),
            (.them, 81, "Same. It's not a regression, it was always like that."),
            (.me, 88, "Okay, 2.5 then. Do we keep the old export format?"),
            (maikki, 93, "For one more version, yes. Some users have scripts that read it."),
        ]
        return Transcript.markdown(lines.map { TranscriptLine(speaker: $0.0, start: $0.1, text: $0.2) },
                                   title: "Release planning (2.4)", duration: 2538,
                                   by: "Whisper large-v3-v20240930_turbo", after: [], rooms: .notDiarized, teams: .empty)
            + "\n---\n\nKnown words applied: my key → Maikki (2)."
    }
}

private final class SampleFolder {
    let url = FileManager.default.temporaryDirectory.appending(path: "mysli-meeting-viewer-preview-\(UUID().uuidString)")

    deinit { try? FileManager.default.removeItem(at: url) }
}
#endif
