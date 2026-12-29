import AppKit
import XCTest
@testable import Mysli

final class WorkspaceWindowTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceWindowTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    @MainActor
    private func makeServices(
        meetingsFolder: (() -> URL)? = nil,
        hasJob: @escaping (MeetingFolder) -> Bool = { _ in false },
        wordsToCheck: @escaping (MeetingFolder) -> Int = { _ in 0 },
        knownWords: @escaping () -> KnownWordsList = { .empty },
        checkWords: @escaping (MeetingFolder) -> Void = { _ in },
        canRetry: @escaping (MeetingFolder) -> Bool = { _ in false },
        retry: @escaping (MeetingFolder) -> Void = { _ in },
        notesView: @escaping (MeetingFolder) throws -> MeetingTypedNotesView? = { _ in nil },
        leftNotes: @escaping (MeetingFolder) -> Void = { _ in },
        copy: @escaping (String) -> Void = { _ in },
        askKnowledgeBases: @escaping () -> [KnowledgeBaseProfile] = { [] },
        enabledKnowledgeBases: @escaping () -> [KnowledgeBaseProfile] = { [] },
        defaultKnowledgeBase: @escaping () -> KnowledgeBaseProfile? = { nil },
        asker: any MeetingAsking = InertMeetingAsker(),
        knowledgeBaseStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = { KnowledgeBaseStoreFactory.makeStore(for: $0) }
    ) -> MeetingViewerServices {
        let folderProvider: () -> URL = meetingsFolder ?? { [unowned self] in self.tempDir! }
        return MeetingViewerServices(
            meetingsFolder: folderProvider,
            recordingMeeting: { nil },
            hasJob: hasJob,
            wordsToCheck: wordsToCheck,
            knownWords: knownWords,
            checkWords: checkWords,
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: canRetry,
            retry: retry,
            notesView: notesView,
            leftNotes: leftNotes,
            openURL: { _ in },
            showInFinder: { _ in },
            copy: copy,
            summaryEngines: { [.cli(.claude)] },
            askKnowledgeBases: askKnowledgeBases,
            enabledKnowledgeBases: enabledKnowledgeBases,
            defaultKnowledgeBase: defaultKnowledgeBase,
            asker: asker,
            knowledgeBaseStore: knowledgeBaseStore
        )
    }

    @MainActor
    private func makeNotesServices() -> MeetingViewerServices {
        var openSession: MeetingTypedNotesSession?
        return makeServices(
            notesView: { folder in
                let session = try openSession ?? MeetingTypedNotesSession(meeting: folder)
                openSession = session
                return MeetingTypedNotesView(session: session, requestUpdate: {})
            },
            leftNotes: { _ in openSession = nil }
        )
    }

    private func makeMeeting(title: String, at date: Date, summary: String = "## Summary\nDone.") throws -> MeetingFolder {
        let folder = try MeetingFolder.create(in: tempDir, startingAt: date)
        try folder.saveDisplayTitle(title)
        try folder.write(SummaryDocument.markdown(title: title, body: summary), to: .summary)
        try folder.write("# \(title)\nDuration: 00:15:00\n\n**[00:00:05] Me:** Hello.\n", to: .transcript)
        return folder
    }

    @MainActor
    private func makePrepSheet(
        onDismiss: @escaping (NSWindow) -> Void
    ) -> MeetingPrepSheetController {
        let start = localDate(2026, 12, 20, 14, 0)
        let occurrence = CalendarOccurrence(
            id: .init(calendar: "work", item: "sync", originalOccurrence: start),
            title: "Sync",
            start: start,
            end: start.addingTimeInterval(1800),
            videoLink: false,
            seriesID: nil
        )
        return MeetingPrepSheetController(
            occurrence: occurrence,
            now: start,
            isAutoRecordEnabled: false,
            initialNotes: "",
            summaryTool: .claude,
            summaryEngines: { [.cli(.claude)] },
            loadContext: { .empty },
            briefGenerator: InertMeetingPrepBriefGenerator(),
            saveDebounce: .zero,
            onSetAutoRecord: { _ in },
            onSaveNotes: { _ in },
            openURL: { _ in },
            onOpenMeeting: { _ in },
            onDismiss: onDismiss
        )
    }

    @MainActor
    private func makeSettingsController(
        defaultsSuite: String = "WorkspaceWindowTests.\(UUID().uuidString)",
        onboarding: Onboarding? = nil,
        present: @escaping @MainActor (NSWindow) -> Void = { _ in },
        activation: OrdinaryWindowActivation? = nil,
        isWindowVisible: @escaping (NSWindow) -> Bool = { _ in false }
    ) -> (controller: SettingsWindowController, settings: Settings, cleanup: () -> Void) {
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.removePersistentDomain(forName: defaultsSuite)
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let controller = SettingsWindowController(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            onboarding: onboarding,
            permissionActions: .inert,
            meetingLanguages: FixedMeetingLanguages(),
            openURL: { _ in },
            repeatingCheck: { _ in {} },
            chooseFolder: { _, _, completion in completion(nil) },
            chooseContext: { _, _, completion in completion(nil) },
            present: present,
            activation: activation ?? .fake(),
            isWindowVisible: isWindowVisible
        )
        return (controller, settings, { defaults.removePersistentDomain(forName: defaultsSuite) })
    }

    @MainActor
    func testOpeningHomeDoesNotConstructMeetingsSplitAndWritesZeroPreferences() throws {
        var folderReadCount = 0
        let controller = WorkspaceWindowController(
            services: makeServices(meetingsFolder: {
                folderReadCount += 1
                return self.tempDir
            }),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.frameAutosaveName.isEmpty)
        XCTAssertFalse(window.isRestorable)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertNil(controller.meetingsSplit)
        XCTAssertNil(controller.askController)

        controller.show(.home)
        XCTAssertEqual(controller.selectedTab, .home)
        XCTAssertNil(controller.meetingsSplit, "opening Home must not instantiate MeetingViewerSplitController")
        XCTAssertEqual(folderReadCount, 0, "opening Home must not scan the meetings folder via the meeting viewer")
    }

    @MainActor
    func testSwitchingTabsUpdatesTopBarStabilityAndTitles() throws {
        let meeting = try makeMeeting(title: "Quarterly Sync", at: localDate(2026, 12, 18, 10, 30))
        let controller = WorkspaceWindowController(
            services: makeServices(wordsToCheck: { _ in 2 }),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.toolbar === controller.workspaceToolbar)
        XCTAssertFalse(controller.workspaceToolbar.autosavesConfiguration, "toolbar must never write preferences")
        XCTAssertEqual(controller.sidebarController.settingsButton.keyEquivalent, "")

        controller.show(.home)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.title, Bundle.main.appName)
        XCTAssertEqual(window.subtitle, "")
        XCTAssertFalse(controller.isAppSidebarCollapsed)

        let beforeTabSwitch = window.frame
        controller.showMeeting(meeting)
        window.contentView?.layoutSubtreeIfNeeded()
        let split = try XCTUnwrap(controller.meetingsSplit)
        let detail = split.detail
        XCTAssertEqual(window.frame, beforeTabSwitch)
        XCTAssertEqual(controller.selectedTab, .meetings)
        XCTAssertEqual(controller.sidebarController.selectedItem, .meetings)
        XCTAssertFalse(controller.isAppSidebarCollapsed)
        XCTAssertFalse(detail.headerBar.isHidden)
        XCTAssertFalse(detail.listToggleButton.isHidden)
        XCTAssertFalse(detail.metadataLabel.stringValue.isEmpty)
        XCTAssertTrue(detail.retryButton.isHidden)
        XCTAssertTrue(detail.sendToKBButton.isHidden)
        XCTAssertFalse(detail.copySummaryButton.isHidden)
        XCTAssertFalse(detail.moreButton.isHidden)
        XCTAssertTrue(detail.headerMoreMenu === controller.moreMenu)
        for button: NSButton in [detail.listToggleButton, detail.retryButton, detail.checkWordsButton,
                                 detail.sendToKBButton, detail.copySummaryButton, detail.moreButton,
                                 detail.inspectorToggleButton] {
            XCTAssertEqual(button.keyEquivalent, "", "header buttons must never own window-local key equivalents")
            XCTAssertFalse(button.accessibilityLabel()?.isEmpty ?? true)
            XCTAssertFalse(button.toolTip?.isEmpty ?? true)
        }
        XCTAssertEqual(window.title, "Quarterly Sync")
        XCTAssertFalse(window.subtitle.isEmpty)

        controller.sidebarController.selectItem(.ask)
        XCTAssertEqual(window.frame, beforeTabSwitch)
        XCTAssertEqual(controller.selectedTab, .ask)
        XCTAssertEqual(controller.sidebarController.selectedItem, .ask)
        XCTAssertEqual(window.title, "Ask")
        XCTAssertEqual(window.subtitle, "")
        XCTAssertNotNil(controller.askView)

        controller.sidebarController.settingsButton.performClick(nil)
        XCTAssertEqual(window.frame, beforeTabSwitch)
        XCTAssertEqual(controller.selectedTab, .settings)
        XCTAssertEqual(controller.previousWorkspaceTab, .ask)
        XCTAssertTrue(window.toolbar === controller.workspaceToolbar)
        XCTAssertEqual(window.title, "Settings")
        XCTAssertEqual(window.subtitle, "")
    }

    @MainActor
    func testSwitchingTabsNeverResizesWindowAcrossCompactDefaultAndWideSizes() throws {
        let hosted = makeSettingsController()
        defer {
            hosted.controller.close()
            hosted.cleanup()
        }
        let controller = WorkspaceWindowController(
            services: makeServices(wordsToCheck: { _ in 2 }),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        controller.attachSettings(hosted.controller)
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }
        let window = try XCTUnwrap(controller.window)

        let sizes = [
            ("default", WorkspaceWindowController.defaultContentSize),
            ("wide", NSSize(width: 1600, height: 1000)),
            ("compact", NSSize(width: 640, height: 460))
        ]
        for (label, size) in sizes {
            window.setContentSize(size)
            let expectedFrame = window.frame

            for tab: WorkspaceTab in [.meetings, .ask, .settings, .home] {
                controller.selectTab(tab)
                if label == "compact" {
                    window.contentView?.layoutSubtreeIfNeeded()
                }
                XCTAssertEqual(window.frame, expectedFrame, "\(label) \(tab.title) changed frame")
            }
        }
    }

    @MainActor
    func testResizingWorkspaceWindowFluidlyAcrossScreenSizes() throws {
        let meeting = try makeMeeting(title: "Fluid Resize Sync", at: localDate(2026, 12, 18, 10, 30))
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }
        let window = try XCTUnwrap(controller.window)

        controller.selectTab(.meetings)
        controller.detail?.show(meeting, pane: .transcript)

        for target in [NSSize(width: 640, height: 460),
                       NSSize(width: 756, height: 900),
                       NSSize(width: 1060, height: 700),
                       NSSize(width: 1600, height: 1000)] {
            window.setContentSize(target)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, target, "Failed to resize cleanly to \(target)")
        }
    }

    @MainActor
    func testMeetingsDetailResponsiveCompactAndWideLayoutTransitions() async throws {
        let meeting = try makeMeeting(title: "Responsive Review", at: localDate(2026, 12, 18, 10, 30))
        try meeting.write(MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(5), text: "Follow up on compact mode"),
        ]), to: .notes)

        let detail = MeetingViewerDetailController(services: makeNotesServices(), scheduleHighlightClear: { _ in {} })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = detail
        window.setContentSize(NSSize(width: 1000, height: 650))
        defer {
            detail.leave()
            window.close()
        }

        await detail.show(meeting, pane: .transcript)?.value
        detail.view.layoutSubtreeIfNeeded()

        XCTAssertFalse(detail.isCompactLayout)
        XCTAssertTrue(detail.isInspectorVisible)
        XCTAssertFalse(detail.inspectorToggleButton.isHidden)
        let wideSummaryWidth = detail.summaryTextView.superview?.superview?.frame.width ?? 0

        detail.toggleInspector()
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(detail.isInspectorVisible)
        let expandedSummaryWidth = detail.summaryTextView.superview?.superview?.frame.width ?? 0
        XCTAssertGreaterThan(expandedSummaryWidth, wideSummaryWidth)

        detail.jumpToTranscript(at: 5)
        XCTAssertTrue(detail.isInspectorVisible)
        XCTAssertEqual(detail.pane, .transcript)
        XCTAssertEqual(detail.highlightedSource, .transcript)

        // Focus outside inspector in wide Transcript lands on compact Summary.
        window.makeFirstResponder(detail.summaryTextView)
        window.setContentSize(NSSize(width: 520, height: 650))
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(detail.isCompactLayout)
        XCTAssertTrue(detail.inspectorToggleButton.isHidden)
        XCTAssertEqual(detail.compactTab, .summary)
        XCTAssertEqual(detail.compactTabs.selectedSegment, MeetingViewerDetailController.CompactTab.summary.rawValue)

        detail.selectCompactTab(.notes)
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertNotNil(detail.embeddedNotesView)

        detail.selectCompactTab(.summary)
        detail.jumpToTranscript(at: 5)
        XCTAssertEqual(detail.compactTab, .transcript)
        XCTAssertEqual(detail.highlightedSource, .transcript)

        detail.show(meeting, pane: .notes)
        XCTAssertEqual(detail.compactTab, .notes)

        window.setContentSize(NSSize(width: 900, height: 650))
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(detail.isCompactLayout)
        XCTAssertFalse(detail.inspectorToggleButton.isHidden)
        XCTAssertEqual(detail.pane, .notes)
    }

    @MainActor
    func testCompactModeShowFindTargetsActivePane() throws {
        let meeting = try makeMeeting(title: "Compact Find", at: localDate(2026, 12, 18, 10, 30))
        try meeting.write(MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(5), text: "Notes needle"),
        ]), to: .notes)

        let detail = MeetingViewerDetailController(services: makeNotesServices(), scheduleHighlightClear: { _ in {} })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 650),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = detail
        window.setContentSize(NSSize(width: 520, height: 650))
        defer {
            detail.leave()
            window.close()
        }

        detail.show(meeting, pane: .transcript)
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(detail.isCompactLayout)

        detail.showFind()
        XCTAssertTrue(detail.isSummaryFindBarVisible)
        XCTAssertFalse(detail.isTranscriptFindBarVisible)

        detail.selectCompactTab(.transcript)
        XCTAssertFalse(detail.isSummaryFindBarVisible)
        detail.showFind()
        XCTAssertTrue(detail.isTranscriptFindBarVisible)

        detail.selectCompactTab(.notes)
        XCTAssertFalse(detail.isTranscriptFindBarVisible)
        detail.showFind()
        XCTAssertTrue(detail.isNotesFindBarVisible)
    }

    @MainActor
    func testMeetingDetailBreakpointBoundaryCollapsedPersistenceFirstResponderAndPreserveTab() throws {
        let first = try makeMeeting(title: "Alpha", at: localDate(2026, 12, 18, 10, 0))
        let second = try makeMeeting(title: "Beta", at: localDate(2026, 12, 19, 10, 0))
        try first.write(MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(5), text: "Alpha note"),
        ]), to: .notes)
        try second.write(MeetingNoteDocument.render([
            MeetingNoteEntry(time: .recording(5), text: "Beta note"),
        ]), to: .notes)

        let detail = MeetingViewerDetailController(services: makeNotesServices(), scheduleHighlightClear: { _ in {} })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 650),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = detail
        window.setContentSize(NSSize(width: 700, height: 650))
        defer {
            detail.leave()
            window.close()
        }

        detail.show(first, pane: .transcript)
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(detail.isCompactLayout, "700pt width must stay in wide mode")

        // Collapsed inspector persists across wide -> compact (.summary) -> wide.
        detail.toggleInspector()
        XCTAssertFalse(detail.isInspectorVisible)
        window.setContentSize(NSSize(width: 699, height: 650))
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(detail.isCompactLayout, "699pt width must enter compact mode")
        XCTAssertEqual(detail.compactTab, .summary)

        window.setContentSize(NSSize(width: 700, height: 650))
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(detail.isCompactLayout)
        XCTAssertFalse(detail.isInspectorVisible)

        // focusNotes() unhides collapsed inspector in wide mode, and narrowing while editing Notes preserves tab + first responder.
        detail.show(first, pane: .notes)
        detail.toggleInspector()
        XCTAssertFalse(detail.isInspectorVisible)
        detail.focusNotes()
        XCTAssertTrue(detail.isInspectorVisible)
        let notesEditor = try XCTUnwrap(detail.embeddedNotesView?.editor(for: try XCTUnwrap(detail.embeddedNotesView?.session.entries.first?.id)))
        window.makeFirstResponder(notesEditor)
        XCTAssertTrue(window.firstResponder === notesEditor)

        window.setContentSize(NSSize(width: 600, height: 650))
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(detail.isCompactLayout)
        XCTAssertEqual(detail.compactTab, .notes)
        XCTAssertTrue(window.firstResponder === notesEditor, "wide -> compact must keep typing focus in Notes")

        window.setContentSize(NSSize(width: 800, height: 650))
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(detail.isCompactLayout)
        XCTAssertEqual(detail.pane, .notes)
        XCTAssertTrue(window.firstResponder === notesEditor, "compact -> wide must keep typing focus in Notes")

        // focusNotes() switches compact Summary to Notes, preserveCompactTab keeps it, and a transcript match overrides it.
        window.setContentSize(NSSize(width: 600, height: 650))
        detail.selectCompactTab(.summary)
        detail.focusNotes()
        XCTAssertEqual(detail.compactTab, .notes)

        detail.show(second, pane: .notes, preserveCompactTab: true)
        XCTAssertEqual(detail.compactTab, .notes)

        let match = MeetingSearchSnippet(source: .transcript, text: "Hello.", matchTerm: "Hello")
        detail.show(first, pane: .transcript, highlight: match)
        XCTAssertEqual(detail.compactTab, .transcript)
        XCTAssertTrue(detail.isInspectorVisible)
    }

    @MainActor
    func testMeetingDetailFindDuringProcessingAndUnavailableNotes() async throws {
        let pending = try MeetingFolder.create(in: tempDir, startingAt: localDate(2026, 12, 18, 12, 0))
        FileManager.default.createFile(atPath: pending.audioURL(.microphone).path, contents: Data())

        let detail = MeetingViewerDetailController(services: makeServices(notesView: { _ in nil }),
                                                   scheduleHighlightClear: { _ in {} })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = detail
        window.setContentSize(NSSize(width: 900, height: 650))
        defer {
            detail.leave()
            window.close()
        }

        await detail.show(pending, pane: .transcript)?.value
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(detail.processingCard.isHidden)

        // While processing, summaryColumn is hidden so Cmd+F falls back to visible Transcript.
        XCTAssertTrue(detail.canShowFind)
        detail.showFind()
        XCTAssertTrue(detail.isTranscriptFindBarVisible)
        XCTAssertFalse(detail.isSummaryFindBarVisible)

        // With inspector collapsed during processing, no findable pane is visible.
        detail.toggleInspector()
        XCTAssertFalse(detail.canShowFind)

        // In compact mode, processing Summary and unavailable Notes (notesView == nil) disable Find.
        window.setContentSize(NSSize(width: 520, height: 650))
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(detail.compactTab, .summary)
        XCTAssertFalse(detail.canShowFind)

        detail.selectCompactTab(.transcript)
        XCTAssertTrue(detail.canShowFind)

        detail.selectCompactTab(.notes)
        XCTAssertNil(detail.embeddedNotesView)
        XCTAssertFalse(detail.canShowFind)
    }

    @MainActor
    func testCompactModeShowsUpdateNotesBarOnSummaryAndTranscript() async throws {
        let needsUpdate = try makeMeeting(title: "Needs Update", at: localDate(2026, 12, 19, 12, 0))
        try needsUpdate.write("# Needs Update\n\n**[00:00:05] Me:** Kubrnetes.\n", to: .transcript)
        try needsUpdate.write(#"{"questions": [{"heard": "Kubrnetes", "kind": "term", "quote": "Kubrnetes."}]}"#,
                              to: .questions)
        let known = KnownWordsList(markdown: "- Kubrnetes → **Kubernetes** ✓\n")
        let detail = MeetingViewerDetailController(services: makeServices(knownWords: { known }),
                                                   scheduleHighlightClear: { _ in {} })
        detail.view.frame = NSRect(x: 0, y: 0, width: 520, height: 650)
        defer { detail.leave() }

        await detail.show(needsUpdate, pane: .transcript)?.value
        detail.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(detail.isCompactLayout)
        XCTAssertEqual(detail.compactTab, .summary)
        XCTAssertTrue(detail.isUpdateNotesBarVisible)

        detail.selectCompactTab(.transcript)
        XCTAssertTrue(detail.isUpdateNotesBarVisible)
    }

    @MainActor
    func testMeetingDetailHeaderEmptyStateActionsAndDisplayOptions() throws {
        let meeting = try makeMeeting(title: "Header Wiring", at: localDate(2026, 12, 18, 10, 30))
        let detail = MeetingViewerDetailController(services: makeServices(), scheduleHighlightClear: { _ in {} })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = detail
        window.setContentSize(NSSize(width: 900, height: 650))
        defer {
            detail.leave()
            window.close()
        }

        var fired: [String] = []
        let menu = NSMenu()
        detail.configureHeader(actions: MeetingDetailHeaderActions(
            onRetry: { fired.append("retry") },
            onCheckWords: { fired.append("checkWords") },
            onSendToKB: { fired.append("sendToKB") },
            onCopySummary: { fired.append("copySummary") },
            moreMenu: menu
        ))

        // Empty state hides Copy Summary and Inspector toggle while keeping More available.
        detail.updateHeader(MeetingDetailHeaderState())
        XCTAssertTrue(detail.copySummaryButton.isHidden)
        XCTAssertTrue(detail.inspectorToggleButton.isHidden)
        XCTAssertFalse(detail.moreButton.isHidden)

        detail.show(meeting, pane: .transcript)
        detail.updateHeader(MeetingDetailHeaderState(
            metadataText: "Fri 18 Dec 2026, 10:30 · 15 min",
            filedInNames: ["Team Docs"],
            canRetry: true,
            wordsToCheck: 3,
            canSendToKB: true,
            canCopySummary: true,
            hasMeeting: true
        ))
        XCTAssertFalse(detail.copySummaryButton.isHidden)
        XCTAssertFalse(detail.inspectorToggleButton.isHidden)

        detail.retryButton.performClick(nil)
        detail.checkWordsButton.performClick(nil)
        detail.sendToKBButton.performClick(nil)
        detail.copySummaryButton.performClick(nil)
        XCTAssertEqual(fired, ["retry", "checkWords", "sendToKB", "copySummary"])

        let wasVisible = detail.isInspectorVisible
        detail.inspectorToggleButton.performClick(nil)
        XCTAssertEqual(detail.isInspectorVisible, !wasVisible)

        // Display options propagate to filedPill, header buttons, and executiveSummaryView.
        let highContrast = SettingsDisplayOptions(reduceTransparency: true, increaseContrast: true)
        detail.applyDisplayOptions(highContrast)
        detail.filedPill.updateLayer()
        detail.checkWordsButton.updateLayer()
        detail.copySummaryButton.updateLayer()
        detail.executiveSummaryView.updateLayer()
        XCTAssertGreaterThan(detail.filedPill.layer?.borderWidth ?? 0, 0.5)
        XCTAssertGreaterThan(detail.checkWordsButton.layer?.borderWidth ?? 0, 0.75)
        XCTAssertGreaterThan(detail.copySummaryButton.layer?.borderWidth ?? 0, 0)
        XCTAssertGreaterThan(detail.executiveSummaryView.layer?.borderWidth ?? 0, 0.5)

        let standard = SettingsDisplayOptions(reduceTransparency: false, increaseContrast: false)
        detail.applyDisplayOptions(standard)
        detail.filedPill.updateLayer()
        detail.checkWordsButton.updateLayer()
        detail.copySummaryButton.updateLayer()
        detail.executiveSummaryView.updateLayer()
        XCTAssertEqual(detail.filedPill.layer?.borderWidth, 0.5)
        XCTAssertEqual(detail.checkWordsButton.layer?.borderWidth, 0.75)
        XCTAssertEqual(detail.copySummaryButton.layer?.borderWidth, 0)
        XCTAssertEqual(detail.executiveSummaryView.layer?.borderWidth, 0.5)
    }

    @MainActor
    func testToggleSidebarValidationRoutingAndInitialFirstResponderAcrossTabs() throws {
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        let window = try XCTUnwrap(controller.window)
        let action = #selector(NSSplitViewController.toggleSidebar(_:))

        controller.show(.home)
        XCTAssertTrue(window.toolbar === controller.workspaceToolbar)
        XCTAssertFalse(controller.isAppSidebarCollapsed)
        XCTAssertTrue(window.initialFirstResponder === controller.homeView.controls.first)
        controller.toggleSidebar(nil)
        XCTAssertTrue(controller.isAppSidebarCollapsed)
        XCTAssertNil(controller.meetingsSplit)
        controller.toggleSidebar(nil)
        XCTAssertFalse(controller.isAppSidebarCollapsed)

        controller.selectTab(.meetings)
        let split = try XCTUnwrap(controller.meetingsSplit)
        let sidebarItem = try XCTUnwrap(split.splitViewItems.first)
        XCTAssertTrue(window.initialFirstResponder === split.sidebar.tableView)

        window.makeFirstResponder(split.sidebar.tableView)
        XCTAssertTrue(window.tryToPerform(action, with: nil))
        XCTAssertTrue(controller.isAppSidebarCollapsed, "window toggle collapses the outer app sidebar even when meetings list has focus")
        XCTAssertFalse(sidebarItem.isCollapsed, "outer toggle must not collapse nested meetings list")
        controller.toggleSidebar(nil)
        XCTAssertFalse(controller.isAppSidebarCollapsed)

        let initiallyCollapsed = sidebarItem.isCollapsed
        split.detail.listToggleButton.performClick(nil)
        XCTAssertEqual(sidebarItem.isCollapsed, !initiallyCollapsed, "meetings header list toggle collapses the meetings list")
        split.detail.listToggleButton.performClick(nil)
        XCTAssertEqual(sidebarItem.isCollapsed, initiallyCollapsed)

        controller.selectTab(.ask)
        let askView = try XCTUnwrap(controller.askView)
        XCTAssertTrue(window.initialFirstResponder === askView.questionField)
        controller.toggleSidebar(nil)
        XCTAssertTrue(controller.isAppSidebarCollapsed)
        controller.toggleSidebar(nil)
        XCTAssertFalse(controller.isAppSidebarCollapsed)
        XCTAssertEqual(sidebarItem.isCollapsed, initiallyCollapsed)
    }

    @MainActor
    func testHostedSettingsRoutesShowFindAndSidebarToggleInWorkspaceWindow() throws {
        var isVisible = false
        var presented: [NSWindow] = []
        let hosted = makeSettingsController(
            present: { presented.append($0) },
            isWindowVisible: { _ in isVisible }
        )
        defer {
            hosted.controller.close()
            hosted.cleanup()
        }
        let workspace = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { window in
                presented.append(window)
                isVisible = true
            },
            presentSheet: { _, _ in },
            isWindowVisible: { _ in isVisible }
        )
        workspace.attachSettings(hosted.controller)
        defer { workspace.close() }

        let findItem = try XCTUnwrap(StatusMenu(sections: []).applicationMenu().items
            .compactMap(\.submenu).flatMap(\.items).first { $0.keyEquivalent == "f" })

        hosted.controller.show(.ai)
        XCTAssertEqual(presented.count, 1)
        XCTAssertTrue(presented[0] === workspace.window, "hosted Settings must open WorkspaceWindow, never its standalone window")
        XCTAssertTrue(hosted.controller.activeWindow === workspace.window)
        XCTAssertEqual(workspace.selectedTab, .settings)
        XCTAssertEqual(hosted.controller.selectedPage, .ai)
        XCTAssertTrue(hosted.controller.isWindowShowingSettings)
        XCTAssertTrue(workspace.validateMenuItem(findItem))
        XCTAssertTrue(workspace.window?.toolbar === workspace.workspaceToolbar)
        XCTAssertTrue(workspace.window?.initialFirstResponder === hosted.controller.sidebar.tableView)

        let settingsSidebarItem = try XCTUnwrap(hosted.controller.settingsSidebarItem)
        let initiallyCollapsed = settingsSidebarItem.isCollapsed
        workspace.toggleSidebar(nil)
        XCTAssertEqual(settingsSidebarItem.isCollapsed, !initiallyCollapsed)
        workspace.toggleSidebar(nil)
        XCTAssertEqual(settingsSidebarItem.isCollapsed, initiallyCollapsed)

        workspace.showFind(findItem)
        XCTAssertTrue(workspace.window?.firstResponder === hosted.controller.sidebar.searchField.currentEditor()
                      || workspace.window?.firstResponder === hosted.controller.sidebar.searchField)

        XCTAssertFalse(hosted.controller.sidebar.backButton.isHidden)
        XCTAssertEqual(hosted.controller.sidebar.backButton.keyEquivalent, "")
        hosted.controller.sidebar.backButton.performClick(nil)
        XCTAssertEqual(workspace.selectedTab, .home, "Clicking Back in hosted Settings returns to previous workspace section")
        XCTAssertFalse(workspace.isAppSidebarCollapsed)
    }

    @MainActor
    func testHostedSettingsTracksPermissionsPollingAcrossTabsAndClose() throws {
        var isVisible = false
        let hosted = makeSettingsController(isWindowVisible: { _ in isVisible })
        defer {
            hosted.controller.close()
            hosted.cleanup()
        }
        let workspace = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in isVisible = true },
            presentSheet: { _, _ in },
            isWindowVisible: { _ in isVisible }
        )
        workspace.attachSettings(hosted.controller)
        defer { workspace.close() }

        var permissionPolling: [Bool] = []
        hosted.controller.onPermissionsVisibilityChanged = { permissionPolling.append($0) }

        hosted.controller.show(.permissions)
        XCTAssertEqual(permissionPolling, [true])

        workspace.selectTab(.home)
        XCTAssertEqual(permissionPolling, [true, false])

        workspace.selectTab(.settings)
        XCTAssertEqual(permissionPolling, [true, false, true])

        workspace.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: workspace.window))
        XCTAssertEqual(permissionPolling, [true, false, true, false])
    }

    @MainActor
    func testHostedOnboardingHidesTopBarAndTransitionsInPlaceToHomeWithoutBouncingActivation() throws {
        let suite = "WorkspaceWindowTests.Onboarding.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let onboarding = Onboarding(settings: settings, defaults: defaults, screenshotConflicts: { [] })
        var policies: [NSApplication.ActivationPolicy] = []
        let activation = OrdinaryWindowActivation.fake(setPolicy: { policies.append($0) }, activateApp: {})
        var presented: [NSWindow] = []
        var isVisible = false

        let settingsController = SettingsWindowController(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            onboarding: onboarding,
            permissionActions: .inert,
            meetingLanguages: FixedMeetingLanguages(),
            openURL: { _ in },
            repeatingCheck: { _ in {} },
            present: { presented.append($0) },
            activation: activation,
            isWindowVisible: { _ in isVisible }
        )
        let workspace = WorkspaceWindowController(
            services: makeServices(),
            activation: activation,
            present: { window in
                presented.append(window)
                isVisible = true
            },
            presentSheet: { _, _ in },
            isWindowVisible: { _ in isVisible }
        )
        workspace.attachSettings(settingsController)
        defer {
            workspace.close()
            settingsController.close()
        }

        let findItem = try XCTUnwrap(StatusMenu(sections: []).applicationMenu().items
            .compactMap(\.submenu).flatMap(\.items).first { $0.keyEquivalent == "f" })

        settingsController.show()
        XCTAssertEqual(presented.count, 1)
        XCTAssertTrue(presented[0] === workspace.window)
        XCTAssertEqual(workspace.selectedTab, .settings)
        XCTAssertNil(workspace.window?.toolbar, "Onboarding must hide the workspace toolbar")
        XCTAssertFalse(workspace.validateMenuItem(findItem))
        XCTAssertFalse(settingsController.isWindowShowingSettings)
        XCTAssertEqual(policies, [.regular])

        let onboardingView = try XCTUnwrap(settingsController.onboardingView)
        onboardingView.skipButton.performClick(nil)

        XCTAssertTrue(onboarding.isFinished)
        XCTAssertEqual(workspace.selectedTab, .home)
        XCTAssertTrue(workspace.window?.toolbar === workspace.workspaceToolbar, "Finishing onboarding must reveal the workspace toolbar")
        XCTAssertEqual(presented.count, 1, "Onboarding finish must transition in place without reopening")
        XCTAssertEqual(policies, [.regular], "Onboarding finish must not bounce activation policy")
    }

    @MainActor
    func testHomeMeetingClickAndAskCitationSwitchSameWindowToMeetings() throws {
        let first = try makeMeeting(title: "Alpha Review", at: localDate(2026, 12, 18, 9, 0))
        let second = try makeMeeting(title: "Beta Sync", at: localDate(2026, 12, 19, 14, 0))
        let answer = MeetingAskAnswer(
            markdown: "Shipped in Alpha [1].",
            sources: [MeetingAskSource(number: 1, meeting: first, title: "Alpha Review", start: localDate(2026, 12, 18, 9, 0))],
            usedFallback: false,
            checkedSummaryCount: 2
        )
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.askController?.reset()
            controller.meetingsSplit?.leave()
            controller.close()
        }
        let window = try XCTUnwrap(controller.window)

        controller.homeActions.onOpenMeeting = { [weak controller] folder in
            controller?.showMeeting(folder)
        }
        controller.renderHome(HomeSnapshot(
            now: localDate(2026, 12, 20, 12, 0),
            calendar: .current,
            calendarAccess: .full,
            upcomingMeetings: [],
            recentMeetings: [
                HomeRecentMeeting(folder: second, title: "Beta Sync", date: localDate(2026, 12, 19, 14, 0), status: .summarized)
            ]
        ))
        controller.show(.home)

        let recentButton = try XCTUnwrap(controller.homeView.controls.first { $0 is HomeRecentMeetingRowButton } as? NSButton)
        recentButton.performClick(nil)
        XCTAssertTrue(controller.window === window)
        XCTAssertEqual(controller.selectedTab, .meetings)
        XCTAssertEqual(controller.detail?.meeting, second)

        controller.selectTab(.ask)
        window.contentView?.layoutSubtreeIfNeeded()
        let askView = try XCTUnwrap(controller.askView)
        askView.showState(.answered(answer))
        XCTAssertEqual(askView.sourceButtons.count, 1)
        askView.sourceButtons[0].performClick(nil)
        XCTAssertEqual(controller.selectedTab, .ask, "Clicking a cited source opens the inline Source Reader without leaving Ask")
        XCTAssertEqual(askView.sourceInspector.readingSource?.meeting, first)
        askView.sourceInspector.openFullSourceButton.performClick(nil)
        XCTAssertTrue(controller.window === window)
        XCTAssertEqual(controller.selectedTab, .meetings)
        XCTAssertEqual(controller.detail?.meeting, first)
    }

    @MainActor
    func testRefreshMeetingsNeverOpensClosedWindowOrSwitchesAwayFromHomeOrAsk() throws {
        var visible = false
        var presentCount = 0
        var folderReads = 0
        let controller = WorkspaceWindowController(
            services: makeServices(meetingsFolder: {
                folderReads += 1
                return self.tempDir
            }),
            activation: .fake(),
            present: { _ in
                presentCount += 1
                visible = true
            },
            presentSheet: { _, _ in },
            isWindowVisible: { _ in visible }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        controller.refreshMeetings()
        XCTAssertEqual(presentCount, 0)
        XCTAssertNil(controller.meetingsSplit)

        controller.show(.home)
        XCTAssertEqual(presentCount, 1)
        controller.refreshMeetings()
        XCTAssertEqual(controller.selectedTab, .home)
        XCTAssertNil(controller.meetingsSplit)

        controller.selectTab(.ask)
        controller.refreshMeetings()
        XCTAssertEqual(controller.selectedTab, .ask)
        XCTAssertNil(controller.meetingsSplit)

        controller.showMeetingsLibrary()
        let readsBefore = folderReads
        controller.refreshMeetings()
        XCTAssertGreaterThan(folderReads, readsBefore)
    }

    @MainActor
    func testRefreshMeetingsCancelsInFlightAskOnFolderChangePreservesQuestionAndRefreshesKBScope() async throws {
        var currentFolder = tempDir!
        let otherFolder = tempDir.appendingPathComponent("other-meetings", isDirectory: true)
        var askKBs: [KnowledgeBaseProfile] = []
        let gate = BlockingWorkspaceAsker()
        let controller = WorkspaceWindowController(
            services: makeServices(
                meetingsFolder: { currentFolder },
                askKnowledgeBases: { askKBs },
                asker: gate
            ),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        controller.selectTab(.ask)
        let ask = try XCTUnwrap(controller.askController)
        XCTAssertFalse(ask.view.hasKnowledgeBases)

        let inFlight = ask.submit("What changed in Q4?")
        await gate.waitForStart()
        XCTAssertTrue(ask.view.isAsking)

        currentFolder = otherFolder
        askKBs = [KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: "/tmp/docs"), isEnabled: true, useForAsk: true)]
        controller.refreshMeetings()

        await gate.waitForCancellation()
        await inFlight?.value

        XCTAssertEqual(ask.view.state, .idle)
        XCTAssertEqual(ask.view.questionText, "What changed in Q4?")
        XCTAssertTrue(ask.view.hasKnowledgeBases)
    }

    // MARK: Move to Trash

    /// The list gets its rows from the test, because a wait for the real list costs this test host about 0.1 s.
    @MainActor
    func testOnlyAConfirmedMoveToTrashReachesTheServiceAndThenTheNextMeetingShows() throws {
        let next = try makeMeeting(title: "Alpha", at: localDate(2026, 12, 17, 9, 0))
        let shown = try makeMeeting(title: "Beta", at: localDate(2026, 12, 18, 9, 0))
        var questions: [String] = []
        var answer: (@MainActor (Bool) -> Void)?
        var refusal: MeetingTrashError? = .busy
        var moved: [MeetingFolder] = []
        var problems = 0
        var services = makeServices()
        services.canMoveToTrash = { _ in true }
        services.moveToTrash = { meeting throws(MeetingTrashError) in
            if let refusal { throw refusal }
            moved.append(meeting)
        }
        let controller = WorkspaceWindowController(
            services: services, activation: .fake(), present: { _ in },
            showTrashQuestion: { _, title, answered in
                questions.append(title)
                answer = answered
            },
            presentProblem: { _, _, _ in problems += 1 })
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }
        controller.showMeeting(shown)
        controller.meetingsSplit?.sidebar.show(rows: [shown, next].map {
            MeetingLibraryRow(meeting: $0, title: $0.title, start: nil, state: .done)
        }, selected: shown)
        func chooseInMoreMenu() {
            controller.menuNeedsUpdate(controller.moreMenu)
            let item = controller.moveToTrashItem
            XCTAssertTrue(item.menu === controller.moreMenu && item.isEnabled)
            // Not `performActionForItem(at:)`, which costs about 0.05 s for each call here.
            _ = (item.target as? NSObject)?.perform(item.action, with: item)
        }

        chooseInMoreMenu()
        XCTAssertEqual(questions, ["Beta"])
        answer?(false)
        XCTAssertEqual(problems, 0, "Cancel asks the service for nothing")

        chooseInMoreMenu()
        answer?(true)
        XCTAssertEqual(problems, 1)
        XCTAssertEqual(controller.detail?.meeting, shown)

        refusal = nil
        chooseInMoreMenu()
        XCTAssertEqual(moved, [], "nothing moves before the answer")
        answer?(true)
        XCTAssertEqual(moved, [shown])
        XCTAssertEqual(controller.detail?.meeting, next)
        XCTAssertEqual(controller.meetingsSplit?.sidebar.rows.map(\.meeting), [next])
    }

    @MainActor
    func testClosingWindowLeavesMeetingsAndUpdatesActivation() throws {
        let meeting = try makeMeeting(title: "Wrap-up", at: localDate(2026, 12, 18, 11, 0))
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(setPolicy: { policies.append($0) }, activateApp: {}),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        controller.showMeeting(meeting)
        XCTAssertEqual(controller.detail?.meeting, meeting)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        XCTAssertNil(controller.detail?.meeting, "meetingsSplit.leave() clears the shown meeting")
        XCTAssertEqual(policies, [.regular, .accessory])
    }

    @MainActor
    func testClosingWindowCancelsAskAndUpdatesActivation() async throws {
        let gate = BlockingWorkspaceAsker()
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = WorkspaceWindowController(
            services: makeServices(asker: gate),
            activation: .fake(setPolicy: { policies.append($0) }, activateApp: {}),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        controller.show(.ask)
        let ask = try XCTUnwrap(controller.askController)
        let inFlight = ask.submit("Pending question?")
        await gate.waitForStart()
        XCTAssertTrue(ask.view.isAsking)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        await gate.waitForCancellation()
        await inFlight?.value

        XCTAssertFalse(ask.view.isAsking)
        XCTAssertEqual(ask.view.questionText, "Pending question?")
        XCTAssertEqual(policies, [.regular, .accessory])
    }

    @MainActor
    func testClosingWindowKeepsTheAskThreadUntilTheUserClearsIt() throws {
        let controller = WorkspaceWindowController(services: makeServices(), activation: .fake(),
                                                   present: { _ in }, presentSheet: { _, _ in })
        defer { controller.close() }
        controller.show(.ask)
        let ask = try XCTUnwrap(controller.askView)
        ask.showAnswer(MeetingAskAnswer(markdown: "Done.", sources: [], usedFallback: false, checkedSummaryCount: 1), for: "Status?")

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        controller.show(.ask)
        XCTAssertEqual(ask.turns.map(\.question), ["Status?"])

        ask.clearSessionButton.performClick(nil)
        XCTAssertTrue(ask.turns.isEmpty)
    }

    @MainActor
    func testAskOpensTheAISettingsPageFromTheWindow() throws {
        var services = makeServices()
        services.summaryTool = { .appleOnDevice }
        let controller = WorkspaceWindowController(services: services, activation: .fake(),
                                                   present: { _ in }, presentSheet: { _, _ in })
        defer { controller.close() }
        var pages: [SettingsPage] = []
        controller.onOpenSettings = { pages.append($0) }

        controller.show(.ask)
        try XCTUnwrap(controller.askView).openAISettingsButton.performClick(nil)

        XCTAssertEqual(pages, [.ai])
    }

    /// Follows Tab from the app sidebar until it comes back.
    @MainActor
    private func tabOrder(of controller: WorkspaceWindowController) -> [NSView] {
        var order: [NSView] = [controller.sidebarController.tableView]
        while let next = order.last?.nextKeyView, next !== order[0], order.count < 100 { order.append(next) }
        return order
    }

    @MainActor
    private func assertTab(_ controller: WorkspaceWindowController, visits views: [NSView],
                           _ message: String, line: UInt = #line) {
        let order = tabOrder(of: controller)
        XCTAssertTrue(order.last?.nextKeyView === order[0], "\(message): the loop closes", line: line)
        let positions = views.map { view in order.firstIndex { $0 === view } }
        XCTAssertFalse(positions.contains(nil), "\(message): \(positions)", line: line)
        let found = positions.compactMap { $0 }
        XCTAssertEqual(found, found.sorted(), message, line: line)
    }

    @MainActor
    func testTabFollowsTheReadingOrderInMeetings() async throws {
        let meeting = try makeMeeting(title: "Sync", at: localDate(2026, 12, 18, 11, 0))
        var services = makeServices()
        services.actionItemsEnabled = { true }
        let controller = WorkspaceWindowController(services: services, activation: .fake(),
                                                   present: { _ in }, presentSheet: { _, _ in })
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }
        controller.showMeeting(meeting)
        let split = try XCTUnwrap(controller.meetingsSplit)
        let detail = split.detail
        await detail.loadTask?.value
        let app: [NSView] = [controller.sidebarController.tableView, controller.sidebarController.settingsButton]
        let header: [NSView] = [detail.listToggleButton, detail.copySummaryButton, detail.moreButton, detail.inspectorToggleButton]

        assertTab(controller, visits: app + [split.sidebar.modeControl, split.sidebar.filterField, split.sidebar.tableView]
            + header + [detail.summaryTextView, detail.transcriptTextView], "meetings")
    }

    @MainActor
    func testTabFollowsTheReadingOrderInActionItems() throws {
        var services = makeServices()
        services.actionItemsEnabled = { true }
        let controller = WorkspaceWindowController(services: services, activation: .fake(),
                                                   present: { _ in }, presentSheet: { _, _ in })
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }
        controller.show(.meetings)
        let split = try XCTUnwrap(controller.meetingsSplit)
        split.sidebar.selectMode(.actionItems)
        let items = split.sidebar.actionItemsView
        assertTab(controller, visits: [controller.sidebarController.tableView, controller.sidebarController.settingsButton,
                                       split.sidebar.modeControl, items.filterField, items.ownerPopUp, items.timeframePopUp,
                                       items.statusPopUp, items.tableView, split.detail.listToggleButton], "action items")
    }

    @MainActor
    func testTabGoesFromTheSummaryThroughEachTypedNote() async throws {
        let meeting = try makeMeeting(title: "Sync", at: localDate(2026, 12, 18, 11, 0))
        let session = try MeetingTypedNotesSession(meeting: meeting)
        let notes = MeetingTypedNotesView(session: session, requestUpdate: {})
        let controller = WorkspaceWindowController(services: makeServices(notesView: { _ in notes }), activation: .fake(),
                                                   present: { _ in }, presentSheet: { _, _ in })
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }
        controller.showMeeting(meeting, pane: .notes)
        let detail = try XCTUnwrap(controller.meetingsSplit).detail
        await detail.loadTask?.value
        let first = try XCTUnwrap(session.entries.first)
        let second = try XCTUnwrap(session.splitEntry(id: first.id, selection: NSRange(location: 0, length: 0)))
        assertTab(controller, visits: [detail.summaryTextView] + [first.id, second].compactMap(notes.editor(for:)), "notes")
    }

    @MainActor
    func testTabFollowsTheReadingOrderInAsk() throws {
        let controller = WorkspaceWindowController(services: makeServices(), activation: .fake(),
                                                   present: { _ in }, presentSheet: { _, _ in })
        defer { controller.close() }
        controller.show(.ask)
        let ask = try XCTUnwrap(controller.askView)
        let app: [NSView] = [controller.sidebarController.tableView, controller.sidebarController.settingsButton]
        assertTab(controller, visits: app + ask.starterButtons + [ask.questionField, ask.scopeControl, ask.askButton], "empty")

        ask.showAnswer(MeetingAskAnswer(markdown: "Done.", sources: [], usedFallback: false, checkedSummaryCount: 1), for: "Status?")
        assertTab(controller, visits: app + [ask.clearSessionButton] + ask.turnCopyButtons + ask.turnAnswerTextViews
            + [ask.questionField, ask.cancelButton, ask.askButton], "answered")
    }

    @MainActor
    func testPopulatedHomeRebuildsKeyViewLoopAndVoiceOverLabels() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 13, minute: 50))!
        let imminent = CalendarOccurrence(
            id: .init(calendar: "work", item: "sync", originalOccurrence: now.addingTimeInterval(10 * 60)),
            title: "Weekly Sync",
            start: now.addingTimeInterval(10 * 60),
            end: now.addingTimeInterval(40 * 60),
            videoLink: true,
            seriesID: "s1"
        )
        let recent = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_10-00")),
            title: "Morning Standup",
            date: now.addingTimeInterval(-3 * 3600),
            status: .wordsToCheck(2)
        )
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        controller.show(.home)
        controller.renderHome(HomeSnapshot(
            now: now,
            calendar: calendar,
            calendarAccess: .full,
            upcomingMeetings: [HomeUpcomingMeeting(occurrence: imminent, isAutoRecordEnabled: false)],
            recentMeetings: [recent],
            attentionItems: [HomeAttentionItem(kind: .wordsToCheck(count: 2))],
            lastDictationText: "Ship the Home page"
        ))

        let controls = controller.homeView.controls
        XCTAssertGreaterThanOrEqual(controls.count, 5)
        let fullLoop: [NSView] = [controller.sidebarController.tableView, controller.sidebarController.settingsButton] + controls
        for (control, next) in zip(fullLoop, fullLoop.dropFirst() + [fullLoop[0]]) {
            XCTAssertTrue(control.nextKeyView === next)
        }
        for control in controls {
            XCTAssertFalse(control.accessibilityLabel()?.isEmpty ?? true, "\(control) has no VoiceOver label")
        }
        let recentButton = try XCTUnwrap(controls.first { $0 is HomeRecentMeetingRowButton })
        for label in descendants(recentButton).compactMap({ $0 as? NSTextField }) {
            XCTAssertFalse(label.isAccessibilityElement(), "internal row label must not duplicate VoiceOver reading")
        }
    }

    @MainActor
    func testWorkspaceSidebarSelectionSuppressionEmptySelectionReturnKeyAndSettingsClick() throws {
        let sidebar = WorkspaceSidebarController()
        var selected: [WorkspaceTab] = []
        sidebar.onSelect = { selected.append($0) }

        // Programmatic setSelected suppresses onSelect.
        sidebar.setSelected(.meetings)
        XCTAssertEqual(sidebar.selectedItem, .meetings)
        XCTAssertEqual(sidebar.tableView.selectedRow, 1)
        XCTAssertTrue(selected.isEmpty)

        // Setting .settings allows empty selection and deselects primary rows.
        sidebar.setSelected(.settings)
        XCTAssertEqual(sidebar.selectedItem, .settings)
        XCTAssertTrue(sidebar.tableView.allowsEmptySelection)
        XCTAssertEqual(sidebar.tableView.selectedRow, -1)
        XCTAssertTrue(selected.isEmpty)

        // Selecting a table row fires onSelect and restores non-empty selection.
        sidebar.setSelected(.home)
        XCTAssertFalse(sidebar.tableView.allowsEmptySelection)
        sidebar.tableView.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        XCTAssertEqual(sidebar.selectedItem, .ask)
        XCTAssertEqual(selected, [.ask])

        // Return key on selected row activates it again.
        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        sidebar.tableView.keyDown(with: returnEvent)
        XCTAssertEqual(selected, [.ask, .ask])

        // Clicking Settings updates selectedItem and fires onSelect(.settings).
        sidebar.settingsButton.performClick(nil)
        XCTAssertEqual(sidebar.selectedItem, .settings)
        XCTAssertEqual(sidebar.tableView.selectedRow, -1)
        XCTAssertEqual(selected, [.ask, .ask, .settings])
    }

    @MainActor
    func testLeaveSettingsRestoresPreviousTabAndIgnoresNonSettingsOrOnboarding() throws {
        let suite = "WorkspaceWindowTests.LeaveSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        let onboarding = Onboarding(settings: settings, defaults: defaults, screenshotConflicts: { [] })
        let hosted = makeSettingsController(defaultsSuite: suite, onboarding: onboarding)
        defer {
            hosted.controller.close()
            hosted.cleanup()
        }
        let workspace = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        workspace.attachSettings(hosted.controller)
        defer { workspace.close() }

        // Ignored while not on .settings.
        workspace.selectTab(.ask)
        workspace.leaveSettings()
        XCTAssertEqual(workspace.selectedTab, .ask)

        // Ignored while onboarding is active.
        workspace.selectTab(.settings)
        XCTAssertEqual(workspace.selectedTab, .settings)
        workspace.leaveSettings()
        XCTAssertEqual(workspace.selectedTab, .settings, "leaveSettings must not exit active onboarding")

        // Once onboarding finishes, entering Settings from Ask and leaving returns to Ask.
        onboarding.skip()
        workspace.selectTab(.ask)
        workspace.selectTab(.settings)
        XCTAssertEqual(workspace.selectedTab, .settings)
        workspace.leaveSettings()
        XCTAssertEqual(workspace.selectedTab, .ask)
    }

    @MainActor
    func testHostedSettingsKeyViewLoopIncludesBackButtonAndTabSwitchesRestoreFocus() throws {
        let hosted = makeSettingsController()
        defer {
            hosted.controller.close()
            hosted.cleanup()
        }
        let workspace = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        workspace.attachSettings(hosted.controller)
        defer { workspace.close() }

        let window = try XCTUnwrap(workspace.window)

        // Hosted Settings key-view loop starts with backButton -> searchField -> tableView.
        XCTAssertTrue(hosted.controller.sidebar.backButton.nextKeyView === hosted.controller.sidebar.searchField)
        XCTAssertTrue(hosted.controller.sidebar.searchField.nextKeyView === hosted.controller.sidebar.tableView)

        workspace.show(.home)
        window.makeFirstResponder(workspace.sidebarController.settingsButton)
        workspace.sidebarController.settingsButton.performClick(nil)
        XCTAssertEqual(workspace.selectedTab, .settings)
        XCTAssertTrue(window.firstResponder === hosted.controller.sidebar.tableView,
                      "switching to Settings must restore first responder rather than dropping to NSWindow")

        window.makeFirstResponder(hosted.controller.sidebar.backButton)
        hosted.controller.sidebar.backButton.performClick(nil)
        XCTAssertEqual(workspace.selectedTab, .home)
        XCTAssertTrue(window.firstResponder === workspace.homeView.controls.first,
                      "clicking Back from Settings must restore focus on the workspace tab")
    }

    @MainActor
    func testApplyDisplayOptionsPropagatesToHomePrepSheetAndLazyAsk() throws {
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        controller.show(.home)
        let prepSheet = makePrepSheet { [weak controller] sheetWindow in
            controller?.endPrepSheet(sheetWindow)
        }
        controller.presentPrepSheet(prepSheet)

        let options = SettingsDisplayOptions(reduceTransparency: true, increaseContrast: true)
        controller.applyDisplayOptions(options)

        let homeBackgrounds = descendants(try XCTUnwrap(controller.window?.contentView)).compactMap { $0 as? SettingsBackground }
        XCTAssertEqual(homeBackgrounds.count, 1)
        XCTAssertNotNil(homeBackgrounds[0].layer?.backgroundColor)

        let homeGlassBefore = descendants(controller.homeView).compactMap { $0 as? SettingsGlass }
        XCTAssertFalse(homeGlassBefore.isEmpty)
        for group in homeGlassBefore {
            XCTAssertNotNil(group.layer?.backgroundColor)
            XCTAssertEqual(group.layer?.borderWidth, 1.5)
        }

        let prepGlass = descendants(try XCTUnwrap(prepSheet.window?.contentView)).compactMap { $0 as? SettingsGlass }
        XCTAssertFalse(prepGlass.isEmpty)
        for group in prepGlass {
            XCTAssertNotNil(group.layer?.backgroundColor)
            XCTAssertEqual(group.layer?.borderWidth, 1.5)
        }

        controller.renderHome(HomeSnapshot(calendarAccess: .full, upcomingMeetings: [], recentMeetings: []))
        let homeGlassAfter = descendants(controller.homeView).compactMap { $0 as? SettingsGlass }
        XCTAssertFalse(homeGlassAfter.isEmpty)
        for group in homeGlassAfter {
            XCTAssertNotNil(group.layer?.backgroundColor)
            XCTAssertEqual(group.layer?.borderWidth, 1.5)
        }

        controller.selectTab(.ask)
        let askBackgrounds = descendants(try XCTUnwrap(controller.window?.contentView)).compactMap { $0 as? SettingsBackground }
        XCTAssertEqual(askBackgrounds.count, 1)
        XCTAssertNotNil(askBackgrounds[0].layer?.backgroundColor)

        let askGlass = descendants(try XCTUnwrap(controller.askView)).compactMap { $0 as? SettingsGlass }
        XCTAssertFalse(askGlass.isEmpty)
        for group in askGlass {
            XCTAssertNotNil(group.layer?.backgroundColor)
            XCTAssertEqual(group.layer?.borderWidth, 1.5)
        }
    }

    @MainActor
    func testApplyDisplayOptionsPropagatesToLazyAndLoadedMeetings() throws {
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        let highContrast = SettingsDisplayOptions(reduceTransparency: true, increaseContrast: true)
        controller.applyDisplayOptions(highContrast)

        controller.selectTab(.meetings)
        let meetingsView = try XCTUnwrap(controller.meetingsSplit?.view)
        let detail = try XCTUnwrap(controller.detail)
        let meetingsBackgrounds = descendants(meetingsView).compactMap { $0 as? SettingsBackground }
        XCTAssertEqual(meetingsBackgrounds.count, 1)
        XCTAssertNotNil(meetingsBackgrounds[0].layer?.backgroundColor)
        let meetingsGlass = descendants(meetingsView).compactMap { $0 as? SettingsGlass }
        XCTAssertEqual(meetingsGlass.count, 3)
        for group in meetingsGlass {
            XCTAssertNotNil(group.layer?.backgroundColor)
        }
        detail.filedPill.updateLayer()
        detail.executiveSummaryView.updateLayer()
        XCTAssertGreaterThan(detail.filedPill.layer?.borderWidth ?? 0, 0.5)
        XCTAssertGreaterThan(detail.executiveSummaryView.layer?.borderWidth ?? 0, 0.5)

        let standard = SettingsDisplayOptions(reduceTransparency: false, increaseContrast: false)
        controller.applyDisplayOptions(standard)
        XCTAssertNil(meetingsBackgrounds[0].layer?.backgroundColor)
        for group in meetingsGlass {
            XCTAssertNil(group.layer?.backgroundColor)
        }
        detail.filedPill.updateLayer()
        detail.executiveSummaryView.updateLayer()
        XCTAssertEqual(detail.filedPill.layer?.borderWidth, 0.5)
        XCTAssertEqual(detail.executiveSummaryView.layer?.borderWidth, 0.5)
    }

    @MainActor
    func testPrepSheetDoublePresentGuardAndWindowCloseDismissal() throws {
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        controller.show(.home)
        var dismissed: [Int] = []
        let first = makePrepSheet { [weak controller] window in
            dismissed.append(1)
            controller?.endPrepSheet(window)
        }
        let second = makePrepSheet { [weak controller] window in
            dismissed.append(2)
            controller?.endPrepSheet(window)
        }

        controller.presentPrepSheet(first)
        XCTAssertTrue(controller.prepSheet === first)

        controller.presentPrepSheet(second)
        XCTAssertTrue(controller.prepSheet === first, "second sheet must be ignored while first is active")
        second.dismiss()

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        XCTAssertNil(controller.prepSheet)
        XCTAssertEqual(dismissed, [2, 1])
    }

    @MainActor
    func testFilingSheetRejectsWrongTabAndPendingMeeting() async throws {
        let pendingMeeting = try MeetingFolder.create(in: tempDir, startingAt: localDate(2026, 12, 19, 10, 0))
        try pendingMeeting.write("# Pending\n\n**[00:00:05] Me:** Hello.\n", to: .transcript)

        let profile = KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: "/tmp/team-docs"), isEnabled: true, isDefault: true)
        let controller = WorkspaceWindowController(
            services: makeServices(
                enabledKnowledgeBases: { [profile] },
                defaultKnowledgeBase: { profile },
                knowledgeBaseStore: { FakeWorkspaceKBStore(profile: $0) }
            ),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        controller.show(.home)
        XCTAssertNil(controller.openFilingSheet(), "filing sheet must not open off the Meetings tab")

        controller.selectTab(.meetings)
        let detail = try XCTUnwrap(controller.detail)
        await detail.show(pendingMeeting, pane: .transcript)?.value
        XCTAssertNil(controller.openFilingSheet(), "filing sheet must not open for non-.done meetings")
    }

    @MainActor
    func testFilingSheetGuardsSaveUpdatesSubtitleAndDismiss() async throws {
        let doneMeeting = try makeMeeting(title: "Platform Sync", at: localDate(2026, 12, 18, 10, 0))
        let profile = KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: "/tmp/team-docs"), isEnabled: true, isDefault: true)
        var enabledKBs: [KnowledgeBaseProfile] = [profile]
        var activeJob = false
        let controller = WorkspaceWindowController(
            services: makeServices(
                hasJob: { _ in activeJob },
                enabledKnowledgeBases: { enabledKBs },
                defaultKnowledgeBase: { enabledKBs.first },
                knowledgeBaseStore: { FakeWorkspaceKBStore(profile: $0) }
            ),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        controller.selectTab(.meetings)
        let detail = try XCTUnwrap(controller.detail)
        await detail.show(doneMeeting, pane: .transcript)?.value

        enabledKBs = []
        XCTAssertNil(controller.openFilingSheet(), "filing sheet must not open without enabled KBs")

        enabledKBs = [profile]
        activeJob = true
        XCTAssertNil(controller.openFilingSheet(), "filing sheet must not open while a job is active")

        activeJob = false
        let sheet = try XCTUnwrap(controller.openFilingSheet())
        XCTAssertTrue(controller.filingSheet === sheet)
        XCTAssertNil(controller.openFilingSheet(), "double-present must be ignored while filing sheet is active")

        sheet.relativePathField.stringValue = "Meetings/platform-sync.md"
        sheet.markdownTextView.string = "# Platform Sync\n\nSummary body."
        await sheet.saveDraft()?.value
        XCTAssertTrue(controller.window?.subtitle.contains("Filed in Team Docs") == true)

        _ = sheet.cancelButton.sendAction(sheet.cancelButton.action, to: sheet.cancelButton.target)
        XCTAssertNil(controller.filingSheet)
    }

    @MainActor
    func testFilingSheetBlocksPrepSheetAndDismissesOnWindowClose() async throws {
        let meeting = try makeMeeting(title: "Alpha Sync", at: localDate(2026, 12, 18, 9, 0))
        let second = try makeMeeting(title: "Beta Sync", at: localDate(2026, 12, 19, 9, 0))
        let profile = KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: "/tmp/team-docs"), isEnabled: true, isDefault: true)
        let controller = WorkspaceWindowController(
            services: makeServices(
                enabledKnowledgeBases: { [profile] },
                defaultKnowledgeBase: { profile },
                knowledgeBaseStore: { FakeWorkspaceKBStore(profile: $0) }
            ),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        controller.selectTab(.meetings)
        await controller.detail?.show(meeting, pane: .transcript)?.value
        let filing = try XCTUnwrap(controller.openFilingSheet())

        let blockedPrep = makePrepSheet { [weak controller] sheetWindow in
            controller?.endPrepSheet(sheetWindow)
        }
        controller.presentPrepSheet(blockedPrep)
        XCTAssertNil(controller.prepSheet, "prep sheet must be blocked while filing sheet is active")
        blockedPrep.dismiss()
        XCTAssertTrue(controller.filingSheet === filing)

        controller.selectTab(.home)
        XCTAssertNil(controller.filingSheet, "switching tabs must dismiss active filing sheet")

        controller.selectTab(.meetings)
        XCTAssertNotNil(controller.openFilingSheet())
        controller.showMeeting(second)
        XCTAssertNil(controller.filingSheet, "showMeeting must dismiss active filing sheet")
        XCTAssertEqual(controller.detail?.meeting, second)

        await controller.detail?.loadTask?.value
        XCTAssertNotNil(controller.openFilingSheet())
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        XCTAssertNil(controller.filingSheet)
    }

    @MainActor
    func testSwitchingTabsDismissesActivePrepSheet() throws {
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        controller.show(.home)
        var prepDismissed = 0
        let prep = makePrepSheet { [weak controller] sheetWindow in
            prepDismissed += 1
            controller?.endPrepSheet(sheetWindow)
        }
        controller.presentPrepSheet(prep)
        XCTAssertNotNil(controller.prepSheet)

        controller.selectTab(.ask)
        XCTAssertNil(controller.prepSheet)
        XCTAssertEqual(prepDismissed, 1)
    }

    @MainActor
    func testHomeVisibilityAndBecameKeyCallbacksTrackLifecycle() throws {
        var isVisible = false
        var weakController: WorkspaceWindowController?
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { window in
                isVisible = true
                weakController?.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
            },
            presentSheet: { _, _ in },
            isWindowVisible: { _ in isVisible }
        )
        weakController = controller
        defer { controller.close() }

        var visibilityChanges: [Bool] = []
        var becameKeyCount = 0
        controller.onHomeVisibilityChanged = { visibilityChanges.append($0) }
        controller.onHomeBecameKey = { becameKeyCount += 1 }

        controller.show(.home)
        XCTAssertEqual(visibilityChanges, [true])
        XCTAssertEqual(becameKeyCount, 0, "synchronous windowDidBecomeKey during present must not duplicate reload")

        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: controller.window))
        XCTAssertEqual(becameKeyCount, 1)

        controller.selectTab(.ask)
        XCTAssertEqual(visibilityChanges, [true, false])
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: controller.window))
        XCTAssertEqual(becameKeyCount, 1, "onHomeBecameKey only fires when Home is selected")

        controller.selectTab(.home)
        XCTAssertEqual(visibilityChanges, [true, false, true])

        isVisible = false
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: controller.window))
        XCTAssertEqual(visibilityChanges, [true, false, true, false])

        isVisible = true
        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: controller.window))
        XCTAssertEqual(visibilityChanges, [true, false, true, false, true])

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        XCTAssertEqual(visibilityChanges, [true, false, true, false, true, false])
    }

    #if DEBUG
    /// Run with:
    ///   just snapshots workspace /tmp/workspace-snapshots
    /// or:
    ///   TEST_RUNNER_MYSLI_WORKSPACE_SNAPSHOTS=/tmp/workspace-snapshots xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/WorkspaceWindowTests/testWritesWorkspaceSnapshots
    @MainActor
    func testWritesWorkspaceSnapshots() async throws {
        let folder = try pictureFolder(
            "MYSLI_WORKSPACE_SNAPSHOTS",
            skipMessage: "Set MYSLI_WORKSPACE_SNAPSHOTS to write Workspace window pictures."
        )
        let sample = try MeetingViewerSample.library(in: tempDir)
        let services = MeetingViewerSample.services(
            root: tempDir,
            recording: sample.recording,
            wordsToCheck: 2,
            notesView: MeetingViewerSample.notesView(for:)
        )
        let hosted = makeSettingsController()
        defer {
            hosted.controller.close()
            hosted.cleanup()
        }
        let controller = WorkspaceWindowController(
            services: services,
            now: { MeetingViewerSample.libraryNow },
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        controller.attachSettings(hosted.controller)
        defer {
            controller.meetingsSplit?.leave()
            controller.close()
        }

        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 1060, height: 700))

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let baseNow = MeetingViewerSample.libraryNow
        let imminent = CalendarOccurrence(
            id: .init(calendar: "work", item: "sync", originalOccurrence: baseNow.addingTimeInterval(8 * 60)),
            title: "Weekly Product Sync",
            start: baseNow.addingTimeInterval(8 * 60),
            end: baseNow.addingTimeInterval(38 * 60),
            videoLink: true,
            seriesID: "series-sync"
        )
        let later = CalendarOccurrence(
            id: .init(calendar: "work", item: "design", originalOccurrence: baseNow.addingTimeInterval(75 * 60)),
            title: "Design Critique — Workspace",
            start: baseNow.addingTimeInterval(75 * 60),
            end: baseNow.addingTimeInterval(120 * 60),
            videoLink: true,
            seriesID: nil
        )
        let homeSnapshot = HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            upcomingMeetings: [
                HomeUpcomingMeeting(occurrence: imminent, isAutoRecordEnabled: false, hasPrepNotes: true),
                HomeUpcomingMeeting(occurrence: later, isAutoRecordEnabled: true)
            ],
            recentMeetings: [
                HomeRecentMeeting(folder: sample.selected, title: "Release planning (2.4)", date: baseNow.addingTimeInterval(-3600), status: .wordsToCheck(2)),
                HomeRecentMeeting(folder: sample.recording, title: "Design review", date: baseNow.addingTimeInterval(-300), status: .recording)
            ],
            attentionItems: [HomeAttentionItem(kind: .wordsToCheck(count: 2))],
            lastDictationText: "Let's ship the unified Tahoe workspace window with Home, Meetings, and Ask."
        )
        controller.renderHome(homeSnapshot)

        func writeWindowPictures(named name: String) throws {
            let root = try XCTUnwrap(window.contentView)
            root.layoutSubtreeIfNeeded()
            try writePictures(of: root, named: name, in: folder)
        }

        controller.show(.home)
        try writeWindowPictures(named: "workspace-home")

        var updateReadySnapshot = homeSnapshot
        updateReadySnapshot.attentionItems = [
            HomeAttentionItem(kind: .wordsToCheck(count: 2)),
            HomeAttentionItem(kind: .updateReady(version: "1.3.0", waitingForIdle: false))
        ]
        controller.renderHome(updateReadySnapshot)
        try writeWindowPictures(named: "home-update-ready")
        controller.renderHome(homeSnapshot)

        controller.showMeeting(sample.selected, pane: .transcript)
        let split = try XCTUnwrap(controller.meetingsSplit)
        await split.reload().value
        try writeWindowPictures(named: "workspace-meetings")

        window.setContentSize(NSSize(width: 720, height: 620))
        try writeWindowPictures(named: "workspace-meetings-compact")

        window.setContentSize(NSSize(width: 1440, height: 860))
        try writeWindowPictures(named: "workspace-meetings-wide")

        window.setContentSize(WorkspaceWindowController.defaultContentSize)
        controller.selectTab(.ask)
        let askView = try XCTUnwrap(controller.askView)
        askView.setKnowledgeBasesAvailable(true, names: ["aero-aa-docs"])
        try writeWindowPictures(named: "workspace-ask-idle")

        let doneMeetings = split.sidebar.rows.filter { $0.state == .done }.map(\.meeting)
        let sampleAnswer = MeetingViewerSample.sampleAskAnswer(meetings: Array(doneMeetings.prefix(3)))
        askView.showAnswer(sampleAnswer, for: "What did we decide about version 2.4 and slow sync?")
        try writeWindowPictures(named: "workspace-ask")

        if let firstSource = sampleAnswer.sources.first {
            await askView.sourceInspector.openReader(for: firstSource).value
            try writeWindowPictures(named: "workspace-ask-reader")
        }

        askView.reset()
        askView.setUnavailable("Ask does not work with Apple on-device, because that model cannot read many summaries at once. "
            + "To use Ask, choose another summary tool in the AI settings.")
        try writeWindowPictures(named: "workspace-ask-on-device")
        askView.setUnavailable(nil)

        let failed = try XCTUnwrap(split.sidebar.rows.first { $0.state == .failed }).meeting
        controller.showMeeting(failed)
        await split.detail.loadTask?.value
        window.setContentSize(NSSize(width: 640, height: 560))
        try writeWindowPictures(named: "workspace-meetings-narrow-failed")
        window.setContentSize(WorkspaceWindowController.defaultContentSize)

        controller.selectTab(.settings)
        try writeWindowPictures(named: "workspace-settings")
    }
    #endif

    @MainActor
    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}

private final class FakeWorkspaceKBStore: KnowledgeBaseStore, @unchecked Sendable {
    let profile: KnowledgeBaseProfile

    init(profile: KnowledgeBaseProfile) {
        self.profile = profile
    }

    func listPages() async throws -> [KnowledgeBasePageSummary] { [] }
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String? { nil }
    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch] { [] }
    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult {
        KnowledgeBaseWriteResult(id: KnowledgeBasePageID(draft.relativePath), openURL: nil)
    }
}

private actor BlockingWorkspaceAsker: MeetingAsking {
    private var started = false
    private var cancelled = false
    private var startContinuations: [CheckedContinuation<Void, Never>] = []
    private var cancelContinuations: [CheckedContinuation<Void, Never>] = []
    private var askContinuation: CheckedContinuation<MeetingAskOutcome, Never>?

    func waitForStart() async {
        if started { return }
        await withCheckedContinuation { startContinuations.append($0) }
    }

    func waitForCancellation() async {
        if cancelled { return }
        await withCheckedContinuation { cancelContinuations.append($0) }
    }

    private func markStarted() {
        started = true
        let waiting = startContinuations
        startContinuations.removeAll()
        waiting.forEach { $0.resume() }
    }

    private func suspendAsk(_ continuation: CheckedContinuation<MeetingAskOutcome, Never>) {
        if cancelled {
            continuation.resume(returning: .cancelled)
        } else {
            askContinuation = continuation
        }
    }

    private func markCancelled() {
        cancelled = true
        if let askContinuation {
            self.askContinuation = nil
            askContinuation.resume(returning: .cancelled)
        }
        let waiting = cancelContinuations
        cancelContinuations.removeAll()
        waiting.forEach { $0.resume() }
    }

    func ask(_ question: String, in meetingsFolder: URL, engines: [SummaryEngine]) async -> MeetingAskOutcome {
        await ask(question, in: meetingsFolder, knowledgeBases: [], scope: .meetings, engines: engines)
    }

    func ask(_ question: String,
             in root: URL,
             knowledgeBases: [KnowledgeBaseProfile],
             scope: MeetingAskScope,
             engines: [SummaryEngine]) async -> MeetingAskOutcome {
        markStarted()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.suspendAsk(continuation)
            }
        } onCancel: {
            Task { await self.markCancelled() }
        }
    }
}
