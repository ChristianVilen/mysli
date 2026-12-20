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
        canRetry: @escaping (MeetingFolder) -> Bool = { _ in false },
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
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in false },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: canRetry,
            retry: { _ in },
            notesView: { _ in nil },
            leftNotes: { _ in },
            openURL: { _ in },
            showInFinder: { _ in },
            copy: { _ in },
            summaryEngines: { [.cli(.claude)] },
            askKnowledgeBases: askKnowledgeBases,
            enabledKnowledgeBases: enabledKnowledgeBases,
            defaultKnowledgeBase: defaultKnowledgeBase,
            asker: asker,
            knowledgeBaseStore: knowledgeBaseStore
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
            onRecordNow: { _ in },
            onDismiss: onDismiss
        )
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
    func testSwitchingTabsUpdatesToolbarVisibilityTitlesAndAskStyle() async throws {
        let meeting = try makeMeeting(title: "Quarterly Sync", at: localDate(2026, 12, 18, 10, 30))
        let controller = WorkspaceWindowController(
            services: makeServices(wordsToCheck: { _ in 2 }),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        var openedSettings: [SettingsPage] = []
        controller.onOpenSettings = { openedSettings.append($0) }

        controller.show(.home)
        XCTAssertEqual(window.title, Bundle.main.appName)
        XCTAssertEqual(window.subtitle, "")
        XCTAssertEqual(controller.toggleSidebarItem?.isHidden, true)
        XCTAssertTrue(controller.retryItem.isHidden)
        XCTAssertTrue(controller.copySummaryItem.isHidden)
        XCTAssertTrue(controller.sendToKBItem.isHidden)
        XCTAssertTrue(controller.checkWordsItem.isHidden)
        XCTAssertTrue(controller.moreItem.isHidden)
        XCTAssertFalse(controller.settingsItem.isHidden)

        _ = (controller.settingsItem.target as? NSObject)?.perform(controller.settingsItem.action, with: controller.settingsItem)
        XCTAssertEqual(openedSettings, [.general])

        controller.showMeeting(meeting)
        let split = try XCTUnwrap(controller.meetingsSplit)
        await split.detail.loadTask?.value
        XCTAssertEqual(controller.selectedTab, .meetings)
        XCTAssertEqual(controller.tabControl.selectedSegment, WorkspaceWindowController.Tab.meetings.rawValue)
        XCTAssertEqual(controller.toggleSidebarItem?.isHidden, false)
        XCTAssertFalse(controller.copySummaryItem.isHidden)
        XCTAssertFalse(controller.moreItem.isHidden)
        XCTAssertFalse(controller.checkWordsItem.isHidden)
        XCTAssertFalse(controller.settingsItem.isHidden)
        XCTAssertEqual(window.title, "Quarterly Sync")
        XCTAssertFalse(window.subtitle.isEmpty)

        controller.tabControl.selectedSegment = WorkspaceWindowController.Tab.ask.rawValue
        _ = controller.tabControl.sendAction(controller.tabControl.action, to: controller.tabControl.target)
        XCTAssertEqual(controller.selectedTab, .ask)
        XCTAssertEqual(window.title, "Ask")
        XCTAssertEqual(window.subtitle, "")
        XCTAssertEqual(controller.toggleSidebarItem?.isHidden, true)
        XCTAssertTrue(controller.copySummaryItem.isHidden)
        XCTAssertTrue(controller.moreItem.isHidden)
        XCTAssertTrue(controller.checkWordsItem.isHidden)
        XCTAssertFalse(controller.settingsItem.isHidden)
        let askView = try XCTUnwrap(controller.askView)
        XCTAssertEqual(askView.style, .fullPage)
        XCTAssertTrue(askView.closeButton.isHidden)
    }

    @MainActor
    func testToggleSidebarValidationRoutingAndInitialFirstResponderAcrossTabs() throws {
        let controller = WorkspaceWindowController(
            services: makeServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        let toggleItem = try XCTUnwrap(controller.toggleSidebarItem)
        let action = try XCTUnwrap(toggleItem.action)
        XCTAssertEqual(action, #selector(NSSplitViewController.toggleSidebar(_:)))

        controller.show(.home)
        XCTAssertFalse(controller.validateToolbarItem(toggleItem))
        XCTAssertTrue(window.initialFirstResponder === controller.homeView.controls.first)
        controller.toggleSidebar(nil)
        XCTAssertNil(controller.meetingsSplit)

        controller.selectTab(.meetings)
        let split = try XCTUnwrap(controller.meetingsSplit)
        let sidebarItem = try XCTUnwrap(split.splitViewItems.first)
        XCTAssertTrue(controller.validateToolbarItem(toggleItem))
        XCTAssertTrue(window.initialFirstResponder === split.sidebar.tableView)

        let initiallyCollapsed = sidebarItem.isCollapsed
        window.makeFirstResponder(window)
        XCTAssertTrue(window.tryToPerform(action, with: toggleItem))
        XCTAssertEqual(sidebarItem.isCollapsed, !initiallyCollapsed)
        controller.toggleSidebar(nil)
        XCTAssertEqual(sidebarItem.isCollapsed, initiallyCollapsed)

        controller.selectTab(.ask)
        let askView = try XCTUnwrap(controller.askView)
        XCTAssertFalse(controller.validateToolbarItem(toggleItem))
        XCTAssertTrue(window.initialFirstResponder === askView.questionField)
        controller.toggleSidebar(nil)
        XCTAssertEqual(sidebarItem.isCollapsed, initiallyCollapsed, "toggleSidebar must no-op on Ask")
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
        defer { controller.close() }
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
        let askView = try XCTUnwrap(controller.askView)
        askView.showState(.answered(answer))
        XCTAssertEqual(askView.sourceButtons.count, 1)
        askView.sourceButtons[0].performClick(nil)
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
        defer { controller.close() }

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

    @MainActor
    func testClosingWindowLeavesMeetingsCancelsAskAndUpdatesActivation() async throws {
        let meeting = try makeMeeting(title: "Wrap-up", at: localDate(2026, 12, 18, 11, 0))
        let gate = BlockingWorkspaceAsker()
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = WorkspaceWindowController(
            services: makeServices(asker: gate),
            activation: .fake(setPolicy: { policies.append($0) }, activateApp: {}),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        controller.showMeeting(meeting)
        XCTAssertEqual(controller.detail?.meeting, meeting)

        controller.selectTab(.ask)
        let ask = try XCTUnwrap(controller.askController)
        let inFlight = ask.submit("Pending question?")
        await gate.waitForStart()
        XCTAssertTrue(ask.view.isAsking)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        await gate.waitForCancellation()
        await inFlight?.value

        XCTAssertNil(controller.detail?.meeting, "meetingsSplit.leave() clears the shown meeting")
        XCTAssertFalse(ask.view.isAsking)
        XCTAssertEqual(ask.view.questionText, "")
        XCTAssertEqual(policies, [.regular, .accessory])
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
        for (control, next) in zip(controls, controls.dropFirst() + [controls[0]]) {
            XCTAssertTrue(control.nextKeyView === next)
            XCTAssertFalse(control.accessibilityLabel()?.isEmpty ?? true, "\(control) has no VoiceOver label")
        }
        let recentButton = try XCTUnwrap(controls.first { $0 is HomeRecentMeetingRowButton })
        for label in descendants(recentButton).compactMap({ $0 as? NSTextField }) {
            XCTAssertFalse(label.isAccessibilityElement(), "internal row label must not duplicate VoiceOver reading")
        }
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
        defer { controller.close() }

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
        defer { controller.close() }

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
        defer { controller.close() }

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

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        XCTAssertNil(controller.filingSheet)
    }

    @MainActor
    func testSwitchingTabsDismissesFilingSheet() async throws {
        let meeting = try makeMeeting(title: "Alpha Sync", at: localDate(2026, 12, 18, 9, 0))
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
        defer { controller.close() }

        controller.selectTab(.meetings)
        await controller.detail?.show(meeting, pane: .transcript)?.value
        XCTAssertNotNil(controller.openFilingSheet())

        controller.selectTab(.home)
        XCTAssertNil(controller.filingSheet)
    }

    @MainActor
    func testShowMeetingDismissesFilingSheet() async throws {
        let first = try makeMeeting(title: "Alpha Sync", at: localDate(2026, 12, 18, 9, 0))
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
        defer { controller.close() }

        controller.selectTab(.meetings)
        await controller.detail?.show(first, pane: .transcript)?.value
        XCTAssertNotNil(controller.openFilingSheet())

        controller.showMeeting(second)
        XCTAssertNil(controller.filingSheet)
        XCTAssertEqual(controller.detail?.meeting, second)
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
        let controller = WorkspaceWindowController(
            services: services,
            now: { MeetingViewerSample.libraryNow },
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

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
        controller.renderHome(HomeSnapshot(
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
        ))

        func writeWindowPictures(named name: String) throws {
            let root = try XCTUnwrap(window.contentView)
            root.layoutSubtreeIfNeeded()
            try writePictures(of: root, named: name, in: folder)
        }

        controller.show(.home)
        try writeWindowPictures(named: "workspace-home")

        controller.showMeeting(sample.selected, pane: .transcript)
        let split = try XCTUnwrap(controller.meetingsSplit)
        await split.reload().value
        try writeWindowPictures(named: "workspace-meetings")

        controller.selectTab(.ask)
        let askView = try XCTUnwrap(controller.askView)
        let doneMeetings = split.sidebar.rows.filter { $0.state == .done }.map(\.meeting)
        askView.setQuestion("What did we decide about version 2.4 and slow sync?")
        askView.showState(.answered(MeetingViewerSample.sampleAskAnswer(meetings: Array(doneMeetings.prefix(3)))))
        try writeWindowPictures(named: "workspace-ask")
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
