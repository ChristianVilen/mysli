import AppKit
import os
import XCTest
@testable import Mysli

final class MeetingActionItemsTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mysli-action-items-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        super.tearDown()
    }

    func testParseExtractsOwnersInlineMarkdownAndDistinctDuplicateKeys() throws {
        let start = localDate(2026, 12, 10, 10, 0)
        let meeting = try MeetingFolder.create(in: root, startingAt: start)
        let markdown = """
        # Release sync

        ## Summary
        Short summary.

        ## Action items
        - [ ] **Maikki:** Send `checklist.md` to [the team](https://example.com/team).
        - [x] Me: Book the release review.
        - [ ] Follow up with legal on export terms.
        - [ ] Me: Book the release review.
        """

        let items = MeetingActionItems.parse(markdown: markdown, meeting: meeting, meetingTitle: "Release sync",
                                             meetingStart: start)
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(items[0].owner, "Maikki")
        XCTAssertEqual(items[0].task, "Send checklist.md to the team.")
        XCTAssertFalse(items[0].summaryDone)
        XCTAssertFalse(items[0].isDone)

        XCTAssertEqual(items[1].owner, "Me")
        XCTAssertEqual(items[1].task, "Book the release review.")
        XCTAssertTrue(items[1].summaryDone)
        XCTAssertTrue(items[1].isDone)

        XCTAssertNil(items[2].owner)
        XCTAssertEqual(items[2].task, "Follow up with legal on export terms.")

        XCTAssertEqual(items[3].owner, "Me")
        XCTAssertEqual(items[3].task, "Book the release review.")
        XCTAssertNotEqual(items[1].key, items[3].key)
    }

    func testCompletionOverridesPreserveStageSurviveUpdateSummaryAndCleanUpWhenReset() throws {
        let start = localDate(2026, 12, 10, 11, 0)
        let meeting = try MeetingFolder.create(in: root, startingAt: start)
        let originalSummary = """
        # Weekly sync

        ## Action items
        - [ ] **Maikki:** Send the release checklist.
        - [x] Jon: Update the docs.
        """
        try meeting.write(originalSummary, to: .summary)
        XCTAssertEqual(meeting.stage(), .done)

        let parsed = MeetingActionItems.parse(markdown: originalSummary, meeting: meeting,
                                              meetingTitle: "Weekly sync", meetingStart: start)
        let maikkiItem = try XCTUnwrap(parsed.first { $0.owner == "Maikki" })

        try MeetingActionItemStateStore.setDone(true, for: maikkiItem)
        XCTAssertEqual(meeting.stage(), .done)
        XCTAssertEqual(try meeting.read(.summary), originalSummary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: MeetingActionItemStateStore.fileURL(for: meeting).path))

        // Simulate Update Summary rewriting summary.md with reordered items and plain owner formatting.
        let rewrittenSummary = """
        # Weekly sync

        ## Action items
        - [x] Jon: Update the docs.
        - [ ] Maikki: Send the release checklist.
        """
        try meeting.write(rewrittenSummary, to: .summary)

        let overrides = MeetingActionItemStateStore.readOverrides(for: meeting)
        let reparsed = MeetingActionItems.parse(markdown: rewrittenSummary, meeting: meeting,
                                                meetingTitle: "Weekly sync", meetingStart: start, overrides: overrides)
        let maikkiAfterUpdate = try XCTUnwrap(reparsed.first { $0.owner == "Maikki" })
        XCTAssertFalse(maikkiAfterUpdate.summaryDone)
        XCTAssertTrue(maikkiAfterUpdate.isDone)

        // Toggling back to match summary.md removes the override file cleanly.
        try MeetingActionItemStateStore.setDone(false, for: maikkiAfterUpdate)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingActionItemStateStore.fileURL(for: meeting).path))

        // Corrupt state file is ignored safely without throwing or writing.
        try Data("{not json".utf8).write(to: MeetingActionItemStateStore.fileURL(for: meeting))
        XCTAssertEqual(MeetingActionItemStateStore.readOverrides(for: meeting), [:])

        // Sidecar file alone never creates a MeetingStage.
        let empty = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 12, 0))
        try Data(#"{"version":1,"completed":{}}"#.utf8).write(to: MeetingActionItemStateStore.fileURL(for: empty))
        XCTAssertNil(empty.stage())
    }

    func testOpenItemsCarriesCheckboxesAndOpenStatusLinesWithoutSidebarDoubleCounting() throws {
        let start = localDate(2026, 12, 10, 11, 0)
        let meeting = try MeetingFolder.create(in: root, startingAt: start)
        let summary = """
        # Weekly sync

        ## Previous action items
        - Mira: Send the roadmap — Done ("I sent the roadmap yesterday")
        - Jon: Confirm launch date — Still open
        - Unclear: Book the room — Not mentioned

        ## Action items
        - [ ] **Mira:** Send the checklist.
        - [ ] Jon: Book the room.
        - [x] Alex: Update docs.
        - [x] Sam: Share notes.
        - [ ] Review launch metrics.
        """
        try meeting.write(summary, to: .summary)

        let parsed = MeetingActionItems.parse(markdown: summary, meeting: meeting,
                                              meetingTitle: "Weekly sync", meetingStart: start)
        XCTAssertEqual(parsed.count, 5, "Status bullets under Previous action items must not count as action items")

        let jonItem = try XCTUnwrap(parsed.first { $0.owner == "Jon" })
        let samItem = try XCTUnwrap(parsed.first { $0.owner == "Sam" })
        try MeetingActionItemStateStore.setDone(true, for: jonItem)
        try MeetingActionItemStateStore.setDone(false, for: samItem)

        XCTAssertEqual(MeetingActionItems.openItems(in: meeting), [
            CarriedOverActionItem(owner: "Mira", task: "Send the checklist."),
            CarriedOverActionItem(owner: "Sam", task: "Share notes."),
            CarriedOverActionItem(owner: nil, task: "Review launch metrics."),
            CarriedOverActionItem(owner: "Jon", task: "Confirm launch date"),
            CarriedOverActionItem(owner: "Unclear", task: "Book the room"),
        ])

        let withNul = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 12, 5))
        try Data("- [ ] Mira: Send\0deck.\n".utf8).write(to: withNul.url(for: .summary))
        XCTAssertEqual(MeetingActionItems.openItems(in: withNul), [])

        let oversized = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 12, 6))
        try Data(("- [ ] Mira: " + String(repeating: "x", count: MeetingActionItems.maximumSummaryBytes)).utf8)
            .write(to: oversized.url(for: .summary))
        XCTAssertEqual(MeetingActionItems.openItems(in: oversized), [])
    }

    func testOpenItemsDropsBadlyFormedStatusLinesAndDeduplicatesAgainstCheckboxes() throws {
        let start = localDate(2026, 12, 10, 11, 0)
        let meeting = try MeetingFolder.create(in: root, startingAt: start)
        let summary = """
        # Weekly sync

        ## Previous action items
        - Anna: Send the offer — Still open
        - Jon: Book the room — Still open
        - Mira: Ship release — Done ("we shipped it")
        - Mira: Archive logs — Done
        - Badly formed line with no separator
        - Anna: Wrong separator - Still open
        - Anna: Extra commentary — Still open (waiting on legal)
        - Anna: Unknown status — In progress
        1. Anna: Numbered item — Still open
          - Anna: Nested bullet — Still open
        - Review budget — Not mentioned
        - Review budget — Not mentioned

        ## Action items
        - [ ] **Anna:** Send the offer
        - [ ] Jon: Book the room

        ## Key points
        - Anna: Outside section — Still open
        """
        try meeting.write(summary, to: .summary)

        let parsed = MeetingActionItems.parse(markdown: summary, meeting: meeting,
                                              meetingTitle: "Weekly sync", meetingStart: start)
        let jonItem = try XCTUnwrap(parsed.first { $0.owner == "Jon" })
        try MeetingActionItemStateStore.setDone(true, for: jonItem)

        XCTAssertEqual(MeetingActionItems.openItems(in: meeting), [
            CarriedOverActionItem(owner: "Anna", task: "Send the offer"),
            CarriedOverActionItem(owner: nil, task: "Review budget"),
        ])
    }

    func testFilterByTimeframeOwnerStatusQueryAndOwnerOrder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = localDate(2026, 12, 11, 12, 0)

        let recent = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 9, 10, 0))
        let mid = try MeetingFolder.create(in: root, startingAt: localDate(2026, 11, 20, 10, 0))
        let old = try MeetingFolder.create(in: root, startingAt: localDate(2026, 8, 1, 10, 0))
        let undated = MeetingFolder(url: root.appendingPathComponent("ad-hoc-notes", isDirectory: true))

        let groups = [
            MeetingActionItemGroup(
                meeting: recent, title: "Sprint review", start: localDate(2026, 12, 9, 10, 0),
                items: MeetingActionItems.parse(
                    markdown: "- [ ] Maikki: Prepare demo\n- [x] Me: Send release note\n- [ ] Unclear: Check metrics",
                    meeting: recent, meetingTitle: "Sprint review", meetingStart: localDate(2026, 12, 9, 10, 0)
                )
            ),
            MeetingActionItemGroup(
                meeting: mid, title: "Planning", start: localDate(2026, 11, 20, 10, 0),
                items: MeetingActionItems.parse(
                    markdown: "- [ ] Jon: Finalize budget\n- [ ] Book team offsite",
                    meeting: mid, meetingTitle: "Planning", meetingStart: localDate(2026, 11, 20, 10, 0)
                )
            ),
            MeetingActionItemGroup(
                meeting: old, title: "Summer retro", start: localDate(2026, 8, 1, 10, 0),
                items: MeetingActionItems.parse(
                    markdown: "- [ ] Alex: Archive old branch",
                    meeting: old, meetingTitle: "Summer retro", meetingStart: localDate(2026, 8, 1, 10, 0)
                )
            ),
            MeetingActionItemGroup(
                meeting: undated, title: "ad-hoc-notes", start: nil,
                items: MeetingActionItems.parse(
                    markdown: "- [ ] Me: Clean up scratchpad",
                    meeting: undated, meetingTitle: "ad-hoc-notes", meetingStart: nil
                )
            ),
        ]

        let owners = MeetingActionItems.owners(in: groups)
        XCTAssertEqual(owners.named, ["Me", "Alex", "Jon", "Maikki", "Unclear"])
        XCTAssertTrue(owners.hasUnassigned)

        // Default 30-day window includes recent + mid, excludes old and undated.
        let last30 = MeetingActionItems.filter(groups, by: MeetingActionItemFilter(timeframe: .last30Days),
                                               now: now, calendar: calendar)
        XCTAssertEqual(last30.map(\.meeting), [recent, mid])

        // 7-day window keeps only recent.
        let last7 = MeetingActionItems.filter(groups, by: MeetingActionItemFilter(timeframe: .last7Days),
                                              now: now, calendar: calendar)
        XCTAssertEqual(last7.map(\.meeting), [recent])

        // All time includes old and undated.
        let allTime = MeetingActionItems.filter(groups, by: MeetingActionItemFilter(timeframe: .allTime),
                                                now: now, calendar: calendar)
        XCTAssertEqual(allTime.map(\.meeting), [recent, mid, old, undated])

        // Owner + status + query filtering.
        let openMaikki = MeetingActionItems.filter(
            groups,
            by: MeetingActionItemFilter(timeframe: .allTime, owner: .owner("maikki"), status: .open, query: "demo"),
            now: now, calendar: calendar
        )
        XCTAssertEqual(openMaikki.flatMap(\.items).map(\.task), ["Prepare demo"])

        let doneItems = MeetingActionItems.filter(
            groups,
            by: MeetingActionItemFilter(timeframe: .allTime, status: .done),
            now: now, calendar: calendar
        )
        XCTAssertEqual(doneItems.flatMap(\.items).map(\.task), ["Send release note"])

        let unassigned = MeetingActionItems.filter(
            groups,
            by: MeetingActionItemFilter(timeframe: .allTime, owner: .unassigned),
            now: now, calendar: calendar
        )
        XCTAssertEqual(unassigned.flatMap(\.items).map(\.task), ["Book team offsite"])
    }

    @MainActor
    func testViewerSidebarActionItemsGatingJumpAndToggle() async throws {
        let now = localDate(2026, 12, 11, 15, 0)
        let newer = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 11, 10, 0))
        try newer.saveDisplayTitle("Design review")
        try newer.write("""
        # Design review

        ## Action items
        - [ ] Maikki: Share updated mockups.
        """, to: .summary)

        let older = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 14, 0))
        try older.saveDisplayTitle("Backend sync")
        try older.write("""
        # Backend sync

        ## Action items
        - [ ] Jon: Benchmark query latency.
        """, to: .summary)

        var enabled = false
        let services = MeetingViewerServices(
            meetingsFolder: { self.root },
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
            leftNotes: { _ in },
            openURL: { _ in },
            showInFinder: { _ in },
            copy: { _ in },
            actionItemsEnabled: { enabled }
        )

        let split = MeetingViewerSplitController(services: services, now: { now })
        split.loadViewIfNeeded()
        split.sidebar.loadViewIfNeeded()

        // Off by default: segmented control hidden, no action items task started.
        await split.reload().value
        XCTAssertTrue(split.sidebar.modeControl.isHidden)
        XCTAssertNil(split.actionItemsTask)
        split.sidebar.selectMode(.actionItems)
        XCTAssertEqual(split.sidebar.mode, .meetings)

        // Enable experimental toggle and reload: mode control appears and items load newest-first.
        enabled = true
        await split.reload().value
        await split.actionItemsTask?.value
        XCTAssertFalse(split.sidebar.modeControl.isHidden)
        XCTAssertEqual(split.sidebar.actionItemsView.groups.map(\.meeting), [newer, older])

        // Switch to Action Items mode and jump to an item from the older meeting.
        split.sidebar.selectMode(.actionItems)
        XCTAssertEqual(split.sidebar.mode, .actionItems)
        let jonItem = try XCTUnwrap(split.sidebar.actionItemsView.visibleGroups.last?.items.first)
        split.sidebar.actionItemsView.onSelectItem?(jonItem)
        await split.detail.loadTask?.value
        XCTAssertEqual(split.detail.meeting, older)
        XCTAssertEqual(split.sidebar.mode, .actionItems)
        XCTAssertEqual(split.detail.highlightedSource, .summary)

        // Toggle completion and verify persistence + in-memory update.
        split.sidebar.actionItemsView.onToggleItem?(jonItem, true)
        XCTAssertTrue(try XCTUnwrap(split.sidebar.actionItemsView.visibleGroups.last?.items.first?.isDone))
        XCTAssertEqual(MeetingActionItemStateStore.readOverrides(for: older)[jonItem.key], true)

        // Turning the experimental toggle off hides Action Items and returns to Meetings mode.
        enabled = false
        await split.reload().value
        XCTAssertTrue(split.sidebar.modeControl.isHidden)
        XCTAssertEqual(split.sidebar.mode, .meetings)
        XCTAssertTrue(split.sidebar.actionItemsView.groups.isEmpty)
        split.leave()
    }

    func testApplyingOverridesUpdatesMatchingSummaryActionBlocksOnly() throws {
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 14, 0))
        let markdown = """
        # Review

        ## Action items
        - [ ] **Maikki:** Send notes.
        - [ ] **Maikki:** Send notes.
        - [x] Jon: Ship build.
        """
        let items = MeetingActionItems.parse(markdown: markdown, meeting: meeting, meetingTitle: "Review", meetingStart: nil)
        XCTAssertEqual(items.count, 3)

        let page = SummaryPage(markdown: markdown)
        let overrides = [items[1].key: true, items[2].key: false]
        let updated = MeetingActionItems.applyingOverrides(overrides, to: page.blocks)
        let actions = updated.compactMap { block -> Bool? in
            if case .action(let done, _, _) = block { return done }
            return nil
        }
        XCTAssertEqual(actions, [false, true, false])
    }

    /// Ticks `task` of Anna in a summary that also has `others`, then writes a new summary with `new`.
    private func doneTasks(after task: String, others: [String] = [], new: [String], owner: String = "Anna",
                           newOwner: String = "Anna") throws -> [String] {
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 11, 9, 0))
        func items(_ tasks: [String], _ owner: String) throws -> [MeetingActionItem] {
            let markdown = "## Action items\n" + tasks.map { "- [ ] \(owner): \($0)" }.joined(separator: "\n")
            try meeting.write(markdown, to: .summary)
            return MeetingActionItems.parse(markdown: markdown, meeting: meeting, meetingTitle: "", meetingStart: nil,
                                            overrides: MeetingActionItemStateStore.readOverrides(for: meeting))
        }
        try MeetingActionItemStateStore.setDone(true, for: items([task] + others, owner)[0])
        return try items(new, newOwner).filter(\.isDone).map(\.task)
    }

    func testATickFollowsATaskThatTheNewSummaryWordsWithMoreOrFewerWords() throws {
        for (old, new) in [("Send the release deck to Mira.", "Send the updated release deck to Mira"),
                           ("Send the updated release deck to Mira", "Send release deck to Mira."),
                           ("Update the export docs", "Updating export docs")] {
            XCTAssertEqual(try doneTasks(after: old, new: ["Book the room for Friday", new]), [MeetingActionItems.parse(
                markdown: "- [ ] Anna: \(new)", meeting: MeetingFolder(url: root), meetingTitle: "", meetingStart: nil)[0].task])
        }
    }

    func testATickNeverMovesToADifferentTask() throws {
        let cases: [(old: String, others: [String], new: [String])] = [
            ("Send the release deck to Mira", [], ["Send the release deck to Jon"]),
            ("Send the Q3 release report", [], ["Send the Q4 release report"]),
            ("Send the release report", [], ["Send the release report 2"]),
            ("Ship the release on Friday", [], ["Do not ship the release on Friday"]),
            ("Send the deck", [], ["Send the deck to Mira"]),
            ("Send the release deck to Mira", [], ["Send the release deck to Mira and book the big room for the demo"]),
            // Two new tasks fit, so neither is sure.
            ("Send the release deck to Mira", [], ["Send the final release deck to Mira", "Send the short release deck to Mira"]),
            // The user saw this one and did not tick it.
            ("Send the release deck to Mira", ["Send the final release deck to Mira"], ["Send the final release deck to Mira"]),
        ]
        for value in cases {
            XCTAssertEqual(try doneTasks(after: value.old, others: value.others, new: value.new), [], value.old + " / \(value.new)")
        }
        XCTAssertEqual(try doneTasks(after: "Send the release deck to Mira", new: ["Send the final release deck to Mira"], newOwner: "Jon"), [])
    }

    func testAMovedTickCanBeRemovedAndSurvivesTheNextTick() throws {
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 11, 10, 0))
        func items(_ tasks: [String]) throws -> [MeetingActionItem] {
            let markdown = tasks.map { "- [ ] Anna: \($0)" }.joined(separator: "\n")
            try meeting.write(markdown, to: .summary)
            return MeetingActionItems.parse(markdown: markdown, meeting: meeting, meetingTitle: "", meetingStart: nil,
                                            overrides: MeetingActionItemStateStore.readOverrides(for: meeting))
        }
        let reworded = ["Send the final release deck to Mira", "Book the big room"]
        try MeetingActionItemStateStore.setDone(true, for: items(["Send the release deck to Mira"])[0])

        try MeetingActionItemStateStore.setDone(true, for: items(reworded)[1])
        XCTAssertEqual(try items(reworded).map(\.isDone), [true, true])

        for index in reworded.indices { try MeetingActionItemStateStore.setDone(false, for: items(reworded)[index]) }
        XCTAssertEqual(try items(reworded).map(\.isDone), [false, false])
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingActionItemStateStore.fileURL(for: meeting).path))
    }

    func testMissingActionItemStateFileReturnsEmptyWithoutLoggingError() throws {
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 15, 0))
        let logged = OSAllocatedUnfairLock(initialState: [LogLine]())
        let log = Log(category: "meeting", output: LogOutput(unified: { line in logged.withLock { $0.append(line) } }))

        XCTAssertEqual(MeetingActionItemStateStore.readOverrides(for: meeting, log: log), [:])
        XCTAssertTrue(logged.withLock(\.isEmpty))
    }
}
