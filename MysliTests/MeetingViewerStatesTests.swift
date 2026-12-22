import AppKit
import XCTest
@testable import Mysli

/// What the meeting viewer shows when there is no finished summary to read, and what it does when a
/// job or a save goes wrong.
@MainActor
final class MeetingViewerStatesTests: XCTestCase {
    private let now = localDate(2026, 12, 11, 15, 0)

    private func makeServices(root: URL,
                              recording: @escaping () -> MeetingFolder? = { nil },
                              jobStatus: @escaping (MeetingFolder) -> MeetingJobStatus? = { _ in nil },
                              canRecord: @escaping () -> Bool = { true },
                              startRecording: @escaping () -> Void = {},
                              showMeetingControls: @escaping () -> Void = {},
                              actionItemsEnabled: Bool = false) -> MeetingViewerServices {
        MeetingViewerServices(
            meetingsFolder: { root },
            recordingMeeting: recording,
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
            jobStatus: jobStatus,
            canRecord: canRecord,
            startRecording: startRecording,
            showMeetingControls: showMeetingControls,
            openURL: { _ in },
            showInFinder: { _ in },
            copy: { _ in },
            actionItemsEnabled: { actionItemsEnabled }
        )
    }

    private func makeMeeting(in root: URL, summary: String? = "# Sync\nDone.") throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 10, 14, 0))
        if let summary { try meeting.write(summary, to: .summary) }
        return meeting
    }

    // MARK: Pages without a meeting

    func testAFolderThatCannotBeReadIsNotAnEmptyLibrary() async throws {
        let root = try makeUnreadableDirectory()
        var openedPages: [SettingsPage] = []
        let split = MeetingViewerSplitController(services: makeServices(root: root), now: { self.now })
        split.onOpenSettings = { openedPages.append($0) }
        _ = split.view

        await split.reload().value

        XCTAssertEqual(split.sidebar.note, .unreadableFolder)
        XCTAssertEqual(split.detail.messageButtons.count, 2, "try again, and change the folder")
        split.detail.messageButtons.last?.performClick(nil)
        XCTAssertEqual(openedPages, [.meetings])
    }

    func testTheEmptyPageStartsARecordingOnlyWhileMeetingsIsOn() async throws {
        let root = try makeTemporaryDirectory()
        var canRecord = true
        var starts = 0
        var openedPages: [SettingsPage] = []
        let split = MeetingViewerSplitController(
            services: makeServices(root: root, canRecord: { canRecord }, startRecording: { starts += 1 }), now: { self.now })
        split.onOpenSettings = { openedPages.append($0) }
        _ = split.view

        await split.reload().value
        XCTAssertEqual(split.detail.messageButtons.count, 1)
        split.detail.messageButtons.first?.performClick(nil)
        XCTAssertEqual(starts, 1)

        canRecord = false
        await split.reload().value
        split.detail.messageButtons.first?.performClick(nil)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(openedPages, [.meetings])
    }

    func testTheRecordingPageShowsTheMeetingControls() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try makeMeeting(in: root, summary: nil)
        var shown = 0
        let detail = MeetingViewerDetailController(
            services: makeServices(root: root, recording: { meeting }, showMeetingControls: { shown += 1 }))
        defer { detail.leave() }

        await detail.show(meeting, pane: .transcript)?.value

        XCTAssertEqual(detail.messageButtons.count, 1)
        detail.messageButtons.first?.performClick(nil)
        XCTAssertEqual(shown, 1)
    }

    // MARK: Jobs

    func testTheOpenMeetingShowsItsJobUntilTheJobIsDone() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try makeMeeting(in: root)
        var status: MeetingJobStatus? = .running("Updating summary")
        let detail = MeetingViewerDetailController(services: makeServices(root: root, jobStatus: { _ in status }))
        defer { detail.leave() }

        await detail.show(meeting, pane: .transcript)?.value
        XCTAssertEqual(detail.jobStatusBar.status, .running("Updating summary"))
        XCTAssertFalse(detail.jobStatusBar.isHidden)
        detail.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 648)
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertLessThan(detail.jobStatusBar.frame.height, 60, "the summary keeps the space")

        status = .failed("The summary could not be updated.")
        await detail.reload()?.value
        XCTAssertEqual(detail.jobStatusBar.status, .failed("The summary could not be updated."))

        status = nil
        await detail.reload()?.value
        XCTAssertTrue(detail.jobStatusBar.isHidden)
    }

    func testAFirstJobThatFailedWithoutAFileShowsTheFailureAndNoProgress() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try makeMeeting(in: root, summary: nil)
        try meeting.write("# Sync", to: .transcript)
        var status: MeetingJobStatus? = .running("Summarizing")
        let detail = MeetingViewerDetailController(services: makeServices(root: root, jobStatus: { _ in status }))
        defer { detail.leave() }

        await detail.show(meeting, pane: .transcript)?.value
        XCTAssertFalse(detail.processingCard.isHidden)
        XCTAssertTrue(detail.jobStatusBar.isHidden, "the progress card already shows this job")

        status = .failed("The disk is full.")
        await detail.reload()?.value
        XCTAssertTrue(detail.processingCard.isHidden)
        XCTAssertFalse(detail.jobStatusBar.isHidden)
    }

    func testAFailedMeetingKeepsTheToolOutputBehindTheDetailsButton() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try makeMeeting(in: root, summary: nil)
        try meeting.write("# Sync", to: .transcript)
        try meeting.write(MeetingProcessor.failureText(step: .summarize, message: "claude exited with status 1: boom", at: now),
                          to: .failure)
        let detail = MeetingViewerDetailController(services: makeServices(root: root))
        defer { detail.leave() }

        await detail.show(meeting, pane: .transcript)?.value

        XCTAssertFalse(detail.summaryTextView.string.isEmpty)
        XCTAssertFalse(detail.summaryTextView.string.contains("boom"))
        XCTAssertFalse(detail.failureDetailsButton.isHidden)
        XCTAssertTrue(detail.failureDetailsTextView.isHidden)

        detail.failureDetailsButton.performClick(nil)
        XCTAssertFalse(detail.failureDetailsTextView.isHidden)
        XCTAssertTrue(detail.failureDetailsTextView.string.contains("claude exited with status 1: boom"))

        await detail.reload()?.value
        XCTAssertFalse(detail.failureDetailsTextView.isHidden, "a refresh keeps the details open")
    }

    // MARK: Action items

    func testTickingAnActionItemRedrawsTheOpenSummary() async throws {
        let root = try makeTemporaryDirectory()
        _ = try makeMeeting(in: root, summary: "# Sync\n\n## Action items\n- [ ] Jon: Benchmark query latency.")
        let split = MeetingViewerSplitController(services: makeServices(root: root, actionItemsEnabled: true), now: { self.now })
        _ = split.view
        await split.reload().value
        await split.actionItemsTask?.value
        let before = split.detail.summaryTextView.attributedString().copy() as? NSAttributedString
        let item = try XCTUnwrap(split.sidebar.actionItemsView.visibleGroups.first?.items.first)

        split.sidebar.actionItemsView.onToggleItem?(item, true)
        await split.detail.loadTask?.value

        XCTAssertNotEqual(split.detail.summaryTextView.attributedString(), before)
        split.leave()
    }

    func testATickThatCannotBeSavedGoesBackAndTellsTheUser() async throws {
        let root = try makeTemporaryDirectory()
        let meeting = try makeMeeting(in: root, summary: "# Sync\n\n## Action items\n- [ ] Jon: Benchmark query latency.")
        var problems = 0
        let split = MeetingViewerSplitController(services: makeServices(root: root, actionItemsEnabled: true), now: { self.now },
                                                 presentProblem: { _, _, _ in problems += 1 })
        split.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        await split.reload().value
        await split.actionItemsTask?.value
        split.sidebar.selectMode(.actionItems)
        split.view.layoutSubtreeIfNeeded()
        // A folder with the name of the state file makes each save fail.
        try FileManager.default.createDirectory(at: meeting.url.appendingPathComponent(MeetingActionItemStateStore.fileName),
                                                withIntermediateDirectories: false)
        let table = split.sidebar.actionItemsView.tableView
        let checkbox = try XCTUnwrap(checkbox(in: table, row: 1))

        checkbox.performClick(nil)

        XCTAssertEqual(try XCTUnwrap(self.checkbox(in: table, row: 1)).state, .off)
        XCTAssertEqual(problems, 1)
        split.leave()
    }

    private func checkbox(in table: NSTableView, row: Int) -> NSButton? {
        table.view(atColumn: 0, row: row, makeIfNecessary: true)?.subviews.compactMap { $0 as? NSButton }.first
    }

    // MARK: Header

    func testANarrowHeaderNeverCutsTheDate() {
        let header = MeetingDetailHeaderBar()
        header.actions = MeetingDetailHeaderActions(onRetry: {}, onCheckWords: {}, onSendToKB: {}, onCopySummary: {},
                                                    moreMenu: NSMenu())
        header.onToggleList = {}
        header.update(MeetingDetailHeaderState(metadataText: "Tue 8 Dec 2026 at 10:30 · 42 min",
                                               filedInNames: ["A knowledge base with a long name"], canRetry: true,
                                               wordsToCheck: 3, canSendToKB: true, canCopySummary: true, hasMeeting: true),
                      isCompactLayout: true, isShowingMeeting: true, isInspectorVisible: true, isListVisible: true)

        for width: CGFloat in [300, 500, 900] {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 200))
            header.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(header)
            NSLayoutConstraint.activate([
                header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                header.topAnchor.constraint(equalTo: container.topAnchor),
            ])
            container.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(header.metadataLabel.frame.width, header.metadataLabel.intrinsicContentSize.width - 1,
                                        "width \(width)")
            header.removeFromSuperview()
        }
    }
}

extension XCTestCase {
    /// A folder that exists, but that nobody may list.
    func makeUnreadableDirectory() throws -> URL {
        let url = try makeTemporaryDirectory().appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
        return url
    }
}
