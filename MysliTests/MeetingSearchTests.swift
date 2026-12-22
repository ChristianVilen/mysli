import AppKit
import os
import XCTest
@testable import Mysli

final class MeetingSearchTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Helsinki")!
        return calendar
    }()
    private let locale = Locale(identifier: "en_GB")

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private var now: Date { date(2026, 12, 8, 15, 0) }

    private func meeting(_ name: String) -> MeetingFolder {
        MeetingFolder(url: URL(fileURLWithPath: "/Meetings").appendingPathComponent(name, isDirectory: true))
    }

    // MARK: Ranking & Sources

    func testTitleAndDateMatchesRankAboveNewerBodyMatches() {
        let newestBody = MeetingLibraryRow(meeting: meeting("2026-12-08_11-00"), title: "Weekly Sync",
                                           start: date(2026, 12, 8, 11, 0), state: .done)
        let olderTitle = MeetingLibraryRow(meeting: meeting("2026-12-07_09-00"), title: "Budget Review",
                                           start: date(2026, 12, 7, 9, 0), state: .done)
        let oldestBody = MeetingLibraryRow(meeting: meeting("2026-12-05_14-00"), title: "Retro",
                                           start: date(2026, 12, 5, 14, 0), state: .done)
        let cache = MeetingSearchCache(root: URL(fileURLWithPath: "/Meetings"), documents: [
            newestBody.meeting: MeetingSearchDocument(summary: "We finalized the budget for Q1.", notes: nil, transcript: nil),
            oldestBody.meeting: MeetingSearchDocument(summary: nil, notes: nil, transcript: "Me: Check the budget numbers."),
        ])

        let results = MeetingSearch.search([newestBody, olderTitle, oldestBody], by: "budget",
                                           cache: cache, now: now, calendar: calendar, locale: locale)

        XCTAssertEqual(results.map(\.row.meeting), [olderTitle.meeting, newestBody.meeting, oldestBody.meeting])
        XCTAssertNil(results[0].bodyMatch)
        XCTAssertEqual(results[1].bodyMatch?.source, .summary)
        XCTAssertEqual(results[2].bodyMatch?.source, .transcript)
    }

    func testBodySourcePriorityPrefersSummaryThenNotesThenTranscript() {
        let allThree = MeetingLibraryRow(meeting: meeting("2026-12-08_10-00"), title: "Alpha",
                                         start: date(2026, 12, 8, 10, 0), state: .done)
        let notesAndTranscript = MeetingLibraryRow(meeting: meeting("2026-12-07_10-00"), title: "Beta",
                                                   start: date(2026, 12, 7, 10, 0), state: .done)
        let transcriptOnly = MeetingLibraryRow(meeting: meeting("2026-12-06_10-00"), title: "Gamma",
                                               start: date(2026, 12, 6, 10, 0), state: .done)
        let cache = MeetingSearchCache(root: URL(fileURLWithPath: "/Meetings"), documents: [
            allThree.meeting: MeetingSearchDocument(summary: "Shipped aurora.", notes: "Check aurora.", transcript: "Them: aurora."),
            notesAndTranscript.meeting: MeetingSearchDocument(summary: "Unrelated.", notes: "Check aurora.", transcript: "Them: aurora."),
            transcriptOnly.meeting: MeetingSearchDocument(summary: "Unrelated.", notes: nil, transcript: "Them: aurora."),
        ])

        let results = MeetingSearch.search([allThree, notesAndTranscript, transcriptOnly], by: "aurora",
                                           cache: cache, now: now, calendar: calendar, locale: locale)

        XCTAssertEqual(results.map(\.bodyMatch?.source), [.summary, .notes, .transcript])
    }

    func testMultiWordSearchMatchesAcrossTitleAndBodyAndIgnoresCaseAndAccents() {
        let row = MeetingLibraryRow(meeting: meeting("2026-12-08_10-00"), title: "Café Sync",
                                    start: date(2026, 12, 8, 10, 0), state: .done)
        let cache = MeetingSearchCache(root: URL(fileURLWithPath: "/Meetings"), documents: [
            row.meeting: MeetingSearchDocument(summary: nil, notes: "Follow up with Jörg on deployment", transcript: nil),
        ])

        let results = MeetingSearch.search([row], by: "cafe jorg",
                                           cache: cache, now: now, calendar: calendar, locale: locale)

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].bodyMatch?.source, .notes)
        XCTAssertEqual(results[0].bodyMatch?.matchTerm, "jorg")
    }

    // MARK: Document Extraction & Snippets

    func testSearchableNotesSkipsV3MetadataAndScreenshots() {
        let attachment = UUID().uuidString + ".png"
        let raw = MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(12), text: "Follow up on billing", attachments: [attachment]),
        ])
        let extracted = MeetingSearchDocument.searchableNotes(raw)

        XCTAssertEqual(extracted, "Follow up on billing")
        XCTAssertFalse(extracted?.contains("notes v3") ?? true)
        XCTAssertFalse(extracted?.contains(attachment) ?? true)
    }

    func testSearchableSummaryStripsInlineMarkdownAndTranscriptIncludesSpeaker() {
        let summary = MeetingSearchDocument.searchableSummary("# Title\n\n## Actions\n- [ ] **Mira:** Send [spec](https://example.com) soon")
        XCTAssertEqual(summary, "Title\nActions\nMira: Send spec soon")

        let transcript = MeetingSearchDocument.searchableTranscript(
            "# Meeting\nDuration: 05:00\n\n**[00:00:10] Maikki (Teams):** Let's ship Friday.\n"
        )
        XCTAssertEqual(transcript, "Maikki (Teams): Let's ship Friday.")
    }

    func testSnippetTruncatesLongTextWithEllipsesAndKeepsShortTextWhole() {
        let short = "We agreed to ship Friday."
        let shortRange = short.range(of: "ship")!
        XCTAssertEqual(MeetingSearch.snippet(in: short, around: shortRange), short)

        let long = String(repeating: "intro word ", count: 15) + "needle target" + String(repeating: " trailing word", count: 15)
        let longRange = long.range(of: "needle target")!
        let excerpt = MeetingSearch.snippet(in: long, around: longRange, maxLength: 80, leadingContext: 25)
        XCTAssertTrue(excerpt.hasPrefix("…"))
        XCTAssertTrue(excerpt.hasSuffix("…"))
        XCTAssertTrue(excerpt.contains("needle target"))
        XCTAssertLessThanOrEqual(excerpt.count, 90)
    }

    func testBuildingSearchCacheWritesNoFilesToDisk() throws {
        let root = try makeTemporaryDirectory()
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 10, 30))
        try meeting.write("# Summary\nDecision on telemetry.", to: .summary)
        try meeting.write(MeetingNoteDocument.render([MeetingNoteEntry(time: .afterRecording, text: "Check latency")]), to: .notes)
        try meeting.write("**[00:00:05] Me:** Mentioned caching.", to: .transcript)

        let beforeRoot = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        let beforeMeeting = try FileManager.default.contentsOfDirectory(atPath: meeting.url.path).sorted()

        let cache = MeetingSearchCache.build(root: root, meetings: [meeting])

        let afterRoot = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        let afterMeeting = try FileManager.default.contentsOfDirectory(atPath: meeting.url.path).sorted()
        XCTAssertEqual(beforeRoot, afterRoot)
        XCTAssertEqual(beforeMeeting, afterMeeting)
        XCTAssertEqual(cache.documents[meeting]?.summary, "Summary\nDecision on telemetry.")
        XCTAssertEqual(cache.documents[meeting]?.notes, "Check latency")
        XCTAssertEqual(cache.documents[meeting]?.transcript, "Me: Mentioned caching.")
    }

    // MARK: Viewer Wiring

    @MainActor
    func testClickingBodyMatchesSwitchesPaneAndHighlightsAndInvalidatesOnRefreshAndFolderChange() async throws {
        let root1 = try makeTemporaryDirectory()
        let root2 = try makeTemporaryDirectory()

        let m1 = try MeetingFolder.create(in: root1, startingAt: localDate(2026, 12, 8, 11, 0))
        try m1.saveDisplayTitle("Standup")
        try m1.write("# Standup\nDiscussed launch checklist.", to: .summary)
        try m1.write("**[00:00:10] Them:** Remember the migration script.", to: .transcript)

        let m2 = try MeetingFolder.create(in: root1, startingAt: localDate(2026, 12, 8, 10, 0))
        try m2.saveDisplayTitle("Design Sync")
        try m2.write("# Design Sync\nReviewed icons.", to: .summary)
        try m2.write(MeetingNoteDocument.render([MeetingNoteEntry(time: .afterRecording, text: "Ask team about darkmode contrast")]), to: .notes)

        let mOther = try MeetingFolder.create(in: root2, startingAt: localDate(2026, 12, 8, 9, 0))
        try mOther.saveDisplayTitle("Other Folder")
        try mOther.write("# Other Folder\nCompletely separate quantum topic.", to: .summary)

        var currentRoot = root1
        var openSessions: [MeetingFolder: MeetingTypedNotesSession] = [:]
        let services = MeetingViewerServices(
            meetingsFolder: { currentRoot },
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
            notesView: { meeting in
                let session = try openSessions[meeting] ?? MeetingTypedNotesSession(meeting: meeting)
                openSessions[meeting] = session
                return MeetingTypedNotesView(session: session, requestUpdate: {})
            },
            leftNotes: { openSessions.removeValue(forKey: $0) }
        )

        let split = MeetingViewerSplitController(services: services, now: { self.now })
        _ = split.view
        await split.reload().value
        await split.searchCacheTask?.value

        // Search matches Notes body in m2; selecting it switches right pane to .notes and highlights.
        await split.sidebar.finishSearch(for: "darkmode")
        XCTAssertEqual(split.sidebar.visibleResults.count, 1)
        XCTAssertEqual(split.sidebar.visibleResults[0].row.meeting, m2)
        XCTAssertEqual(split.sidebar.visibleResults[0].bodyMatch?.source, .notes)

        split.sidebar.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        await split.detail.loadTask?.value
        XCTAssertEqual(split.detail.meeting, m2)
        XCTAssertEqual(split.detail.pane, .notes)
        XCTAssertEqual(split.detail.highlightedSource, .notes)
        XCTAssertNotNil(split.detail.highlightedRange)

        // Search matches Transcript body in m1; selecting it switches right pane back to .transcript and highlights.
        await split.sidebar.finishSearch(for: "migration")
        XCTAssertEqual(split.sidebar.visibleResults.count, 1)
        XCTAssertEqual(split.sidebar.visibleResults[0].row.meeting, m1)
        XCTAssertEqual(split.sidebar.visibleResults[0].bodyMatch?.source, .transcript)

        split.sidebar.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        await split.detail.loadTask?.value
        XCTAssertEqual(split.detail.meeting, m1)
        XCTAssertEqual(split.detail.pane, .transcript)
        XCTAssertEqual(split.detail.highlightedSource, .transcript)
        XCTAssertNotNil(split.detail.highlightedRange)

        // Refresh invalidates and rebuilds the cache after a file edit on disk.
        try m1.write("# Standup\nDiscussed launch checklist and nebula rollout.", to: .summary)
        await split.reload().value
        await split.searchCacheTask?.value
        await split.sidebar.finishSearch(for: "nebula")
        XCTAssertEqual(split.sidebar.visibleResults.map(\.row.meeting), [m1])
        XCTAssertEqual(split.sidebar.visibleResults[0].bodyMatch?.source, .summary)

        // Changing meetings folder invalidates the old cache and indexes only the new folder.
        currentRoot = root2
        await split.reload().value
        await split.searchCacheTask?.value
        await split.sidebar.finishSearch(for: "nebula")
        XCTAssertTrue(split.sidebar.visibleResults.isEmpty)
        await split.sidebar.finishSearch(for: "quantum")
        XCTAssertEqual(split.sidebar.visibleResults.map(\.row.meeting), [mOther])

        // Closing the viewer clears the in-memory cache.
        split.leave()
        await split.sidebar.finishSearch(for: "quantum")
        XCTAssertTrue(split.sidebar.visibleResults.isEmpty)
    }

    @MainActor
    func testRecordingMeetingBodyIsExcludedFromSearchCache() async throws {
        let root = try makeTemporaryDirectory()
        let recording = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 12, 0))
        try recording.saveDisplayTitle("Live Call")
        FileManager.default.createFile(atPath: recording.audioURL(.microphone).path, contents: Data())
        try recording.write(MeetingNoteDocument.render([MeetingNoteEntry(time: .recording(5), text: "secret live note")]), to: .notes)

        let services = MeetingViewerServices(
            meetingsFolder: { root },
            recordingMeeting: { recording },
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

        let split = MeetingViewerSplitController(services: services, now: { self.now })
        _ = split.view
        await split.reload().value
        await split.searchCacheTask?.value

        await split.sidebar.finishSearch(for: "secret")
        XCTAssertTrue(split.sidebar.visibleResults.isEmpty)
        await split.sidebar.finishSearch(for: "Live Call")
        XCTAssertEqual(split.sidebar.visibleResults.map(\.row.meeting), [recording])
    }

    // MARK: Off the main actor

    @MainActor
    func testAnOldSearchNeverReplacesANewerOne() async throws {
        let searches = HeldSearches()
        let sidebar = MeetingViewerSidebarController(now: { self.now }, search: searches.run)
        let first = MeetingLibraryRow(meeting: meeting("2026-12-08_11-00"), title: "First", start: nil, state: .done)
        let second = MeetingLibraryRow(meeting: meeting("2026-12-08_12-00"), title: "Second", start: nil, state: .done)
        sidebar.show(rows: [first, second], selected: nil)

        sidebar.filter(by: "first")
        let old = try XCTUnwrap(sidebar.searchTask)
        await searches.waitForStart(of: "first")
        sidebar.filter(by: "second")
        let new = try XCTUnwrap(sidebar.searchTask)
        await searches.waitForStart(of: "second")

        searches.finish("second", with: [second])
        await new.value
        searches.finish("first", with: [first])
        await old.value

        XCTAssertEqual(sidebar.visibleRows, [second])
    }

    @MainActor
    func testClearingTheTextDropsTheSearchAndShowsEveryRowAtOnce() async throws {
        let searches = HeldSearches()
        let sidebar = MeetingViewerSidebarController(now: { self.now }, search: searches.run)
        let row = MeetingLibraryRow(meeting: meeting("2026-12-08_11-00"), title: "First", start: nil, state: .done)
        sidebar.show(rows: [row], selected: nil)
        sidebar.filter(by: "nothing")
        let search = try XCTUnwrap(sidebar.searchTask)
        await searches.waitForStart(of: "nothing")

        sidebar.filter(by: "")
        XCTAssertEqual(sidebar.visibleRows, [row])
        searches.finish("nothing", with: [])
        await search.value

        XCTAssertEqual(sidebar.visibleRows, [row])
    }

    @MainActor
    func testNoMatchIsCertainOnlyAfterTheMeetingTextIsRead() async throws {
        let sidebar = MeetingViewerSidebarController(now: { self.now })
        let row = MeetingLibraryRow(meeting: meeting("2026-12-08_11-00"), title: "First", start: nil, state: .done)
        sidebar.setReadingText(true)
        sidebar.show(rows: [row], selected: nil)
        XCTAssertEqual(sidebar.note, .none)

        await sidebar.finishSearch(for: "budget")
        XCTAssertEqual(sidebar.note, .readingText)

        sidebar.setReadingText(false)
        XCTAssertEqual(sidebar.note, .noMatches)
    }
}

extension MeetingViewerSidebarController {
    func finishSearch(for text: String) async {
        filter(by: text)
        await searchTask?.value
    }
}

/// Searches that end only when the test says so, in the order that the test wants.
private final class HeldSearches: Sendable {
    private struct State {
        var held: [String: CheckedContinuation<[MeetingLibraryResult], Never>] = [:]
        var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    @Sendable func run(_ query: MeetingSearch.Query) async -> [MeetingLibraryResult] {
        await withCheckedContinuation { continuation in
            let waiting = state.withLock { state in
                state.held[query.text] = continuation
                return state.waiting.removeValue(forKey: query.text)
            }
            waiting?.resume()
        }
    }

    func waitForStart(of text: String) async {
        await withCheckedContinuation { continuation in
            let started = state.withLock { state in
                if state.held[text] != nil { return true }
                state.waiting[text] = continuation
                return false
            }
            if started { continuation.resume() }
        }
    }

    func finish(_ text: String, with rows: [MeetingLibraryRow]) {
        let continuation = state.withLock { $0.held.removeValue(forKey: text) }
        continuation?.resume(returning: rows.map { MeetingLibraryResult(row: $0, bodyMatch: nil) })
    }
}
