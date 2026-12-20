import AppKit
import XCTest
@testable import Mysli

final class MeetingViewerNavigationTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    @MainActor
    func testTranscriptTimestampLookupFindsNearestLineAtOrBeforeTargetAndFallsBackToFirstLine() {
        let markdown = """
        # Release planning
        Duration: 00:05:00

        **[00:00:05] Them:** Opening remarks.
        **[00:01:30] Me:** First check-in.
        **[00:01:30] Them:** Simultaneous reply.
        **[00:03:00] Me:** Closing notes.
        """
        let page = TranscriptPage(markdown: markdown)
        let rendered = MeetingDocumentRenderer.renderedTranscript(page)
        let nsString = rendered.text.string as NSString

        XCTAssertEqual(rendered.lines.map(\.seconds), [5, 90, 90, 180])

        // Exact match on first line
        let at5 = RenderedTranscript.lineRange(atOrBefore: 5, in: rendered.lines)
        XCTAssertTrue(at5.map { nsString.substring(with: $0) }?.contains("Opening remarks.") == true)

        // Between 00:01:30 and 00:03:00 picks the first line at 00:01:30
        let at105 = RenderedTranscript.lineRange(atOrBefore: 105, in: rendered.lines)
        let at105Text = at105.map { nsString.substring(with: $0) } ?? ""
        XCTAssertTrue(at105Text.contains("00:01:30"))
        XCTAssertTrue(at105Text.contains("First check-in."))
        XCTAssertFalse(at105Text.contains("Simultaneous reply."))

        // Past the end picks the last line
        let at500 = RenderedTranscript.lineRange(atOrBefore: 500, in: rendered.lines)
        XCTAssertTrue(at500.map { nsString.substring(with: $0) }?.contains("Closing notes.") == true)

        // Before the first spoken line falls back to the first spoken line
        let at0 = RenderedTranscript.lineRange(atOrBefore: 0, in: rendered.lines)
        XCTAssertEqual(at0, at5)

        // Empty transcript has no line range
        XCTAssertNil(RenderedTranscript.lineRange(atOrBefore: 10, in: []))
    }

    func testMultiTextViewFindIndexMapsMultipleSectionsAndSkipsEmptySections() {
        let first = MeetingNoteEntry(time: .recording(10), text: "Alpha note")
        let empty = MeetingNoteEntry(time: .recording(20), text: "")
        let second = MeetingNoteEntry(time: .afterRecording, text: "Beta follow-up")

        let index = MultiTextViewFindIndex(sections: [first, empty, second].map { ($0.id, $0.text) })
        XCTAssertEqual(index.segments.count, 2)
        XCTAssertEqual(index.totalLength, ("Alpha note" as NSString).length + ("Beta follow-up" as NSString).length)

        let secondStart = ("Alpha note" as NSString).length
        let mappedLocal = index.localRange(for: NSRange(location: secondStart + 5, length: 9))
        XCTAssertEqual(mappedLocal?.section, second.id)
        XCTAssertEqual(mappedLocal?.range, NSRange(location: 5, length: 9))

        let mappedGlobal = index.globalRange(for: second.id, localRange: NSRange(location: 5, length: 9))
        XCTAssertEqual(mappedGlobal, NSRange(location: secondStart + 5, length: 9))
    }

    @MainActor
    func testNotesFindClientTracksSelectionAcrossRowsWhileFindBarHasFocus() throws {
        let root = try makeTemporaryDirectory()
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 9, 0))
        try meeting.write(MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(5), text: "First needle here"),
            MeetingNoteEntry(time: .recording(25), text: "Second needle here"),
        ]), to: .notes)
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let notesView = MeetingTypedNotesView(session: session, requestUpdate: {})
        let firstEditor = try XCTUnwrap(notesView.editor(for: session.entries[0].id))
        let secondEditor = try XCTUnwrap(notesView.editor(for: session.entries[1].id))

        let match1 = NSRange(location: 6, length: 6)
        let row1Length = ("First needle here" as NSString).length
        let match2 = NSRange(location: row1Length + 7, length: 6)

        // Stepping to match 1 selects it in row 1 and reports match 1 as firstSelectedRange.
        notesView.findClient.selectedRanges = [NSValue(range: match1)]
        XCTAssertEqual(notesView.findClient.firstSelectedRange, match1)
        XCTAssertEqual(firstEditor.selectedRange(), NSRange(location: 6, length: 6))

        // Stepping to match 2 advances firstSelectedRange to row 2 and clears row 1's selection.
        notesView.findClient.selectedRanges = [NSValue(range: match2)]
        XCTAssertEqual(notesView.findClient.firstSelectedRange, match2)
        XCTAssertEqual(firstEditor.selectedRange().length, 0)
        XCTAssertEqual(secondEditor.selectedRange(), NSRange(location: 7, length: 6))
    }

    @MainActor
    func testClickingRecordingTimestampInNotesJumpsToNearestTranscriptLineWithBriefHighlight() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 10, 0))
        try meeting.saveDisplayTitle("Sync")
        try meeting.write("# Sync\nKey decisions.", to: .summary)
        try meeting.write("""
        # Sync
        Duration: 00:05:00

        **[00:00:05] Them:** Kickoff topic.
        **[00:01:30] Me:** Ship the release on Friday.
        **[00:03:00] Them:** Wrap up.
        """, to: .transcript)
        try meeting.write(MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(105), text: "Confirmed Friday ship date"),
            MeetingNoteEntry(time: .afterRecording, text: "Send follow-up email"),
            MeetingNoteEntry(time: .undated, text: "General reminder"),
        ]), to: .notes)

        var openSession: MeetingTypedNotesSession?
        var openNotesView: MeetingTypedNotesView?
        let services = MeetingViewerServices(
            meetingsFolder: { root },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { _ in 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { folder in
                let session = try openSession ?? MeetingTypedNotesSession(meeting: folder)
                openSession = session
                let view = openNotesView ?? MeetingTypedNotesView(session: session, requestUpdate: {})
                openNotesView = view
                return view
            },
            leftNotes: { _ in }
        )

        var clearHighlight: (@MainActor () -> Void)?
        let detail = MeetingViewerDetailController(services: services, scheduleHighlightClear: { action in
            clearHighlight = action
            return { clearHighlight = nil }
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = detail
        defer {
            detail.leave()
            window.close()
        }

        await detail.show(meeting, pane: .notes)?.value

        let notesView = try XCTUnwrap(detail.embeddedNotesView)
        let buttons = descendants(notesView).compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        let timestampButton = try XCTUnwrap(buttons.first { $0.attributedTitle.string == RecordedTime.format(105) })

        // Non-recording timestamps stay plain labels, never clickable buttons.
        XCTAssertNil(buttons.first { $0.attributedTitle.string == "After recording" || $0.title == "After recording" })
        XCTAssertNil(buttons.first { $0.attributedTitle.string == "Undated" || $0.title == "Undated" })

        timestampButton.performClick(nil)

        XCTAssertEqual(detail.pane, .transcript)
        XCTAssertEqual(detail.highlightedSource, .transcript)
        let highlightedRange = try XCTUnwrap(detail.highlightedRange)
        let highlightedText = (detail.transcriptTextView.string as NSString).substring(with: highlightedRange)
        XCTAssertTrue(highlightedText.contains("00:01:30"))
        XCTAssertTrue(highlightedText.contains("Ship the release on Friday."))
        XCTAssertNotNil(detail.transcriptTextView.layoutManager?.temporaryAttribute(
            .backgroundColor, atCharacterIndex: highlightedRange.location, effectiveRange: nil
        ))

        // Firing the brief highlight timer clears the temporary highlight.
        try XCTUnwrap(clearHighlight)()
        XCTAssertNil(detail.highlightedRange)
        XCTAssertNil(detail.transcriptTextView.layoutManager?.temporaryAttribute(
            .backgroundColor, atCharacterIndex: highlightedRange.location, effectiveRange: nil
        ))

        // Leaving the viewer detaches the timestamp jump handler so the notes view stays plain outside the viewer.
        detail.leave()
        XCTAssertNil(notesView.onTimestampClick)
    }

    @MainActor
    func testCommandFMenuItemOpensNativeFindBarOnFocusedPane() throws {
        let root = try makeTemporaryDirectory()
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 11, 0))
        try meeting.saveDisplayTitle("Architecture")
        try meeting.write("# Architecture\nSummary needle text.", to: .summary)
        try meeting.write("# Architecture\nDuration: 00:01:00\n\n**[00:00:10] Me:** Transcript needle text.", to: .transcript)
        try meeting.write(MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(10), text: "Notes needle text"),
        ]), to: .notes)

        var openSession: MeetingTypedNotesSession?
        let services = MeetingViewerServices(
            meetingsFolder: { root },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { _ in 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { folder in
                let session = try openSession ?? MeetingTypedNotesSession(meeting: folder)
                openSession = session
                return MeetingTypedNotesView(session: session, requestUpdate: {})
            },
            leftNotes: { _ in openSession = nil }
        )

        let controller = WorkspaceWindowController(services: services, activation: .fake(), present: { _ in })
        let window = try XCTUnwrap(controller.window)
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        let find = try XCTUnwrap(StatusMenu(sections: []).applicationMenu().items
            .compactMap(\.submenu).flatMap(\.items).first { $0.keyEquivalent == "f" })
        XCTAssertNil(find.target)
        let action = try XCTUnwrap(find.action)

        // On Home, Find… is disabled.
        XCTAssertFalse(controller.validateMenuItem(find))

        // On Meetings with no meeting shown, Find… is disabled.
        controller.selectTab(.meetings)
        let split = try XCTUnwrap(controller.meetingsSplit)
        let detail = try XCTUnwrap(controller.detail)
        XCTAssertFalse(controller.validateMenuItem(find))

        detail.show(meeting, pane: .transcript)
        XCTAssertTrue(controller.validateMenuItem(find))

        // Sidebar focused -> defaults to Summary find bar.
        window.makeFirstResponder(split.sidebar.tableView)
        XCTAssertTrue(window.tryToPerform(action, with: find))
        XCTAssertTrue(detail.isSummaryFindBarVisible)
        XCTAssertFalse(detail.isTranscriptFindBarVisible)

        // Transcript focused -> opens Transcript find bar and hides Summary find bar.
        window.makeFirstResponder(detail.transcriptTextView)
        XCTAssertTrue(window.tryToPerform(action, with: find))
        XCTAssertTrue(detail.isTranscriptFindBarVisible)
        XCTAssertFalse(detail.isSummaryFindBarVisible)

        // Notes focused -> opens Notes find bar and hides Transcript find bar.
        detail.show(meeting, pane: .notes)
        detail.focusNotes()
        XCTAssertTrue(window.tryToPerform(action, with: find))
        XCTAssertTrue(detail.isNotesFindBarVisible)
        XCTAssertFalse(detail.isTranscriptFindBarVisible)

        // Summary focused -> opens Summary find bar and hides Notes find bar.
        window.makeFirstResponder(detail.summaryTextView)
        XCTAssertTrue(window.tryToPerform(action, with: find))
        XCTAssertTrue(detail.isSummaryFindBarVisible)
        XCTAssertFalse(detail.isNotesFindBarVisible)

        // Switching to Ask hides open find bars, disables Find…, and ignores showFind even with a meeting loaded.
        controller.selectTab(.ask)
        XCTAssertFalse(detail.isSummaryFindBarVisible)
        XCTAssertFalse(controller.validateMenuItem(find))
        controller.showFind(find)
        XCTAssertFalse(detail.isSummaryFindBarVisible)
        XCTAssertFalse(detail.isTranscriptFindBarVisible)
        XCTAssertFalse(detail.isNotesFindBarVisible)
    }

    @MainActor
    func testMoreMenuUpdateSummaryAndStyleOverridePassExpectedStyleAndRespectAvailability() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 9, 10, 0))
        try meeting.write("# Standup\n\n00:00:05 Me: Ship Friday.\n", to: .transcript)
        try meeting.write("# Standup\n\n## Summary\nShip Friday.\n", to: .summary)

        var canUpdate = false
        var calls: [(MeetingFolder, SummaryStyle?)] = []
        let services = MeetingViewerServices(
            meetingsFolder: { root },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { _ in 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in canUpdate },
            updateSummary: { calls.append(($0, $1)) },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { _ in nil },
            leftNotes: { _ in }
        )

        let controller = WorkspaceWindowController(services: services, activation: .fake(), present: { _ in })
        let window = try XCTUnwrap(controller.window)
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }
        controller.selectTab(.meetings)
        let detail = try XCTUnwrap(controller.detail)

        var openedSettingsPages: [SettingsPage] = []
        controller.onOpenSettings = { openedSettingsPages.append($0) }

        let moreItem = try XCTUnwrap(window.toolbar?.items.compactMap { $0 as? NSMenuToolbarItem }.first)
        let updateSummary = try XCTUnwrap(moreItem.menu.items.first { $0.title == "Update Summary" })
        let updateAs = try XCTUnwrap(moreItem.menu.items.first { $0.title == "Update Summary As" })
        let meetingSettings = try XCTUnwrap(moreItem.menu.items.first { $0.title == "Meeting Settings…" })
        let styleItems = try XCTUnwrap(updateAs.submenu?.items)
        XCTAssertEqual(styleItems.map(\.title), SummaryStyle.allCases.map(\.title))
        XCTAssertTrue(meetingSettings.isEnabled)

        await detail.show(meeting, pane: .transcript)?.value
        XCTAssertFalse(updateSummary.isEnabled)
        XCTAssertFalse(updateAs.isEnabled)
        XCTAssertTrue(styleItems.allSatisfy { !$0.isEnabled })

        canUpdate = true
        await detail.reload()?.value
        XCTAssertTrue(updateSummary.isEnabled)
        XCTAssertTrue(updateAs.isEnabled)
        XCTAssertTrue(styleItems.allSatisfy(\.isEnabled))

        _ = (updateSummary.target as? NSObject)?.perform(updateSummary.action, with: updateSummary)
        let briefItem = try XCTUnwrap(styleItems.first { $0.title == SummaryStyle.brief.title })
        _ = (briefItem.target as? NSObject)?.perform(briefItem.action, with: briefItem)
        _ = (meetingSettings.target as? NSObject)?.perform(meetingSettings.action, with: meetingSettings)

        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].0, meeting)
        XCTAssertNil(calls[0].1)
        XCTAssertEqual(calls[1].0, meeting)
        XCTAssertEqual(calls[1].1, .brief)
        XCTAssertEqual(openedSettingsPages, [.meetings])
    }

    @MainActor
    func testExecutiveSummaryStartsCollapsedTogglesPersistsOnReloadAndExpandsForSearchMatch() async throws {
        let root = try makeTemporaryDirectory()
        let first = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 10, 0))
        try first.saveDisplayTitle("Release sync")
        try first.write("""
        # Release sync

        ## Executive summary
        - Move release date to **16 December** for full export testing.
        - Defer slow sync fix to 2.5.

        ## Decisions
        - Keep old export format for one release.
        """, to: .summary)

        let second = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 11, 0))
        try second.saveDisplayTitle("Older sync")
        try second.write("""
        # Older sync

        ## Summary
        Legacy summary without an explicit executive section.

        ## Decisions
        - Ship Friday.
        """, to: .summary)

        let services = MeetingViewerServices(
            meetingsFolder: { root },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { _ in 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { _ in nil },
            leftNotes: { _ in }
        )

        let detail = MeetingViewerDetailController(services: services)
        detail.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 650)
        detail.view.layoutSubtreeIfNeeded()

        await detail.show(first, pane: .transcript)?.value
        detail.view.layoutSubtreeIfNeeded()

        let exec = detail.executiveSummaryView
        XCTAssertFalse(exec.isHidden)
        XCTAssertFalse(exec.isExpanded)
        XCTAssertEqual(exec.previewString, "Move release date to 16 December for full export testing.  ·  Defer slow sync fix to 2.5.")
        XCTAssertFalse(detail.summaryTextView.string.contains("Defer slow sync fix"))
        XCTAssertTrue(detail.summaryTextView.string.contains("Keep old export format"))

        let collapsedHeight = exec.frame.height
        XCTAssertEqual(exec.trackedHoverRect, exec.bounds)
        exec.headerButton.performClick(nil)
        XCTAssertTrue(exec.isExpanded)
        XCTAssertGreaterThanOrEqual(exec.frame.height, collapsedHeight)
        XCTAssertEqual(exec.trackedHoverRect, exec.headerButton.frame)
        XCTAssertLessThan(exec.trackedHoverRect.height, exec.bounds.height)

        // Reloading the same meeting after summary.md changes exercises applySummaryContent and keeps expanded state.
        try first.write("""
        # Release sync

        ## Executive summary
        - Move release date to **16 December** for full export testing.
        - Defer slow sync fix to 2.5.

        ## Decisions
        - Keep old export format for one release.
        - Publish migration notes on Friday.
        """, to: .summary)
        await detail.reload()?.value
        XCTAssertTrue(exec.isExpanded)
        XCTAssertTrue(detail.summaryTextView.string.contains("Publish migration notes on Friday."))

        // Switching to an older meeting falls back to ## Summary and resets to collapsed.
        await detail.show(second, pane: .transcript)?.value
        XCTAssertFalse(exec.isHidden)
        XCTAssertFalse(exec.isExpanded)
        XCTAssertEqual(exec.previewString, "Legacy summary without an explicit executive section.")
        XCTAssertFalse(detail.summaryTextView.string.contains("Legacy summary"))
        XCTAssertTrue(detail.summaryTextView.string.contains("Ship Friday."))

        // Searching a term that lives only inside the collapsed executive summary auto-expands and highlights it.
        let snippet = MeetingSearchSnippet(source: .summary, text: "Defer slow sync fix to 2.5.", matchTerm: "Defer")
        await detail.show(first, pane: .transcript, highlight: snippet)?.value
        XCTAssertTrue(exec.isExpanded)
        XCTAssertEqual(detail.highlightedSource, .summary)
        XCTAssertNotNil(detail.highlightedRange)

        // When a term appears in both the executive summary and the body, a body snippet highlights the body
        // without forcing the collapsed executive summary open.
        await detail.show(second, pane: .transcript)?.value
        let bodySnippet = MeetingSearchSnippet(source: .summary, text: "…Keep old export format…", matchTerm: "export")
        await detail.show(first, pane: .transcript, highlight: bodySnippet)?.value
        XCTAssertFalse(exec.isExpanded)
        XCTAssertEqual(detail.highlightedSource, .summary)
        let bodyRange = try XCTUnwrap(detail.highlightedRange)
        XCTAssertEqual((detail.summaryTextView.string as NSString).substring(with: bodyRange), "export")
    }

    @MainActor
    func testSummaryFindClientSpansTitleExecutiveSummaryAndBodyAndExpandsOnMatch() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 12, 0))
        try meeting.saveDisplayTitle("Roadmap review")
        try meeting.write("""
        # Roadmap review

        ## Executive summary
        - Defer slow sync fix to 2.5.

        ## Decisions
        - Keep legacy export format.
        """, to: .summary)

        let services = MeetingViewerServices(
            meetingsFolder: { root },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { _ in 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { _ in nil },
            leftNotes: { _ in }
        )

        let detail = MeetingViewerDetailController(services: services)
        detail.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 650)
        detail.view.layoutSubtreeIfNeeded()
        await detail.show(meeting, pane: .transcript)?.value
        detail.view.layoutSubtreeIfNeeded()

        let index = detail.summaryFindIndex
        XCTAssertEqual(index.segments.map(\.section), [.title, .executiveSummary, .body])
        XCTAssertEqual(detail.summaryFindClient.stringLength(), index.totalLength)

        // Selecting a match inside the collapsed executive summary auto-expands it and highlights the range.
        let execSegment = try XCTUnwrap(index.segments.first { $0.section == .executiveSummary })
        let localDefer = (execSegment.text as NSString).range(of: "Defer")
        let globalDefer = try XCTUnwrap(index.globalRange(for: .executiveSummary, localRange: localDefer))
        XCTAssertFalse(detail.executiveSummaryView.isExpanded)
        detail.summaryFindClient.selectedRanges = [NSValue(range: globalDefer)]
        XCTAssertTrue(detail.executiveSummaryView.isExpanded)
        XCTAssertEqual(detail.executiveSummaryView.expandedTextView.selectedRange(), localDefer)
        XCTAssertEqual(detail.summaryFindClient.firstSelectedRange, globalDefer)

        // Stepping to a match in the body clears the executive summary selection and selects in the body.
        let bodySegment = try XCTUnwrap(index.segments.first { $0.section == .body })
        let localExport = (bodySegment.text as NSString).range(of: "export")
        let globalExport = try XCTUnwrap(index.globalRange(for: .body, localRange: localExport))
        detail.summaryFindClient.selectedRanges = [NSValue(range: globalExport)]
        XCTAssertEqual(detail.executiveSummaryView.expandedTextView.selectedRange().length, 0)
        XCTAssertEqual(detail.summaryTextView.selectedRange(), localExport)
        XCTAssertEqual(detail.summaryFindClient.firstSelectedRange, globalExport)
    }
}
