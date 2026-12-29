import Cocoa
import XCTest
@testable import Mysli

@MainActor
final class HomeViewTests: XCTestCase {
    private var calendar: Calendar!
    private var baseNow: Date!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar = gregorian
        baseNow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 13, minute: 50))!
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HomeViewTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        calendar = nil
        baseNow = nil
        super.tearDown()
    }

    func testNormalStateRoutesUpcomingRecentAndDictationActionsWithNoKeyEquivalents() throws {
        let imminent = makeOccurrence(item: "sync", title: "Weekly Product Sync", minutesFromNow: 10, durationMinutes: 30, videoLink: true, seriesID: "series-sync")
        let later1 = makeOccurrence(item: "design", title: "Design Review", minutesFromNow: 70, durationMinutes: 45, videoLink: true)
        let later2 = makeOccurrence(item: "1on1", title: "1:1 with Aino", minutesFromNow: 160, durationMinutes: 30, seriesID: "series-1on1")
        let recentToday = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_10-00")),
            title: "Morning Standup",
            date: calendar.date(byAdding: .hour, value: -3, to: baseNow),
            status: .summarized
        )
        let recentYesterday = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-19_15-30")),
            title: "Architecture Review",
            date: calendar.date(byAdding: .day, value: -1, to: baseNow),
            status: .wordsToCheck(2)
        )

        var recordedOccurrence: CalendarOccurrence?
        var preppedOccurrence: CalendarOccurrence?
        var toggledAutoRecord: (CalendarOccurrence, Bool)?
        var openedMeeting: MeetingFolder?
        var openedAllMeetings = false
        var copiedDictation: String?

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 760))
        view.actions.onRecordOccurrence = { recordedOccurrence = $0 }
        view.actions.onPrepOccurrence = { preppedOccurrence = $0 }
        view.actions.onToggleAutoRecord = { toggledAutoRecord = ($0, $1) }
        view.actions.onOpenMeeting = { openedMeeting = $0 }
        view.actions.onOpenAllMeetings = { openedAllMeetings = true }
        view.actions.onCopyLastDictation = { copiedDictation = $0 }

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            liveRecording: nil,
            calendarAccess: .full,
            upcomingMeetings: [
                HomeUpcomingMeeting(occurrence: imminent, isAutoRecordEnabled: false),
                HomeUpcomingMeeting(occurrence: later1, isAutoRecordEnabled: true),
                HomeUpcomingMeeting(occurrence: later2, isAutoRecordEnabled: false)
            ],
            recentMeetings: [recentToday, recentYesterday],
            attentionItems: [],
            lastDictationText: "Ship the native Home page today."
        ))

        let buttons = visibleButtons(in: view)
        for button in buttons {
            XCTAssertEqual(button.keyEquivalent, "", "\(button.title) must not bind a window-local key equivalent")
        }

        let recordButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Record Weekly Product Sync" })
        recordButton.performClick(nil)
        XCTAssertEqual(recordedOccurrence?.id, imminent.id)

        let prepButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Prep for Weekly Product Sync" })
        prepButton.performClick(nil)
        XCTAssertEqual(preppedOccurrence?.id, imminent.id)

        let enabledAuto = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Auto-record Design Review, on" })
        enabledAuto.performClick(nil)
        XCTAssertEqual(toggledAutoRecord?.0.id, later1.id)
        XCTAssertEqual(toggledAutoRecord?.1, false)

        let disabledAuto = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Auto-record 1:1 with Aino, off" })
        disabledAuto.performClick(nil)
        XCTAssertEqual(toggledAutoRecord?.0.id, later2.id)
        XCTAssertEqual(toggledAutoRecord?.1, true)

        let allMeetings = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "All Meetings" })
        allMeetings.performClick(nil)
        XCTAssertTrue(openedAllMeetings)

        let recentRow = try XCTUnwrap(buttons.first { $0.accessibilityLabel()?.contains("Morning Standup") == true })
        recentRow.performClick(nil)
        XCTAssertEqual(openedMeeting, recentToday.folder)

        let copyButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Copy last dictation" })
        copyButton.performClick(nil)
        XCTAssertEqual(copiedDictation, "Ship the native Home page today.")
    }

    func testTopEventMoreThan15MinutesAwayShowsAutoRecordInsteadOfRecord() throws {
        let laterEvent = makeOccurrence(item: "later", title: "Quarterly Planning", minutesFromNow: 25, durationMinutes: 60)
        var toggled: (CalendarOccurrence.ID, Bool)?

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        view.actions.onToggleAutoRecord = { toggled = ($0.id, $1) }
        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            upcomingMeetings: [HomeUpcomingMeeting(occurrence: laterEvent, isAutoRecordEnabled: false)]
        ))

        let buttons = visibleButtons(in: view)
        XCTAssertNil(buttons.first { $0.accessibilityLabel() == "Record Quarterly Planning" })
        let autoButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Auto-record Quarterly Planning, off" })
        autoButton.performClick(nil)
        XCTAssertEqual(toggled?.0, laterEvent.id)
        XCTAssertEqual(toggled?.1, true)
    }

    func testLiveAndPausedRecordingStatesKeepUpcomingVisibleRoutePauseAndHideDuplicateRow() throws {
        var showedControls = 0
        var stopped = 0
        var toggledPause = 0
        var prepped: CalendarOccurrence?
        var toggledAuto: (CalendarOccurrence.ID, Bool)?

        let currentCall = makeOccurrence(item: "now", title: "Weekly Product Sync", minutesFromNow: -5, durationMinutes: 30)
        let nextCall = makeOccurrence(item: "next", title: "Design Review", minutesFromNow: 45, durationMinutes: 30)
        let activeRow = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_13-45")),
            title: "Weekly Product Sync",
            date: baseNow.addingTimeInterval(-300),
            status: .recording
        )
        let earlierRow = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_10-00")),
            title: "Morning Standup",
            date: calendar.date(byAdding: .hour, value: -3, to: baseNow),
            status: .summarized
        )

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 760))
        view.actions.onTogglePauseRecording = { toggledPause += 1 }
        view.actions.onShowRecordingControls = { showedControls += 1 }
        view.actions.onStopRecording = { stopped += 1 }
        view.actions.onPrepOccurrence = { prepped = $0 }
        view.actions.onToggleAutoRecord = { toggledAuto = ($0.id, $1) }

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            liveRecording: HomeLiveRecording(title: "Weekly Product Sync", isPaused: false),
            calendarAccess: .full,
            upcomingMeetings: [
                HomeUpcomingMeeting(occurrence: currentCall, isAutoRecordEnabled: false),
                HomeUpcomingMeeting(occurrence: nextCall, isAutoRecordEnabled: false)
            ],
            recentMeetings: [activeRow, earlierRow]
        ))
        let liveButtons = visibleButtons(in: view)
        XCTAssertTrue(visibleText(in: view).contains("Recording"))
        try XCTUnwrap(liveButtons.first { $0.accessibilityLabel() == "Pause Recording" }).performClick(nil)
        try XCTUnwrap(liveButtons.first { $0.accessibilityLabel() == "Show Meeting Controls" }).performClick(nil)
        try XCTUnwrap(liveButtons.first { $0.accessibilityLabel() == "Stop Recording" }).performClick(nil)
        XCTAssertEqual(toggledPause, 1)
        XCTAssertEqual(showedControls, 1)
        XCTAssertEqual(stopped, 1)

        // Up Next + Prep remain visible while recording, without an imminent Record button.
        XCTAssertNil(liveButtons.first { $0.accessibilityLabel() == "Record Weekly Product Sync" })
        try XCTUnwrap(liveButtons.first { $0.accessibilityLabel() == "Prep for Design Review" }).performClick(nil)
        XCTAssertEqual(prepped?.id, nextCall.id)
        try XCTUnwrap(liveButtons.first { $0.accessibilityLabel() == "Auto-record Design Review, off" }).performClick(nil)
        XCTAssertEqual(toggledAuto?.0, nextCall.id)
        XCTAssertEqual(toggledAuto?.1, true)

        // Duplicate live recording row is filtered out of Recent Meetings while earlier meetings stay.
        XCTAssertNil(liveButtons.first { $0.accessibilityLabel()?.contains("Weekly Product Sync, ") == true })
        XCTAssertNotNil(liveButtons.first { $0.accessibilityLabel()?.contains("Morning Standup") == true })

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            liveRecording: HomeLiveRecording(title: "Weekly Product Sync", isPaused: true),
            calendarAccess: .full
        ))
        let pausedText = visibleText(in: view)
        XCTAssertTrue(pausedText.contains("Paused"))
        XCTAssertFalse(pausedText.contains("Recording"))
        try XCTUnwrap(visibleButtons(in: view).first { $0.accessibilityLabel() == "Resume Recording" }).performClick(nil)
        XCTAssertEqual(toggledPause, 2)
    }

    func testQuickActionsBuilderAndChipRouting() throws {
        var adHocStarts = 0
        var keepAwakeToggles = 0
        var screenshots = 0
        var clipboards = 0
        var launchers = 0

        let quickActions = HomeQuickActionsBuilder.build(
            meetingsEnabled: true,
            isRecording: false,
            keepAwakeEnabled: true,
            keepAwakeRemaining: "45m",
            screenshotsEnabled: true,
            clipboardEnabled: true,
            launcherEnabled: true
        )
        XCTAssertEqual(quickActions.map(\.kind), [
            .recordMeeting,
            .keepAwake(activeRemaining: "45m"),
            .screenshot,
            .clipboard,
            .launcher
        ])

        let recordingQuickActions = HomeQuickActionsBuilder.build(
            meetingsEnabled: true,
            isRecording: true,
            keepAwakeEnabled: false,
            keepAwakeRemaining: nil,
            screenshotsEnabled: true,
            clipboardEnabled: false,
            launcherEnabled: false
        )
        XCTAssertEqual(recordingQuickActions.map(\.kind), [.screenshot])

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 760))
        view.actions.onStartAdHocRecording = { adHocStarts += 1 }
        view.actions.onToggleKeepAwake = { keepAwakeToggles += 1 }
        view.actions.onTakeScreenshot = { screenshots += 1 }
        view.actions.onOpenClipboard = { clipboards += 1 }
        view.actions.onOpenLauncher = { launchers += 1 }

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            quickActions: quickActions
        ))

        let buttons = visibleButtons(in: view)
        for button in buttons {
            XCTAssertEqual(button.keyEquivalent, "", "\(button.title) must not bind a window-local key equivalent")
        }

        let actionButtons = buttons.compactMap { $0 as? HomeQuickActionChipButton }
        XCTAssertEqual(actionButtons.count, 5)
        actionButtons.forEach { $0.performClick(nil) }
        XCTAssertEqual(adHocStarts, 1)
        XCTAssertEqual(keepAwakeToggles, 1)
        XCTAssertEqual(screenshots, 1)
        XCTAssertEqual(clipboards, 1)
        XCTAssertEqual(launchers, 1)
    }

    func testQuickAskTypingMinuteRenderPreservationAndReturnSubmit() {
        var submittedQuestions: [String] = []
        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 760))
        view.actions.onSubmitAsk = { submittedQuestions.append($0) }

        let meetingsOnly = HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            canAsk: true,
            hasAskKnowledgeBases: false
        )
        view.render(meetingsOnly)
        let meetingsOnlyPlaceholder = view.askField.placeholderString

        let withKBs = HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            canAsk: true,
            hasAskKnowledgeBases: true
        )
        view.render(withKBs)
        XCTAssertNotEqual(view.askField.placeholderString, meetingsOnlyPlaceholder)
        XCTAssertFalse(view.askButton.isEnabled)

        view.askField.stringValue = "  What did we decide?  "
        view.askField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: view.askField))
        XCTAssertTrue(view.askButton.isEnabled)
        XCTAssertTrue(submittedQuestions.isEmpty, "typing in Quick Ask must never submit")

        var ticked = withKBs
        ticked.now = baseNow.addingTimeInterval(60)
        view.render(ticked)
        XCTAssertEqual(view.askField.stringValue, "  What did we decide?  ", "minute re-render must preserve in-progress Ask text")

        let handled = view.askField.delegate?.control?(
            view.askField,
            textView: NSTextView(),
            doCommandBy: #selector(NSResponder.insertNewline(_:))
        )
        XCTAssertEqual(handled, true)
        XCTAssertEqual(submittedQuestions, ["What did we decide?"])
        XCTAssertEqual(view.askField.stringValue, "")
        XCTAssertFalse(view.askButton.isEnabled)
    }

    func testRecentMeetingKnowledgeBaseFilingStatusAndSendAction() throws {
        let filedFolder = MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_10-00"))
        let unfiledFolder = MeetingFolder(url: tempDir.appendingPathComponent("2026-12-19_15-30"))
        let processingFolder = MeetingFolder(url: tempDir.appendingPathComponent("2026-12-19_11-00"))

        var sentToKB: [MeetingFolder] = []
        var openedMeetings: [MeetingFolder] = []

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 760))
        view.actions.onSendMeetingToKB = { sentToKB.append($0) }
        view.actions.onOpenMeeting = { openedMeetings.append($0) }

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            recentMeetings: [
                HomeRecentMeeting(folder: filedFolder, title: "Filed Standup", date: baseNow, status: .summarized, filedInKnowledgeBases: ["Team Docs"]),
                HomeRecentMeeting(folder: unfiledFolder, title: "Unfiled Review", date: baseNow.addingTimeInterval(-3600), status: .summarized),
                HomeRecentMeeting(folder: processingFolder, title: "Processing Sync", date: baseNow.addingTimeInterval(-7200), status: .processing)
            ],
            canSendToKnowledgeBase: true
        ))

        let buttons = visibleButtons(in: view)
        XCTAssertTrue(visibleText(in: view).contains { $0.contains("Filed in Team Docs") })
        XCTAssertNil(buttons.first { $0.accessibilityLabel() == "Send Filed Standup to Knowledge Base" })
        XCTAssertNil(buttons.first { $0.accessibilityLabel() == "Send Processing Sync to Knowledge Base" })
        try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "Send Unfiled Review to Knowledge Base" }).performClick(nil)
        XCTAssertEqual(sentToKB, [unfiledFolder])
        XCTAssertTrue(openedMeetings.isEmpty)
    }

    func testRecentMeetingRowButtonHitTestTargetsSendToKBOrRow() throws {
        let meeting = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_10-00")),
            title: "Standup",
            date: baseNow,
            status: .summarized
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 60))
        let row = HomeRecentMeetingRowView(meeting: meeting, timeText: "10:00", showSendToKB: true)
        row.frame = NSRect(x: 0, y: 0, width: 420, height: 48)
        container.addSubview(row)
        container.layoutSubtreeIfNeeded()

        let sendButton = try XCTUnwrap(row.sendToKBButton)
        let sendCenter = row.convert(NSPoint(x: sendButton.bounds.midX, y: sendButton.bounds.midY), from: sendButton)
        let sendInContainer = container.convert(sendCenter, from: row)
        XCTAssertTrue(row.hitTest(sendInContainer) === sendButton)

        let rowLeft = container.convert(NSPoint(x: 12, y: row.bounds.midY), from: row)
        XCTAssertTrue(row.hitTest(rowLeft) === row.rowButton)

        let outside = NSPoint(x: -10, y: -10)
        XCTAssertNil(row.hitTest(outside))
    }

    func testRecentMeetingSendToKBButtonIsInAccessibilityParentsChildren() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 760),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 760))
        window.contentView = view

        let unfiledFolder = MeetingFolder(url: tempDir.appendingPathComponent("2026-12-19_15-30"))
        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            recentMeetings: [
                HomeRecentMeeting(
                    folder: unfiledFolder,
                    title: "Unfiled Review",
                    date: baseNow.addingTimeInterval(-3600),
                    status: .summarized
                )
            ],
            canSendToKnowledgeBase: true
        ))
        window.contentView?.layoutSubtreeIfNeeded()

        let buttons = visibleButtons(in: view)
        let rowButton = try XCTUnwrap(buttons.first {
            $0.accessibilityLabel()?.contains("Unfiled Review") == true
                && $0.accessibilityLabel() != "Send Unfiled Review to Knowledge Base"
        })
        let sendButton = try XCTUnwrap(buttons.first {
            $0.accessibilityLabel() == "Send Unfiled Review to Knowledge Base"
        })

        for (name, button) in [("rowButton", rowButton), ("sendButton", sendButton)] {
            let cell = try XCTUnwrap(button.cell)
            let parent = try XCTUnwrap(cell.accessibilityParent() as? NSAccessibilityProtocol, "\(name) must have an accessibility parent")
            let children = parent.accessibilityChildren() ?? []
            XCTAssertTrue(
                children.contains { ($0 as AnyObject).isEqual(cell) },
                "\(name) cell must appear in its accessibility parent's children (parent: \(type(of: parent)), children count: \(children.count))"
            )
        }
    }

    func testHoverRowButtonResetsHoverOnHideDetachAndMouseDown() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let button = HoverRowButton(cornerRadius: 8)
        button.frame = NSRect(x: 0, y: 0, width: 120, height: 32)
        window.contentView?.addSubview(button)

        let dummyEvent = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        )!

        button.mouseEntered(with: dummyEvent)
        XCTAssertTrue(button.isHovered)
        button.isHidden = true
        XCTAssertFalse(button.isHovered)

        button.isHidden = false
        button.mouseEntered(with: dummyEvent)
        XCTAssertTrue(button.isHovered)
        button.removeFromSuperview()
        XCTAssertFalse(button.isHovered)

        window.contentView?.addSubview(button)
        button.mouseEntered(with: dummyEvent)
        XCTAssertTrue(button.isHovered)
        button.mouseDown(with: dummyEvent)
        XCTAssertFalse(button.isHovered)
    }

    func testRecentMeetingLoaderChecksFiledKnowledgeBasesOnlyForFinishedMeetings() async {
        let profile = KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: tempDir.path))
        let doneFiled = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_10-00")),
            title: "Filed Sync",
            date: baseNow,
            status: .summarized
        )
        let doneUnfiled = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-19_10-00")),
            title: "Unfiled Sync",
            date: baseNow,
            status: .wordsToCheck(1)
        )
        let processing = HomeRecentMeeting(
            folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_11-00")),
            title: "In Progress",
            date: baseNow,
            status: .processing
        )

        let fakeStore = StubFilingLookupStore(profile: profile, filedFolderNames: [doneFiled.folder.name])
        let result = await HomeRecentMeetingLoader.loadFiledKnowledgeBases(
            for: [doneFiled, doneUnfiled, processing],
            knowledgeBases: [profile],
            makeStore: { _ in fakeStore }
        )
        XCTAssertEqual(result, [doneFiled.folder: ["Team Docs"]])
        XCTAssertEqual(Set(fakeStore.checkedFolders), [doneFiled.folder.name, doneUnfiled.folder.name])
    }

    func testHomeQuickAskSwitchesToAskTabAndAppleOnDeviceHidesAskAndKBControls() async throws {
        let suite = "HomeQuickAskTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsFolder = tempDir
        settings.meetingsEnabled = true
        settings.summaryTool = .claude
        let profile = KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: tempDir.path))
        settings.knowledgeBases = [profile]

        let asker = RecordingHomeAsker()
        let services = makeViewerServices(
            summaryEngines: { [.cli(.claude)] },
            askKnowledgeBases: { settings.askKnowledgeBases },
            enabledKnowledgeBases: { settings.enabledKnowledgeBases },
            asker: asker
        )
        let controller = WorkspaceWindowController(
            services: services,
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        let coordinator = HomeCoordinator(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            shellPaths: .inert,
            workspaceWindow: controller,
            onOpenSettingsPage: { _ in },
            prepNotesStore: MeetingPrepNotesStore(url: tempDir.appendingPathComponent("prep.json")),
            prepBriefGenerator: InertMeetingPrepBriefGenerator(),
            services: makeCoordinatorServices(
                onDeviceAvailable: { true },
                knowledgeBaseStore: { StubFilingLookupStore(profile: $0, filedFolderNames: []) }
            ),
            now: { self.baseNow },
            calendar: { self.calendar },
            scheduleTimer: { _, _, _ in {} },
            prepSheetSaveDebounce: .zero
        )
        coordinator.start()
        defer { coordinator.shutDown() }

        controller.show(.home)
        XCTAssertTrue(controller.homeView.snapshot.canAsk)
        XCTAssertTrue(controller.homeView.snapshot.canSendToKnowledgeBase)

        let task = controller.askFromHome("What shipped?")
        await task?.value
        XCTAssertEqual(controller.selectedTab, .ask)
        XCTAssertEqual(asker.questions, ["What shipped?"])

        settings.summaryTool = .appleOnDevice
        coordinator.renderSnapshot()
        XCTAssertFalse(controller.homeView.snapshot.canAsk, "Apple on-device must hide Quick Ask rather than falling back")
        XCTAssertFalse(controller.homeView.snapshot.canSendToKnowledgeBase, "Apple on-device must hide Send to KB")
    }

    func testAttentionStripRendersOnlyActiveItemsAndFiresNavigationCallbacks() throws {
        var openedPermissions = false
        var openedAI = false
        var openedWordReview = false
        var turnedOffKeepAwake = false

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        view.actions.onOpenPermissions = { openedPermissions = true }
        view.actions.onOpenAI = { openedAI = true }
        view.actions.onOpenWordReview = { openedWordReview = true }
        view.actions.onTurnOffKeepAwake = { turnedOffKeepAwake = true }

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            attentionItems: [
                HomeAttentionItem(kind: .missingPermissions(title: "Screen Recording needed")),
                HomeAttentionItem(kind: .missingAITool(title: "Summary tool needed")),
                HomeAttentionItem(kind: .wordsToCheck(count: 3)),
                HomeAttentionItem(kind: .keepAwakeActive(remaining: "45m"))
            ]
        ))

        let buttons = visibleButtons(in: view)
        try XCTUnwrap(buttons.first { $0.title == "Screen Recording needed" }).performClick(nil)
        try XCTUnwrap(buttons.first { $0.title == "Summary tool needed" }).performClick(nil)
        try XCTUnwrap(buttons.first { $0.title == "3 words to check" }).performClick(nil)
        try XCTUnwrap(buttons.first { $0.title == "Awake · 45m" }).performClick(nil)

        XCTAssertTrue(openedPermissions)
        XCTAssertTrue(openedAI)
        XCTAssertTrue(openedWordReview)
        XCTAssertTrue(turnedOffKeepAwake)
    }

    func testUpdateReadyAttentionChipRoutesClickAndDisablesWhileWaitingForIdle() throws {
        let healthy = PermissionSnapshot(
            accessibility: true,
            screenRecording: true,
            microphone: .granted,
            calendar: .full,
            notifications: .granted,
            inputMonitoring: true,
            filesAndFolders: .notDetermined
        )
        let builtReady = HomeAttentionBuilder.build(
            requiredPermissions: RequiredPermissions(tools: [], calendarReminders: false, dictationKeyMode: .fn),
            permissionSnapshot: healthy,
            meetingsEnabled: false,
            dictationEnabled: false,
            summaryTool: .automatic,
            ollamaModel: nil,
            dictationPolishTool: .localOnly,
            hasKey: { _ in false },
            keyRejected: { _ in false },
            shellPaths: .inert,
            onDeviceAvailable: false,
            openWordReviewCount: 0,
            keepAwakeRemaining: nil,
            readyUpdate: .ready(version: "1.3.0")
        )
        XCTAssertEqual(builtReady, [HomeAttentionItem(kind: .updateReady(version: "1.3.0", waitingForIdle: false))])

        let builtWaiting = HomeAttentionBuilder.build(
            requiredPermissions: RequiredPermissions(tools: [], calendarReminders: false, dictationKeyMode: .fn),
            permissionSnapshot: healthy,
            meetingsEnabled: false,
            dictationEnabled: false,
            summaryTool: .automatic,
            ollamaModel: nil,
            dictationPolishTool: .localOnly,
            hasKey: { _ in false },
            keyRejected: { _ in false },
            shellPaths: .inert,
            onDeviceAvailable: false,
            openWordReviewCount: 0,
            keepAwakeRemaining: nil,
            readyUpdate: .waitingForIdle(version: "1.3.0")
        )
        XCTAssertEqual(builtWaiting, [HomeAttentionItem(kind: .updateReady(version: "1.3.0", waitingForIdle: true))])

        var restarts = 0
        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        view.actions.onRestartToUpdate = { restarts += 1 }
        view.render(HomeSnapshot(now: baseNow, calendar: calendar, calendarAccess: .full, attentionItems: builtReady))

        let readyChip = try XCTUnwrap(visibleButtons(in: view).first { $0.title == "Update 1.3.0 · Restart" })
        XCTAssertTrue(readyChip.isEnabled)
        XCTAssertEqual(readyChip.accessibilityLabel(), "Update 1.3.0 ready. Restart to update.")
        readyChip.performClick(nil)
        XCTAssertEqual(restarts, 1)

        view.render(HomeSnapshot(now: baseNow, calendar: calendar, calendarAccess: .full, attentionItems: builtWaiting))
        let waitingChip = try XCTUnwrap(visibleButtons(in: view).first { $0.title == "Updating when idle…" })
        XCTAssertFalse(waitingChip.isEnabled)
        XCTAssertEqual(waitingChip.accessibilityLabel(), "Update 1.3.0 waiting to restart when idle.")
        waitingChip.performClick(nil)
        XCTAssertEqual(restarts, 1)
    }

    func testEmptyStatesCoverCalendarConnectNoMoreMeetingsMeetingsDisabledAndWhitespaceDictation() throws {
        var openedCalendar = 0
        var openedMeetings = 0
        var startedAdHoc = 0

        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        view.actions.onOpenCalendarSettings = { openedCalendar += 1 }
        view.actions.onOpenMeetingsSettings = { openedMeetings += 1 }
        view.actions.onStartAdHocRecording = { startedAdHoc += 1 }

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            meetingsEnabled: true,
            calendarAccess: .notDetermined,
            lastDictationText: "   \n\t  "
        ))
        XCTAssertNil(visibleButtons(in: view).first { $0.accessibilityLabel() == "Copy last dictation" })
        try XCTUnwrap(visibleButtons(in: view).first { $0.accessibilityLabel() == "Open Calendar settings in Meetings" }).performClick(nil)
        let recordButtons = visibleButtons(in: view).filter { $0.accessibilityLabel() == "Start Recording Meeting" }
        XCTAssertEqual(recordButtons.count, 2)
        recordButtons.forEach { $0.performClick(nil) }
        XCTAssertEqual(openedCalendar, 1)
        XCTAssertEqual(startedAdHoc, 2)

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            meetingsEnabled: true,
            calendarAccess: .full,
            upcomingMeetings: [],
            recentMeetings: []
        ))
        XCTAssertTrue(visibleText(in: view).contains("No more meetings today"))
        let noMoreRecord = try XCTUnwrap(visibleButtons(in: view).first { $0.title == "Record" })
        noMoreRecord.performClick(nil)
        XCTAssertEqual(startedAdHoc, 3)

        view.render(HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            meetingsEnabled: false,
            calendarAccess: .full,
            upcomingMeetings: [HomeUpcomingMeeting(occurrence: makeOccurrence(item: "a", title: "Hidden", minutesFromNow: 5, durationMinutes: 30), isAutoRecordEnabled: false)],
            recentMeetings: []
        ))
        XCTAssertTrue(visibleText(in: view).contains("Meetings is turned off"))
        XCTAssertTrue(visibleButtons(in: view).filter { $0.accessibilityLabel() == "Start Recording Meeting" }.isEmpty)
        XCTAssertNil(visibleButtons(in: view).first { $0.title == "Record" || $0.title == "Start Recording" })
        try XCTUnwrap(visibleButtons(in: view).first { $0.accessibilityLabel() == "Open Meetings settings" }).performClick(nil)
        XCTAssertEqual(openedMeetings, 1)
    }

    func testHomeAttentionBuilderCoversPermissionsAIToolsWordReviewAndKeepAwake() {
        let healthy = PermissionSnapshot(
            accessibility: true,
            screenRecording: true,
            microphone: .granted,
            calendar: .full,
            notifications: .granted,
            inputMonitoring: true,
            filesAndFolders: .notDetermined
        )
        let requiredWithLauncher = RequiredPermissions(tools: [.meetings, .dictation, .launcher], calendarReminders: false, dictationKeyMode: .fn)

        let healthyItems = HomeAttentionBuilder.build(
            requiredPermissions: requiredWithLauncher,
            permissionSnapshot: healthy,
            meetingsEnabled: true,
            dictationEnabled: true,
            summaryTool: .claudeAPI,
            ollamaModel: nil,
            dictationPolishTool:.claudeAPI,
            hasKey: { $0 == .anthropic },
            keyRejected: { _ in false },
            shellPaths: .inert,
            onDeviceAvailable: false,
            openWordReviewCount: 0,
            keepAwakeRemaining: "   "
        )
        XCTAssertEqual(healthyItems, [], ".filesAndFolders .notAsked and whitespace keepAwake must produce zero chips")

        var deniedFiles = healthy
        deniedFiles.filesAndFolders = .denied
        let singlePermission = HomeAttentionBuilder.build(
            requiredPermissions: requiredWithLauncher,
            permissionSnapshot: deniedFiles,
            meetingsEnabled: false,
            dictationEnabled: false,
            summaryTool: .claudeAPI,
            ollamaModel: nil,
            dictationPolishTool:.claudeAPI,
            hasKey: { _ in false },
            keyRejected: { _ in false },
            shellPaths: .inert,
            onDeviceAvailable: false,
            openWordReviewCount: 0,
            keepAwakeRemaining: nil
        )
        XCTAssertEqual(singlePermission, [
            HomeAttentionItem(kind: .missingPermissions(title: "\(MysliPermission.filesAndFolders.title) needed"))
        ], "disabled meetings/dictation suppress AI missing chips while denied Files and Folders surfaces")

        let multiMissing = PermissionSnapshot(
            accessibility: true,
            screenRecording: false,
            microphone: .granted,
            calendar: .full,
            notifications: .granted,
            inputMonitoring: true,
            filesAndFolders: .denied
        )
        let multiAndBothAI = HomeAttentionBuilder.build(
            requiredPermissions: requiredWithLauncher,
            permissionSnapshot: multiMissing,
            meetingsEnabled: true,
            dictationEnabled: true,
            summaryTool: .claudeAPI,
            ollamaModel: nil,
            dictationPolishTool:.geminiAPI,
            hasKey: { _ in false },
            keyRejected: { _ in false },
            shellPaths: .inert,
            onDeviceAvailable: false,
            openWordReviewCount: 4,
            keepAwakeRemaining: " 25m "
        )
        XCTAssertEqual(multiAndBothAI, [
            HomeAttentionItem(kind: .missingPermissions(title: "Permissions needed")),
            HomeAttentionItem(kind: .missingAITool(title: "AI setup needed")),
            HomeAttentionItem(kind: .wordsToCheck(count: 4)),
            HomeAttentionItem(kind: .keepAwakeActive(remaining: "25m"))
        ])

        let summaryOnly = HomeAttentionBuilder.build(
            requiredPermissions: requiredWithLauncher,
            permissionSnapshot: healthy,
            meetingsEnabled: true,
            dictationEnabled: true,
            summaryTool: .claudeAPI,
            ollamaModel: nil,
            dictationPolishTool:.localOnly,
            hasKey: { _ in false },
            keyRejected: { _ in false },
            shellPaths: .inert,
            onDeviceAvailable: false,
            openWordReviewCount: 0,
            keepAwakeRemaining: nil
        )
        XCTAssertEqual(summaryOnly, [HomeAttentionItem(kind: .missingAITool(title: "Summary tool needed"))])

        let dictationOnly = HomeAttentionBuilder.build(
            requiredPermissions: requiredWithLauncher,
            permissionSnapshot: healthy,
            meetingsEnabled: true,
            dictationEnabled: true,
            summaryTool: .appleOnDevice,
            ollamaModel: nil,
            dictationPolishTool:.geminiAPI,
            hasKey: { $0 == .google },
            keyRejected: { $0 == .google },
            shellPaths: .inert,
            onDeviceAvailable: true,
            openWordReviewCount: 0,
            keepAwakeRemaining: nil
        )
        XCTAssertEqual(dictationOnly, [HomeAttentionItem(kind: .missingAITool(title: "Dictation polish needed"))])
    }

    func testRecentMeetingLoaderCoversCapWordReviewSumKnownWordsClosingAndPrecedence() throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var folders: [MeetingFolder] = []
        for index in 0..<6 {
            let name = String(format: "2026-12-%02d_10-00", 10 + index)
            let folder = MeetingFolder(url: tempDir.appendingPathComponent(name))
            try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
            try folder.saveDisplayTitle("Meeting \(index)")
            try "# Summary\nNotes.\n".write(to: folder.url(for: .summary), atomically: true, encoding: .utf8)
            try writeReviewQuestions([("Convio\(index)", "We met Convio\(index) today.")], to: folder)
            folders.append(folder)
        }

        let recordingFolder = folders[5]
        let processingFolder = folders[4]
        let initial = HomeRecentMeetingLoader.load(
            in: tempDir,
            knownWords: .empty,
            activeRecording: recordingFolder,
            processingMeetings: [processingFolder],
            calendar: calendar
        )

        XCTAssertEqual(initial.recent.count, HomeRecentMeetingLoader.limit)
        XCTAssertEqual(initial.openWordReviewCount, 6, "openWordReviewCount sums across all meetings beyond the 5-item cap")
        XCTAssertEqual(initial.recent[0].folder, recordingFolder)
        XCTAssertEqual(initial.recent[0].status, .recording)
        XCTAssertEqual(initial.recent[1].folder, processingFolder)
        XCTAssertEqual(initial.recent[1].status, .processing)
        XCTAssertEqual(initial.recent[2].status, .wordsToCheck(1))

        let known = KnownWordsList(markdown: """
            # Known words
            - Convio3 → **Konvio3** ✓
            - Convio0 → **Konvio0** ✓
            """)
        let afterKnown = HomeRecentMeetingLoader.load(
            in: tempDir,
            knownWords: known,
            activeRecording: nil,
            processingMeetings: [],
            calendar: calendar
        )
        XCTAssertEqual(afterKnown.openWordReviewCount, 4)
        XCTAssertEqual(afterKnown.recent.first { $0.folder == folders[3] }?.status, .summarized)
    }

    func testHomeFormattingBoundariesAndRecencyGroups() {
        let exact15m = makeOccurrence(item: "exact", title: "Exact", minutesFromNow: 15, durationMinutes: 30)
        XCTAssertTrue(HomeFormatting.isImminent(exact15m, now: baseNow))

        let over15m = CalendarOccurrence(
            id: .init(calendar: "work", item: "over", originalOccurrence: baseNow.addingTimeInterval(15 * 60 + 1)),
            title: "Over",
            start: baseNow.addingTimeInterval(15 * 60 + 1),
            end: baseNow.addingTimeInterval(45 * 60),
            videoLink: false,
            seriesID: nil
        )
        XCTAssertFalse(HomeFormatting.isImminent(over15m, now: baseNow))

        XCTAssertNil(HomeFormatting.relativeCountdown(until: baseNow, now: baseNow))
        XCTAssertNil(HomeFormatting.relativeCountdown(until: baseNow.addingTimeInterval(-10), now: baseNow))
        XCTAssertEqual(HomeFormatting.relativeCountdown(until: baseNow.addingTimeInterval(1), now: baseNow), "in 1m")
        XCTAssertEqual(HomeFormatting.relativeCountdown(until: baseNow.addingTimeInterval(60), now: baseNow), "in 1m")
        XCTAssertEqual(HomeFormatting.relativeCountdown(until: baseNow.addingTimeInterval(61), now: baseNow), "in 2m")
        XCTAssertEqual(HomeFormatting.relativeCountdown(until: baseNow.addingTimeInterval(3600), now: baseNow), "in 1h")
        XCTAssertEqual(HomeFormatting.relativeCountdown(until: baseNow.addingTimeInterval(3660), now: baseNow), "in 1h 1m")

        XCTAssertEqual(HomeFormatting.recencyGroup(for: baseNow.addingTimeInterval(-3600), now: baseNow, calendar: calendar), .today)
        XCTAssertEqual(HomeFormatting.recencyGroup(for: calendar.date(byAdding: .day, value: -1, to: baseNow), now: baseNow, calendar: calendar), .yesterday)
        XCTAssertEqual(HomeFormatting.recencyGroup(for: calendar.date(byAdding: .day, value: -4, to: baseNow), now: baseNow, calendar: calendar), .thisWeek)
        XCTAssertEqual(HomeFormatting.recencyGroup(for: calendar.date(byAdding: .day, value: -10, to: baseNow), now: baseNow, calendar: calendar), .earlier)
        XCTAssertEqual(HomeFormatting.recencyGroup(for: nil, now: baseNow, calendar: calendar), .earlier)

        XCTAssertEqual(HomeFormatting.eventMetadata(exact15m, calendar: calendar, hasPrepNotes: true), "14:05 – 14:35 · Prep notes")
        XCTAssertEqual(HomeFormatting.eventMetadata(exact15m, hasPrepNotes: true), "Prep notes")
    }

    func testPrepSheetExcludesCheckedOffActionItemsFromBriefAndPersistsNotesOnEdit() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let lastFolder = MeetingFolder(url: tempDir.appendingPathComponent("2026-12-13_14-00"))
        try FileManager.default.createDirectory(at: lastFolder.url, withIntermediateDirectories: true)
        let summaryMarkdown = """
            ## Summary
            Discussed rollout plan.

            ## Action items
            - [ ] **Aino**: Share updated timeline
            - [ ] **Me**: Finalize launch notes
            """
        try summaryMarkdown.write(to: lastFolder.url(for: .summary), atomically: true, encoding: .utf8)

        let parsedItems = MeetingActionItems.parse(
            markdown: summaryMarkdown,
            meeting: lastFolder,
            meetingTitle: "Weekly Product Sync",
            meetingStart: calendar.date(byAdding: .day, value: -7, to: baseNow),
            overrides: [:]
        )
        let docURL = tempDir.appendingPathComponent("roadmap.md")
        let occurrence = makeOccurrence(item: "sync", title: "Weekly Product Sync", minutesFromNow: 10, durationMinutes: 30, videoLink: true, seriesID: "series-sync")

        let context = MeetingPrepContext(
            lastMeeting: PreviousMeetingPrep(
                folder: lastFolder,
                title: "Weekly Product Sync",
                date: calendar.date(byAdding: .day, value: -7, to: baseNow),
                summaryExcerpt: "Discussed rollout plan.",
                openActionItems: parsedItems,
                carriedOverItems: [CarriedOverActionItem(owner: "Mikko", task: "Review docs")]
            ),
            relatedDocs: [
                PrepRelatedDoc(vaultName: "Docs", relativePath: "roadmap.md", excerpt: "Q1 milestones", fileURL: docURL),
                PrepRelatedDoc(vaultName: "Docs", relativePath: "no-link.md", excerpt: "Unlinked note", fileURL: nil)
            ]
        )

        var autoRecordChanges: [Bool] = []
        var savedNotes: [String] = []
        var openedURLs: [URL] = []
        var dismissedCount = 0

        let generator = RecordingPrepBriefGenerator(outcome: .generated("- Follow up on launch notes"))

        let sheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: baseNow,
            calendar: calendar,
            isAutoRecordEnabled: false,
            initialNotes: "Existing draft",
            summaryTool: .claude,
            summaryEngines: { [.cli(.claude)] },
            loadContext: { context },
            briefGenerator: generator,
            saveDebounce: .zero,
            onSetAutoRecord: { autoRecordChanges.append($0) },
            onSaveNotes: { savedNotes.append($0) },
            openURL: { openedURLs.append($0) },
            onOpenMeeting: { _ in },
            onDismiss: { _ in dismissedCount += 1 }
        )

        await sheet.loadTask?.value
        XCTAssertFalse(sheet.isLoadingContext)
        XCTAssertEqual(generator.contexts.count, 0, "AI Prep Brief never runs automatically on open")
        XCTAssertTrue(savedNotes.isEmpty, "untouched prep notes never write")

        let allButtons = visibleButtons(in: try XCTUnwrap(sheet.window?.contentView))
        for button in allButtons {
            XCTAssertEqual(button.keyEquivalent, "", "\(button.title) must not bind a window-local key equivalent")
        }

        sheet.autoRecordSwitch.state = .on
        _ = sheet.autoRecordSwitch.sendAction(sheet.autoRecordSwitch.action, to: sheet.autoRecordSwitch.target)
        XCTAssertEqual(autoRecordChanges, [true])

        let firstCheckbox = try XCTUnwrap(sheet.actionCheckboxes.first?.button)
        firstCheckbox.state = .on
        _ = firstCheckbox.sendAction(firstCheckbox.action, to: firstCheckbox.target)
        XCTAssertEqual(MeetingActionItemStateStore.readOverrides(for: lastFolder)[parsedItems[0].key], true)

        let linkedDoc = try XCTUnwrap(sheet.relatedDocButtons.first?.button)
        linkedDoc.performClick(nil)
        XCTAssertEqual(openedURLs, [docURL])
        XCTAssertTrue(linkedDoc.accessibilityLabel()?.contains("Open document") == true)

        let unlinkedDoc = try XCTUnwrap(sheet.relatedDocButtons.last?.button)
        XCTAssertFalse(unlinkedDoc.isEnabled)
        XCTAssertFalse(unlinkedDoc.accessibilityLabel()?.contains("Open document") == true)

        await sheet.startBriefGeneration()?.value
        XCTAssertEqual(generator.contexts.count, 1)
        let sentKeys = generator.contexts[0].lastMeeting?.openActionItems.map(\.key)
        XCTAssertEqual(sentKeys, [parsedItems[1].key], "checked-off action items must be excluded from AI Prep Brief")
        XCTAssertFalse(sheet.briefResultLabel.isHidden)
        XCTAssertTrue(sheet.briefResultLabel.stringValue.contains("Follow up on launch notes"))

        sheet.notesTextView.string = "Updated agenda notes"
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.notesTextView))
        XCTAssertEqual(savedNotes, ["Updated agenda notes"])

        sheet.doneButton.performClick(nil)
        XCTAssertEqual(savedNotes, ["Updated agenda notes"], "already-flushed notes must not double-save on dismiss")
        XCTAssertEqual(dismissedCount, 1)
    }

    func testPrepSheetDraftBriefAwaitsInFlightLoadTask() async throws {
        let occurrence = makeOccurrence(item: "race", title: "Weekly Sync", minutesFromNow: 15, durationMinutes: 30, seriesID: "s1")
        let lastFolder = MeetingFolder(url: tempDir.appendingPathComponent("2026-12-13_14-00"))
        let loadedContext = MeetingPrepContext(
            lastMeeting: PreviousMeetingPrep(
                folder: lastFolder,
                title: "Weekly Sync",
                date: calendar.date(byAdding: .day, value: -7, to: baseNow),
                summaryExcerpt: "Prior context loaded asynchronously.",
                openActionItems: []
            ),
            relatedDocs: []
        )

        var resumeLoad: CheckedContinuation<MeetingPrepContext, Never>?
        let generator = RecordingPrepBriefGenerator(outcome: .generated("- Grounded in loaded context"))
        let sheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: baseNow,
            calendar: calendar,
            isAutoRecordEnabled: false,
            initialNotes: "",
            summaryTool: .claude,
            summaryEngines: { [.cli(.claude)] },
            loadContext: {
                await withCheckedContinuation { continuation in
                    resumeLoad = continuation
                }
            },
            briefGenerator: generator,
            saveDebounce: .zero,
            onSetAutoRecord: { _ in },
            onSaveNotes: { _ in },
            openURL: { _ in },
            onOpenMeeting: { _ in },
            onDismiss: { _ in }
        )

        await Task.yield()
        XCTAssertTrue(sheet.isLoadingContext)
        let briefTask = try XCTUnwrap(sheet.startBriefGeneration())
        await Task.yield()
        XCTAssertEqual(generator.contexts.count, 0, "Write Brief must wait for loadTask before calling generator")

        resumeLoad?.resume(returning: loadedContext)
        await briefTask.value

        XCTAssertEqual(generator.contexts.count, 1)
        XCTAssertEqual(generator.contexts[0].lastMeeting?.summaryExcerpt, "Prior context loaded asynchronously.")
    }

    func testPrepSheetDebouncesNotesUntilDismissAndRevertsActionItemOnError() async throws {
        let occurrence = makeOccurrence(item: "debounce", title: "Sync", minutesFromNow: 20, durationMinutes: 30)
        let lastFolder = MeetingFolder(url: tempDir.appendingPathComponent("2026-12-13_14-00"))
        let item = MeetingActionItem(
            meeting: lastFolder,
            meetingTitle: "Sync",
            meetingStart: baseNow,
            key: "a1",
            owner: "Aino",
            task: "Send deck",
            summaryDone: false,
            isDone: false
        )
        let context = MeetingPrepContext(
            lastMeeting: PreviousMeetingPrep(
                folder: lastFolder,
                title: "Sync",
                date: baseNow,
                summaryExcerpt: "Excerpt",
                openActionItems: [item]
            ),
            relatedDocs: []
        )

        var savedNotes: [String] = []
        var openedMeetings: [MeetingFolder] = []
        var dismissedCount = 0
        let generator = RecordingPrepBriefGenerator(outcome: .generated("- Bullet"))

        let sheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: baseNow,
            calendar: calendar,
            isAutoRecordEnabled: false,
            initialNotes: "",
            summaryTool: .claude,
            summaryEngines: { [.cli(.claude)] },
            loadContext: { context },
            briefGenerator: generator,
            saveDebounce: .seconds(60),
            onSetAutoRecord: { _ in },
            onSaveNotes: { savedNotes.append($0) },
            toggleActionItem: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            openURL: { _ in },
            onOpenMeeting: { openedMeetings.append($0) },
            onDismiss: { _ in dismissedCount += 1 }
        )
        await sheet.loadTask?.value

        let checkbox = try XCTUnwrap(sheet.actionCheckboxes.first?.button)
        checkbox.state = .on
        _ = checkbox.sendAction(checkbox.action, to: checkbox.target)
        XCTAssertEqual(checkbox.state, .off, "failed persistence must revert checkbox state")
        XCTAssertFalse(sheet.actionItemErrorLabel.isHidden, "failed persistence must tell the user")

        await sheet.startBriefGeneration()?.value
        XCTAssertEqual(generator.contexts.first?.lastMeeting?.openActionItems.map(\.key), ["a1"])

        sheet.notesTextView.string = "Draft 1"
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.notesTextView))
        sheet.notesTextView.string = "Draft 2"
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.notesTextView))
        XCTAssertTrue(savedNotes.isEmpty, "debounced save must not fire immediately on each keystroke")

        let openFullNotes = try XCTUnwrap(sheet.openFullNotesButton)
        openFullNotes.performClick(nil)
        XCTAssertEqual(savedNotes, ["Draft 2"], "dismissing flushes the pending debounced draft once")
        XCTAssertEqual(openedMeetings, [lastFolder])
        XCTAssertEqual(dismissedCount, 1)
    }

    func testPrepSheetHandlesFailedCancelledAppleOnDeviceAndEscapeDismiss() async {
        let occurrence = makeOccurrence(item: "states", title: "Standup", minutesFromNow: 30, durationMinutes: 15)
        var saveCount = 0
        var dismissed = 0

        let onDeviceSheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: baseNow,
            calendar: calendar,
            isAutoRecordEnabled: false,
            initialNotes: "Untouched",
            summaryTool: .appleOnDevice,
            summaryEngines: { [.appleOnDevice] },
            loadContext: { .empty },
            briefGenerator: RecordingPrepBriefGenerator(outcome: .generated("- Unused")),
            saveDebounce: .zero,
            onSetAutoRecord: { _ in },
            onSaveNotes: { _ in saveCount += 1 },
            openURL: { _ in },
            onOpenMeeting: { _ in },
            onDismiss: { _ in dismissed += 1 }
        )
        await onDeviceSheet.loadTask?.value
        XCTAssertFalse(onDeviceSheet.draftBriefButton.isEnabled)
        XCTAssertFalse(onDeviceSheet.briefErrorLabel.isHidden)
        XCTAssertNil(onDeviceSheet.startBriefGeneration())
        onDeviceSheet.cancelOperation(nil)
        XCTAssertEqual(dismissed, 1)
        XCTAssertEqual(saveCount, 0, "dismissing without edits never writes prep notes")

        let failedSheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: baseNow,
            calendar: calendar,
            isAutoRecordEnabled: false,
            initialNotes: "",
            summaryTool: .claude,
            summaryEngines: { [.cli(.claude)] },
            loadContext: { .empty },
            briefGenerator: RecordingPrepBriefGenerator(outcome: .failed([SummaryFailure(engine: .cli(.claude), reason: .timedOut)])),
            saveDebounce: .zero,
            onSetAutoRecord: { _ in },
            onSaveNotes: { _ in },
            openURL: { _ in },
            onOpenMeeting: { _ in },
            onDismiss: { _ in }
        )
        await failedSheet.loadTask?.value
        await failedSheet.startBriefGeneration()?.value
        XCTAssertFalse(failedSheet.briefErrorLabel.isHidden)
        XCTAssertTrue(failedSheet.briefResultLabel.isHidden)

        let cancelledSheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: baseNow,
            calendar: calendar,
            isAutoRecordEnabled: false,
            initialNotes: "",
            summaryTool: .claude,
            summaryEngines: { [.cli(.claude)] },
            loadContext: { .empty },
            briefGenerator: RecordingPrepBriefGenerator(outcome: .cancelled),
            saveDebounce: .zero,
            onSetAutoRecord: { _ in },
            onSaveNotes: { _ in },
            openURL: { _ in },
            onOpenMeeting: { _ in },
            onDismiss: { _ in }
        )
        await cancelledSheet.loadTask?.value
        await cancelledSheet.startBriefGeneration()?.value
        XCTAssertTrue(cancelledSheet.briefErrorLabel.isHidden)
        XCTAssertTrue(cancelledSheet.briefResultLabel.isHidden)
    }

    func testRenderKeepsKeyboardFocusOnTheSameControlAndRebuildsNothingForAnEqualSnapshot() throws {
        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let first = makeOccurrence(item: "first", title: "Planning", minutesFromNow: 40, durationMinutes: 30)
        let second = makeOccurrence(item: "second", title: "Retro", minutesFromNow: 90, durationMinutes: 30)
        var snapshot = HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            upcomingMeetings: [first, second].map { HomeUpcomingMeeting(occurrence: $0, isAutoRecordEnabled: false) },
            quickActions: [HomeQuickAction(kind: .keepAwake(activeRemaining: "2m"))]
        )
        func button(_ label: String) throws -> NSButton {
            try XCTUnwrap(visibleButtons(in: view).first { $0.accessibilityLabel() == label }, label)
        }
        view.render(snapshot)

        let prep = try button("Prep for Retro")
        window.makeFirstResponder(prep)
        view.render(snapshot)
        XCTAssertTrue(window.firstResponder === prep, "an equal snapshot rebuilds nothing")

        // The next minute, and the first meeting ended: the same button is now in another row.
        snapshot.now = baseNow.addingTimeInterval(60)
        snapshot.upcomingMeetings.removeFirst()
        view.render(snapshot)
        XCTAssertTrue(window.firstResponder === (try button("Prep for Retro")))

        // The title of this button changes each minute.
        window.makeFirstResponder(try button("Keep Awake, 2m remaining. Turn off."))
        snapshot.quickActions = [HomeQuickAction(kind: .keepAwake(activeRemaining: "1m"))]
        view.render(snapshot)
        XCTAssertTrue(window.firstResponder === (try button("Keep Awake, 1m remaining. Turn off.")))
    }

    func testHomeWaitsForTheFirstReadAndTellsAnUnreadableFolderFromAnEmptyOne() async throws {
        for (root, expected) in [(tempDir!, HomeRecentMeetingsState.loaded), (try makeUnreadableDirectory(), .unreadable)] {
            let suite = "HomeCoordinatorFirstRead-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
            settings.meetingsFolder = root
            let controller = WorkspaceWindowController(services: makeViewerServices(), activation: .fake(),
                                                       present: { _ in }, presentSheet: { _, _ in })
            defer { controller.close() }
            let coordinator = HomeCoordinator(
                settings: settings,
                apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
                shellPaths: .inert,
                workspaceWindow: controller,
                onOpenSettingsPage: { _ in },
                prepNotesStore: MeetingPrepNotesStore(url: tempDir.appendingPathComponent("prep.json")),
                prepBriefGenerator: InertMeetingPrepBriefGenerator(),
                services: makeCoordinatorServices(),
                now: { self.baseNow },
                calendar: { self.calendar },
                scheduleTimer: { _, _, _ in {} }
            )
            defer { coordinator.shutDown() }

            coordinator.refresh(reloadMeetings: true)
            XCTAssertEqual(controller.homeView.snapshot.recentMeetingsState, .loading)
            await coordinator.recentLoadTask?.value
            XCTAssertEqual(controller.homeView.snapshot.recentMeetingsState, expected)
        }
    }

    func testRecentMeetingsShowsNothingWhileLoadingAndASettingsButtonForAnUnreadableFolder() throws {
        let view = HomeView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        var openedMeetingsSettings = 0
        view.actions.onOpenMeetingsSettings = { openedMeetingsSettings += 1 }
        func render(_ state: HomeRecentMeetingsState) {
            view.render(HomeSnapshot(now: baseNow, calendar: calendar, calendarAccess: .full, recentMeetingsState: state))
        }

        render(.loading)
        let loadingText = visibleText(in: view)
        render(.loaded)
        let emptyText = Set(visibleText(in: view))
        XCTAssertTrue(emptyText.isStrictSuperset(of: loadingText), "loading shows no card")

        render(.unreadable)
        XCTAssertNotEqual(Set(visibleText(in: view)), emptyText)
        try XCTUnwrap(view.controls.last as? NSButton).performClick(nil)
        XCTAssertEqual(openedMeetingsSettings, 1)
    }

    func testHomeCoordinatorMinuteTickerAndPrepNotesFlipGating() throws {
        let suite = "HomeCoordinatorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsFolder = tempDir
        let apiKeys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })
        var isVisible = false
        let controller = WorkspaceWindowController(
            services: makeViewerServices(),
            activation: .fake(),
            present: { _ in isVisible = true },
            presentSheet: { _, _ in },
            isWindowVisible: { _ in isVisible }
        )
        defer { controller.close() }

        var currentNow = baseNow!
        var scheduledTick: (@MainActor () -> Void)?
        var scheduledFireDate: Date?
        var cancelledTimers = 0
        var openedSettingsPages: [SettingsPage] = []
        let occurrence = makeOccurrence(item: "tick", title: "Standup", minutesFromNow: 16, durationMinutes: 30)
        let notesStore = MeetingPrepNotesStore(
            url: tempDir.appendingPathComponent("prep.json"),
            now: { currentNow }
        )

        let coordinator = HomeCoordinator(
            settings: settings,
            apiKeys: apiKeys,
            shellPaths: .inert,
            workspaceWindow: controller,
            onOpenSettingsPage: { openedSettingsPages.append($0) },
            prepNotesStore: notesStore,
            prepBriefGenerator: InertMeetingPrepBriefGenerator(),
            services: makeCoordinatorServices(upcomingOccurrences: { [occurrence] }),
            now: { currentNow },
            calendar: { self.calendar },
            scheduleTimer: { fireDate, _, callback in
                scheduledFireDate = fireDate
                scheduledTick = callback
                return { cancelledTimers += 1 }
            },
            prepSheetSaveDebounce: .zero
        )
        coordinator.start()
        defer { coordinator.shutDown() }

        controller.show(.home)
        XCTAssertTrue(coordinator.isHomeVisible)
        XCTAssertEqual(scheduledFireDate, HomeCoordinator.nextMinuteBoundary(after: baseNow))
        XCTAssertFalse(HomeFormatting.isImminent(occurrence, now: controller.homeView.snapshot.now))

        currentNow = baseNow.addingTimeInterval(60)
        scheduledTick?()
        XCTAssertEqual(controller.homeView.snapshot.now, currentNow)
        XCTAssertTrue(HomeFormatting.isImminent(occurrence, now: controller.homeView.snapshot.now))

        var homeRenderCount = 0
        let existingControlsChanged = controller.homeView.onControlsChanged
        controller.homeView.onControlsChanged = {
            homeRenderCount += 1
            existingControlsChanged?()
        }
        coordinator.openPrepSheet(for: occurrence)
        let sheet = try XCTUnwrap(controller.prepSheet)
        sheet.notesTextView.string = "A"
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.notesTextView))
        XCTAssertEqual(homeRenderCount, 1, "flipping hasNotes from false to true re-renders Home")
        XCTAssertTrue(controller.homeView.snapshot.upcomingMeetings.first?.hasPrepNotes == true)

        sheet.notesTextView.string = "AB"
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.notesTextView))
        XCTAssertEqual(homeRenderCount, 1, "editing non-empty notes without flipping hasNotes must not rebuild Home")

        sheet.notesTextView.string = "   "
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.notesTextView))
        XCTAssertEqual(homeRenderCount, 2, "clearing notes back to empty re-renders Home")
        XCTAssertTrue(controller.homeView.snapshot.upcomingMeetings.first?.hasPrepNotes == false)
        sheet.dismiss()

        controller.homeActions.onOpenAI()
        XCTAssertEqual(openedSettingsPages, [.ai])

        controller.selectTab(.ask)
        XCTAssertFalse(coordinator.isHomeVisible)
        XCTAssertEqual(cancelledTimers, 1, "switching away from Home stops the minute ticker immediately")
    }

    func testHomeAsksForASummaryToolUntilAnOllamaModelIsChosen() throws {
        let suite = "HomeCoordinatorOllama-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsFolder = tempDir
        settings.summaryTool = .ollama
        settings.dictationPolishTool = .localOnly

        let controller = WorkspaceWindowController(services: makeViewerServices(), activation: .fake(),
                                                   present: { _ in }, presentSheet: { _, _ in })
        defer { controller.close() }
        let coordinator = HomeCoordinator(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            shellPaths: .inert,
            workspaceWindow: controller,
            onOpenSettingsPage: { _ in },
            prepNotesStore: MeetingPrepNotesStore(url: tempDir.appendingPathComponent("prep.json")),
            prepBriefGenerator: InertMeetingPrepBriefGenerator(),
            services: makeCoordinatorServices(),
            now: { self.baseNow },
            calendar: { self.calendar },
            scheduleTimer: { _, _, _ in {} },
            prepSheetSaveDebounce: .zero
        )
        coordinator.start()
        defer { coordinator.shutDown() }
        let warning = HomeAttentionItem(kind: .missingAITool(title: "Summary tool needed"))

        controller.show(.home)
        XCTAssertTrue(controller.homeView.snapshot.attentionItems.contains(warning))

        // The AI page is in the same window, so Home shows again after a choice there.
        settings.ollamaModel = "llama3.1:8b"
        controller.show(.home)
        XCTAssertFalse(controller.homeView.snapshot.attentionItems.contains(warning))
    }

    func testHomeCoordinatorRetriesUnreadableAPIKeysWhenWorkspaceOpensOnHome() async throws {
        let suite = "HomeCoordinatorKeyRetryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsFolder = tempDir
        settings.meetingsEnabled = true
        settings.summaryTool = .claudeAPI

        let store = ToggleableFailureKeyStore([.anthropic: "sk-ant-test"])
        store.setFailing([.anthropic])
        let apiKeys = APIKeys(store: store, check: { _, _ in })
        await apiKeys.load()
        XCTAssertEqual(apiKeys.unreadable, [.anthropic])
        XCTAssertEqual(apiKeys.saved, [])

        let controller = WorkspaceWindowController(
            services: makeViewerServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        let coordinator = HomeCoordinator(
            settings: settings,
            apiKeys: apiKeys,
            shellPaths: .inert,
            workspaceWindow: controller,
            onOpenSettingsPage: { _ in },
            prepNotesStore: MeetingPrepNotesStore(url: tempDir.appendingPathComponent("prep.json")),
            prepBriefGenerator: InertMeetingPrepBriefGenerator(),
            services: makeCoordinatorServices(summaryEngines: { [] }),
            now: { self.baseNow },
            calendar: { self.calendar },
            scheduleTimer: { _, _, _ in {} },
            prepSheetSaveDebounce: .zero
        )
        coordinator.start()
        defer { coordinator.shutDown() }

        store.setFailing([])
        controller.show(.home)
        await coordinator.keyRetryTask?.value

        XCTAssertEqual(apiKeys.unreadable, [])
        XCTAssertEqual(apiKeys.saved, [.anthropic])
        XCTAssertFalse(controller.homeView.snapshot.attentionItems.contains {
            if case .missingAITool = $0.kind { return true }
            return false
        })
    }

    func testHomeCoordinatorOnMeetingFiledSurvivesInFlightFiledLoadRace() async throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let folder = try MeetingFolder.create(in: tempDir, startingAt: baseNow.addingTimeInterval(-3600))
        try folder.saveDisplayTitle("Race Sync")
        try folder.write("## Summary\nDone.\n", to: .summary)

        let suite = "HomeCoordinatorFiledRace-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsFolder = tempDir
        let profile = KnowledgeBaseProfile(name: "Team Docs", kind: .localFolder(path: tempDir.path), isEnabled: true)
        settings.knowledgeBases = [profile]

        let controller = WorkspaceWindowController(
            services: makeViewerServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        let gate = GatedFilingLookupStore(profile: profile)
        let coordinator = HomeCoordinator(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            shellPaths: .inert,
            workspaceWindow: controller,
            onOpenSettingsPage: { _ in },
            prepNotesStore: MeetingPrepNotesStore(url: tempDir.appendingPathComponent("prep.json")),
            prepBriefGenerator: InertMeetingPrepBriefGenerator(),
            services: makeCoordinatorServices(knowledgeBaseStore: { _ in gate }),
            now: { self.baseNow },
            calendar: { self.calendar },
            scheduleTimer: { _, _, _ in {} },
            prepSheetSaveDebounce: .zero
        )
        coordinator.start()
        defer { coordinator.shutDown() }

        coordinator.refresh(reloadMeetings: true)
        await coordinator.recentLoadTask?.value
        await gate.waitForLookupStart()

        // User files the meeting while the initial KB scan is still in flight.
        controller.onMeetingFiled?(folder, profile)
        XCTAssertEqual(controller.homeView.snapshot.recentMeetings.first?.filedInKnowledgeBases, ["Team Docs"])

        // Stale scan completes with empty duplicates — must not wipe out the locally filed badge.
        gate.finish(with: [])
        await coordinator.filedLoadTask?.value
        XCTAssertEqual(controller.homeView.snapshot.recentMeetings.first?.filedInKnowledgeBases, ["Team Docs"])
    }

    func testHomeCoordinatorDictationHintReflectsCustomShortcutAndUnbound() throws {
        let suite = "HomeCoordinatorDictationHint-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsEnabled = false
        settings.dictationEnabled = true
        settings.dictationKeyMode = .carbon

        let controller = WorkspaceWindowController(
            services: makeViewerServices(),
            activation: .fake(),
            present: { _ in },
            presentSheet: { _, _ in }
        )
        defer { controller.close() }

        let coordinator = HomeCoordinator(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            shellPaths: .inert,
            workspaceWindow: controller,
            onOpenSettingsPage: { _ in },
            prepNotesStore: MeetingPrepNotesStore(url: tempDir.appendingPathComponent("prep.json")),
            prepBriefGenerator: InertMeetingPrepBriefGenerator(),
            services: makeCoordinatorServices(),
            now: { self.baseNow },
            calendar: { self.calendar },
            scheduleTimer: { _, _, _ in {} },
            prepSheetSaveDebounce: .zero
        )
        coordinator.start()
        defer { coordinator.shutDown() }

        let custom = KeyCombination(keyCode: 2, modifiers: KeyCombination.carbonModifiers(from: [.command, .shift]))
        XCTAssertNil(settings.setKeyCombination(custom, for: .dictation))
        coordinator.renderSnapshot()
        XCTAssertEqual(controller.homeView.snapshot.dictationHint, "Hold \(custom.compactLabel) to dictate")

        settings.unbindShortcut(.dictation)
        coordinator.renderSnapshot()
        XCTAssertNil(controller.homeView.snapshot.dictationHint)
    }

    /// Run with:
    ///   just snapshots home /tmp/home-snapshots
    /// or:
    ///   TEST_RUNNER_MYSLI_HOME_SNAPSHOTS=/tmp/home-snapshots xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/HomeViewTests/testWritesHomeAndPrepPictures
    func testWritesHomeAndPrepPictures() async throws {
        let folder = try pictureFolder(
            "MYSLI_HOME_SNAPSHOTS",
            skipMessage: "Set MYSLI_HOME_SNAPSHOTS to write Home and Meeting Prep pictures"
        )

        let imminent = makeOccurrence(item: "sync", title: "Weekly Product Sync", minutesFromNow: 8, durationMinutes: 30, videoLink: true, seriesID: "series-sync")
        let later1 = makeOccurrence(item: "design", title: "Design Critique — Home & Prep", minutesFromNow: 70, durationMinutes: 45, videoLink: true)
        let later2 = makeOccurrence(item: "1on1", title: "1:1 with Aino", minutesFromNow: 160, durationMinutes: 30, seriesID: "series-1on1")
        let recent = [
            HomeRecentMeeting(
                folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-20_10-00")),
                title: "Morning Standup",
                date: calendar.date(byAdding: .hour, value: -3, to: baseNow),
                status: .summarized,
                filedInKnowledgeBases: ["Product Docs"]
            ),
            HomeRecentMeeting(
                folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-19_15-30")),
                title: "Architecture Review",
                date: calendar.date(byAdding: .day, value: -1, to: baseNow),
                status: .wordsToCheck(2)
            ),
            HomeRecentMeeting(
                folder: MeetingFolder(url: tempDir.appendingPathComponent("2026-12-17_11-00")),
                title: "Vendor Security Sync",
                date: calendar.date(byAdding: .day, value: -3, to: baseNow),
                status: .summarized
            )
        ]

        let normalSnapshot = HomeSnapshot(
            now: baseNow,
            calendar: calendar,
            calendarAccess: .full,
            upcomingMeetings: [
                HomeUpcomingMeeting(occurrence: imminent, isAutoRecordEnabled: false, hasPrepNotes: true),
                HomeUpcomingMeeting(occurrence: later1, isAutoRecordEnabled: true),
                HomeUpcomingMeeting(occurrence: later2, isAutoRecordEnabled: false)
            ],
            recentMeetings: recent,
            attentionItems: [],
            lastDictationText: "Let's ship the native Home page and Meeting Prep sheet after verification.",
            canAsk: true,
            hasAskKnowledgeBases: true,
            canSendToKnowledgeBase: true,
            quickActions: HomeQuickActionsBuilder.build(
                meetingsEnabled: true,
                isRecording: false,
                keepAwakeEnabled: true,
                keepAwakeRemaining: nil,
                screenshotsEnabled: true,
                clipboardEnabled: true,
                launcherEnabled: true
            )
        )

        try writeHomeWindowSnapshot(normalSnapshot, named: "home-normal", appearances: [("light", .aqua), ("dark", .darkAqua)], in: folder)

        var attentionSnapshot = normalSnapshot
        attentionSnapshot.attentionItems = [
            HomeAttentionItem(kind: .missingPermissions(title: "Screen Recording needed")),
            HomeAttentionItem(kind: .missingAITool(title: "Summary tool needed")),
            HomeAttentionItem(kind: .wordsToCheck(count: 2))
        ]
        attentionSnapshot.quickActions = HomeQuickActionsBuilder.build(
            meetingsEnabled: true,
            isRecording: false,
            keepAwakeEnabled: true,
            keepAwakeRemaining: "45m",
            screenshotsEnabled: true,
            clipboardEnabled: true,
            launcherEnabled: true
        )
        try writeHomeWindowSnapshot(attentionSnapshot, named: "home-attention", appearances: [("light", .aqua), ("dark", .darkAqua)], in: folder)

        for (name, state) in [("home-loading", HomeRecentMeetingsState.loading), ("home-unreadable-folder", .unreadable)] {
            var snapshot = normalSnapshot
            snapshot.recentMeetings = []
            snapshot.recentMeetingsState = state
            try writeHomeWindowSnapshot(snapshot, named: name, appearances: [("light", .aqua), ("dark", .darkAqua)], in: folder)
        }

        var recordingSnapshot = normalSnapshot
        recordingSnapshot.liveRecording = HomeLiveRecording(title: "AA Daily & Backlog refinement", isPaused: false)
        recordingSnapshot.quickActions = HomeQuickActionsBuilder.build(
            meetingsEnabled: true,
            isRecording: true,
            keepAwakeEnabled: true,
            keepAwakeRemaining: nil,
            screenshotsEnabled: true,
            clipboardEnabled: true,
            launcherEnabled: true
        )
        try writeHomeWindowSnapshot(recordingSnapshot, named: "home-recording", appearances: [("light", .aqua), ("dark", .darkAqua)], in: folder)

        let lastFolder = recent[0].folder
        let prepContext = MeetingPrepContext(
            lastMeeting: PreviousMeetingPrep(
                folder: lastFolder,
                title: "Weekly Product Sync",
                date: calendar.date(byAdding: .day, value: -7, to: baseNow),
                summaryExcerpt: "Agreed to ship the native Home hub with Meeting Prep first, keeping everything local unless Write Brief is clicked.",
                openActionItems: [
                    MeetingActionItem(
                        meeting: lastFolder,
                        meetingTitle: "Weekly Product Sync",
                        meetingStart: calendar.date(byAdding: .day, value: -7, to: baseNow),
                        key: "k1",
                        owner: "Aino",
                        task: "Share updated rollout schedule before Tuesday",
                        summaryDone: false,
                        isDone: false
                    ),
                    MeetingActionItem(
                        meeting: lastFolder,
                        meetingTitle: "Weekly Product Sync",
                        meetingStart: calendar.date(byAdding: .day, value: -7, to: baseNow),
                        key: "k2",
                        owner: "Me",
                        task: "Verify per-meeting Auto-record with calendar reminders",
                        summaryDone: false,
                        isDone: false
                    )
                ],
                carriedOverItems: [CarriedOverActionItem(owner: "Mikko", task: "Confirm onboarding copy")]
            ),
            relatedDocs: [
                PrepRelatedDoc(
                    vaultName: "Product Docs",
                    relativePath: "roadmap/home-page.md",
                    excerpt: "Home surfaces upcoming calls, per-meeting Auto-record, and recent summaries without idle status badges.",
                    fileURL: tempDir.appendingPathComponent("home-page.md")
                )
            ]
        )

        let sheet = MeetingPrepSheetController(
            occurrence: imminent,
            now: baseNow,
            calendar: calendar,
            isAutoRecordEnabled: true,
            initialNotes: "Confirm rollout checklist and release notes.",
            summaryTool: .claude,
            summaryEngines: { [.cli(.claude)] },
            loadContext: { prepContext },
            briefGenerator: RecordingPrepBriefGenerator(outcome: .generated("- Follow up with Aino on rollout schedule.\n- Confirm Mikko's onboarding copy.")),
            saveDebounce: .zero,
            onSetAutoRecord: { _ in },
            onSaveNotes: { _ in },
            toggleActionItem: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            openURL: { _ in },
            onOpenMeeting: { _ in },
            onDismiss: { _ in }
        )
        await sheet.loadTask?.value
        await sheet.startBriefGeneration()?.value
        let sheetContent = try XCTUnwrap(sheet.window?.contentView)
        sheetContent.frame = NSRect(x: 0, y: 0, width: 600, height: 820)
        sheetContent.layoutSubtreeIfNeeded()
        try writePictures(of: sheetContent, named: "prep-sheet", in: folder)

        try XCTUnwrap(sheet.actionCheckboxes.first?.button).performClick(nil)
        sheetContent.layoutSubtreeIfNeeded()
        try writePictures(of: sheetContent, named: "prep-sheet-save-failed", in: folder)
    }

    private func writeHomeWindowSnapshot(_ snapshot: HomeSnapshot,
                                         named name: String,
                                         appearances: [(String, NSAppearance.Name)],
                                         in folder: URL) throws {
        let controller = WorkspaceWindowController(
            services: makeViewerServices(),
            activation: .fake(),
            present: { _ in }
        )
        defer { controller.close() }
        controller.renderHome(snapshot)
        controller.show(.home)
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 820, height: 760))
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        for (suffix, appearance) in appearances {
            try writePicture(
                of: [(root, .zero)],
                size: root.bounds.size,
                appearance: appearance,
                to: folder.appendingPathComponent("\(name)-\(suffix).png")
            )
        }
    }

    private func makeViewerServices(
        summaryEngines: @escaping @MainActor () async -> [SummaryEngine] = { [.cli(.claude)] },
        askKnowledgeBases: @escaping () -> [KnowledgeBaseProfile] = { [] },
        enabledKnowledgeBases: @escaping () -> [KnowledgeBaseProfile] = { [] },
        asker: any MeetingAsking = InertMeetingAsker()
    ) -> MeetingViewerServices {
        MeetingViewerServices(
            meetingsFolder: { self.tempDir },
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
            summaryEngines: summaryEngines,
            askKnowledgeBases: askKnowledgeBases,
            enabledKnowledgeBases: enabledKnowledgeBases,
            asker: asker
        )
    }

    private func makeCoordinatorServices(
        onDeviceAvailable: @escaping () -> Bool = { false },
        upcomingOccurrences: @escaping () -> [CalendarOccurrence] = { [] },
        summaryEngines: @escaping @MainActor () async -> [SummaryEngine] = { [.cli(.claude)] },
        knowledgeBaseStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = {
            KnowledgeBaseStoreFactory.makeStore(for: $0)
        }
    ) -> HomeCoordinator.Services {
        HomeCoordinator.Services(
            permissionSnapshot: { nil },
            onDeviceAvailable: onDeviceAvailable,
            keepAwakeRemaining: { nil },
            liveRecording: { nil },
            activeRecordingFolder: { nil },
            processingMeetings: { [] },
            calendarAccess: { .full },
            upcomingOccurrences: upcomingOccurrences,
            isAutoRecordEnabled: { _ in false },
            lastDictationText: { nil },
            summaryEngines: summaryEngines,
            refreshCalendarReminders: { },
            openWordReview: { },
            turnOffKeepAwake: { },
            startAdHocRecording: { },
            showRecordingControls: { },
            stopRecording: { },
            recordOccurrence: { _ in },
            setAutoRecord: { _, _ in },
            openMeeting: { _ in },
            openAllMeetings: { },
            copyLastDictation: { _ in },
            onActionItemToggled: { },
            knowledgeBaseStore: knowledgeBaseStore
        )
    }

    private func writeReviewQuestions(_ pairs: [(heard: String, quote: String)], to folder: MeetingFolder) throws {
        let payload = [
            "questions": pairs.map { pair in
                [
                    "heard": pair.heard,
                    "kind": "company",
                    "quote": pair.quote
                ]
            }
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: folder.url(for: .questions), options: .atomic)
    }

    private func makeOccurrence(item: String,
                                title: String,
                                minutesFromNow: Int,
                                durationMinutes: Int,
                                videoLink: Bool = false,
                                seriesID: String? = nil) -> CalendarOccurrence {
        let start = baseNow.addingTimeInterval(TimeInterval(minutesFromNow * 60))
        let end = start.addingTimeInterval(TimeInterval(durationMinutes * 60))
        return CalendarOccurrence(
            id: .init(calendar: "work", item: item, originalOccurrence: start),
            title: title,
            start: start,
            end: end,
            videoLink: videoLink,
            seriesID: seriesID
        )
    }

    private func visibleButtons(in view: NSView) -> [NSButton] {
        descendants(view).compactMap { $0 as? NSButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func visibleText(in view: NSView) -> [String] {
        descendants(view)
            .compactMap { $0 as? NSTextField }
            .filter { !$0.isHiddenOrHasHiddenAncestor }
            .map(\.stringValue)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}

private final class RecordingPrepBriefGenerator: MeetingPrepBriefGenerating, @unchecked Sendable {
    let outcome: MeetingPrepBriefOutcome
    private(set) var contexts: [MeetingPrepContext] = []

    init(outcome: MeetingPrepBriefOutcome) {
        self.outcome = outcome
    }

    func generate(occurrence: CalendarOccurrence,
                  context: MeetingPrepContext,
                  prepNotes: String,
                  engines: [SummaryEngine]) async -> MeetingPrepBriefOutcome {
        contexts.append(context)
        return outcome
    }
}

private final class ToggleableFailureKeyStore: APIKeyStoring, @unchecked Sendable {
    struct Locked: Error {}
    private let keys: InMemoryAPIKeyStore
    private let lock = NSLock()
    private var failing: Set<LLMProvider> = []

    init(_ values: [LLMProvider: String]) {
        keys = InMemoryAPIKeyStore(values)
    }

    func setFailing(_ providers: Set<LLMProvider>) {
        lock.lock()
        failing = providers
        lock.unlock()
    }

    func key(for provider: LLMProvider) throws -> String? {
        lock.lock()
        let shouldFail = failing.contains(provider)
        lock.unlock()
        if shouldFail { throw Locked() }
        return keys.key(for: provider)
    }

    func save(_ key: String, for provider: LLMProvider) throws { try keys.save(key, for: provider) }
    func remove(for provider: LLMProvider) throws { try keys.remove(for: provider) }
}

private final class StubFilingLookupStore: KnowledgeBaseStore, @unchecked Sendable {
    let profile: KnowledgeBaseProfile
    let filedFolderNames: Set<String>
    private let lock = NSLock()
    private var checked: [String] = []

    var checkedFolders: [String] {
        lock.lock()
        defer { lock.unlock() }
        return checked
    }

    init(profile: KnowledgeBaseProfile, filedFolderNames: Set<String>) {
        self.profile = profile
        self.filedFolderNames = filedFolderNames
    }

    func listPages() async throws -> [KnowledgeBasePageSummary] { [] }
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String? { nil }

    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch] {
        lock.lock()
        checked.append(meetingFolderName)
        lock.unlock()
        guard filedFolderNames.contains(meetingFolderName) else { return [] }
        let page = KnowledgeBasePageSummary(
            id: KnowledgeBasePageID("meetings/\(meetingFolderName).md"),
            knowledgeBaseID: profile.id,
            knowledgeBaseName: profile.displayName,
            title: title,
            relativePath: "meetings/\(meetingFolderName).md",
            openURL: nil,
            headings: [],
            tags: [],
            frontmatter: [:],
            modifiedAt: date,
            byteCount: 128
        )
        return [KnowledgeBaseDuplicateMatch(page: page, reason: .exactKey(meetingFolderName))]
    }

    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult {
        KnowledgeBaseWriteResult(id: KnowledgeBasePageID(draft.relativePath), openURL: nil)
    }
}

private final class GatedFilingLookupStore: KnowledgeBaseStore, @unchecked Sendable {
    let profile: KnowledgeBaseProfile
    private let lock = NSLock()
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingContinuation: CheckedContinuation<[KnowledgeBaseDuplicateMatch], Never>?
    private var pendingResult: [KnowledgeBaseDuplicateMatch]?

    init(profile: KnowledgeBaseProfile) {
        self.profile = profile
    }

    func waitForLookupStart() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if started {
                lock.unlock()
                continuation.resume()
            } else {
                startWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func finish(with matches: [KnowledgeBaseDuplicateMatch]) {
        lock.lock()
        if let continuation = pendingContinuation {
            pendingContinuation = nil
            lock.unlock()
            continuation.resume(returning: matches)
        } else {
            pendingResult = matches
            lock.unlock()
        }
    }

    func listPages() async throws -> [KnowledgeBasePageSummary] { [] }
    func readPage(id: KnowledgeBasePageID, maxBytes: Int) async throws -> String? { nil }

    func findDuplicates(meetingFolderName: String, date: Date?, title: String) async throws -> [KnowledgeBaseDuplicateMatch] {
        await withCheckedContinuation { continuation in
            lock.lock()
            started = true
            let waiters = startWaiters
            startWaiters.removeAll()
            if let result = pendingResult {
                pendingResult = nil
                lock.unlock()
                waiters.forEach { $0.resume() }
                continuation.resume(returning: result)
            } else {
                pendingContinuation = continuation
                lock.unlock()
                waiters.forEach { $0.resume() }
            }
        }
    }

    func writePage(_ draft: KnowledgeBasePageDraft) async throws -> KnowledgeBaseWriteResult {
        KnowledgeBaseWriteResult(id: KnowledgeBasePageID(draft.relativePath), openURL: nil)
    }
}

private final class RecordingHomeAsker: MeetingAsking, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var questions: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func ask(_ question: String,
             in meetingsFolder: URL,
             engines: [SummaryEngine]) async -> MeetingAskOutcome {
        lock.lock()
        recorded.append(question)
        lock.unlock()
        return .noSummaries
    }

    func ask(_ question: String,
             in folder: URL,
             knowledgeBases: [KnowledgeBaseProfile],
             scope: MeetingAskScope,
             engines: [SummaryEngine]) async -> MeetingAskOutcome {
        lock.lock()
        recorded.append(question)
        lock.unlock()
        return .noSummaries
    }
}
