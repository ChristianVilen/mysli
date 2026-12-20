import Cocoa

@MainActor
final class SettingsPreviewAppDelegate: NSObject, NSApplicationDelegate {
    let statusMenu: StatusMenu
    let settingsWindow: SettingsWindowController
    private let activation: OrdinaryWindowActivation
    private let keepAwake: KeepAwakeController
    private let settings: Settings
    private var statusItem: NSStatusItem?
    private var previewAutoRecordIDs: Set<CalendarOccurrence.ID> = []
    private var previewPrepNotes: [CalendarOccurrence.ID: String] = [:]
    private var previewDoneActionKeys: Set<String> = []
    private var previewLiveRecording: HomeLiveRecording?
    private let previewNow: Date
    private let previewCalendar: Calendar
    private let previewOccurrences: [CalendarOccurrence]
    private let previewRecentMeetings: [HomeRecentMeeting]

    init(defaults: UserDefaults = UserDefaults(suiteName: "Mysli.TestHost")!,
         present: @escaping @MainActor (NSWindow) -> Void = SettingsWindowController.presentWindow,
         activation: OrdinaryWindowActivation = .shared) {
        self.activation = activation
        let settings = Settings(defaults: defaults, loginItem: DisabledLoginItem())
        self.settings = settings

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        previewCalendar = calendar
        let baseNow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 13, minute: 50)) ?? Date()
        previewNow = baseNow

        let nextEvent = CalendarOccurrence(
            id: .init(calendar: "work", item: "weekly-sync", originalOccurrence: baseNow.addingTimeInterval(10 * 60)),
            title: "Weekly Product Sync",
            start: baseNow.addingTimeInterval(10 * 60),
            end: baseNow.addingTimeInterval(40 * 60),
            videoLink: true,
            seriesID: "series-weekly-sync"
        )
        let laterOne = CalendarOccurrence(
            id: .init(calendar: "work", item: "design-crit", originalOccurrence: baseNow.addingTimeInterval(70 * 60)),
            title: "Design Critique — Home & Prep",
            start: baseNow.addingTimeInterval(70 * 60),
            end: baseNow.addingTimeInterval(115 * 60),
            videoLink: true,
            seriesID: nil
        )
        let laterTwo = CalendarOccurrence(
            id: .init(calendar: "work", item: "1on1-aino", originalOccurrence: baseNow.addingTimeInterval(160 * 60)),
            title: "1:1 with Aino",
            start: baseNow.addingTimeInterval(160 * 60),
            end: baseNow.addingTimeInterval(190 * 60),
            videoLink: false,
            seriesID: "series-1on1-aino"
        )
        previewOccurrences = [nextEvent, laterOne, laterTwo]
        previewAutoRecordIDs = [laterOne.id]
        previewPrepNotes = [nextEvent.id: "Confirm rollout checklist and release notes."]

        let previewRoot = URL(fileURLWithPath: "/tmp/mysli-preview-meetings", isDirectory: true)
        previewRecentMeetings = [
            HomeRecentMeeting(
                folder: MeetingFolder(url: previewRoot.appendingPathComponent("2026-12-20_10-00")),
                title: "Morning Standup",
                date: calendar.date(byAdding: .hour, value: -3, to: baseNow),
                status: .summarized
            ),
            HomeRecentMeeting(
                folder: MeetingFolder(url: previewRoot.appendingPathComponent("2026-12-19_15-30")),
                title: "Architecture Review",
                date: calendar.date(byAdding: .day, value: -1, to: baseNow),
                status: .wordsToCheck(2)
            ),
            HomeRecentMeeting(
                folder: MeetingFolder(url: previewRoot.appendingPathComponent("2026-12-17_11-00")),
                title: "Vendor Security Sync",
                date: calendar.date(byAdding: .day, value: -3, to: baseNow),
                status: .summarized
            )
        ]

        keepAwake = KeepAwakeController(wakeManager: WakeManager(preventer: PreviewSleepPreventer()),
                                        keepDisplayAwake: settings.keepDisplayAwake, notifier: PreviewNotifier())
        settingsWindow = SettingsWindowController(
            settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            permissionActions: .inert, meetingLanguages: FixedMeetingLanguages.sample, openURL: { _ in },
            present: present, activation: activation)
        statusMenu = StatusMenu(sections: [
            UtilitiesMenuSection(
                screenshots: ScreenshotsMenuSection(settings: settings,
                                                    onDurationChanged: { [weak settingsWindow] in settingsWindow?.refresh() }),
                screenshotsEnabled: { settings.screenshotShortcutsEnabled },
                keepAwake: keepAwake,
                keepAwakeEnabled: { settings.keepAwakeEnabled }
            )
        ])
        super.init()
        let tools = ToolController(settings: settings, applyEffect: { [keepAwake] tool, enabled in
            if tool == .keepAwake && !enabled { keepAwake.deactivate() }
        }, setCalendarReminders: { _ in })
        tools.onChange = { [weak self] in
            self?.settingsWindow.refresh()
            self?.renderPreviewHome()
        }
        settingsWindow.onToolChanged = { tool, enabled in tools.setEnabled(tool, enabled: enabled) }
        statusMenu.onShowSettings = { [weak self] in self?.settingsWindow.show(.general) }
        keepAwake.onStateChange = { [weak self] in self?.renderPreviewHome() }
        keepAwake.onDisplayAwakeChanged = { settings.keepDisplayAwake = $0 }
        settingsWindow.onKeepScreenOnChanged = { [keepAwake] in keepAwake.setDisplayAwake($0) }
        settingsWindow.renderPermissions(.init(accessibility: true, screenRecording: false, microphone: .notDetermined,
                                               calendar: .notDetermined, notifications: .notDetermined))
        wirePreviewHome()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = statusMenu.icon(keepAwakeActive: false, recording: nil, warning: [])
        item.menu = statusMenu.menu
        statusItem = item
        NSApp.mainMenu = statusMenu.applicationMenu()
        settingsWindow.show(.home)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !activation.hasOpenWindows else { return true }
        settingsWindow.show(.home)
        return false
    }

    private func wirePreviewHome() {
        settingsWindow.homeActions = HomeActions(
            onOpenPermissions: { [weak self] in self?.settingsWindow.show(.permissions) },
            onOpenAI: { [weak self] in self?.settingsWindow.show(.ai) },
            onOpenCalendarSettings: { [weak self] in self?.settingsWindow.show(.meetings) },
            onOpenMeetingsSettings: { [weak self] in self?.settingsWindow.show(.meetings) },
            onOpenWordReview: { },
            onTurnOffKeepAwake: { [weak self] in
                self?.keepAwake.deactivate()
                self?.renderPreviewHome()
            },
            onStartAdHocRecording: { [weak self] in
                self?.previewLiveRecording = HomeLiveRecording(title: "Ad-hoc Meeting", isPaused: false)
                self?.renderPreviewHome()
            },
            onShowRecordingControls: { },
            onStopRecording: { [weak self] in
                self?.previewLiveRecording = nil
                self?.renderPreviewHome()
            },
            onRecordOccurrence: { [weak self] occurrence in
                self?.previewLiveRecording = HomeLiveRecording(title: occurrence.displayTitle, isPaused: false)
                self?.renderPreviewHome()
            },
            onPrepOccurrence: { [weak self] occurrence in
                self?.openPreviewPrepSheet(for: occurrence)
            },
            onToggleAutoRecord: { [weak self] occurrence, enabled in
                guard let self else { return }
                if enabled { self.previewAutoRecordIDs.insert(occurrence.id) }
                else { self.previewAutoRecordIDs.remove(occurrence.id) }
                self.renderPreviewHome()
            },
            onOpenMeeting: { _ in },
            onOpenAllMeetings: { },
            onCopyLastDictation: { _ in }
        )
        renderPreviewHome()
    }

    private func renderPreviewHome() {
        let upcoming = previewOccurrences.map { occurrence in
            HomeUpcomingMeeting(
                occurrence: occurrence,
                isAutoRecordEnabled: previewAutoRecordIDs.contains(occurrence.id),
                hasPrepNotes: !(previewPrepNotes[occurrence.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            )
        }
        var attention = [HomeAttentionItem(kind: .wordsToCheck(count: 2))]
        if let remaining = keepAwake.activeSessionLabel {
            attention.append(HomeAttentionItem(kind: .keepAwakeActive(remaining: remaining)))
        }
        let snapshot = HomeSnapshot(
            now: previewNow,
            calendar: previewCalendar,
            meetingsEnabled: settings.meetingsEnabled,
            liveRecording: previewLiveRecording,
            calendarAccess: .full,
            upcomingMeetings: upcoming,
            recentMeetings: previewRecentMeetings,
            attentionItems: attention,
            lastDictationText: "Let's ship the native Home page and Meeting Prep sheet after verification."
        )
        settingsWindow.renderHome(snapshot)
    }

    private func openPreviewPrepSheet(for occurrence: CalendarOccurrence) {
        let lastFolder = previewRecentMeetings[0].folder
        let doneKeys = previewDoneActionKeys
        let sampleItems = [
            MeetingActionItem(
                meeting: lastFolder,
                meetingTitle: occurrence.displayTitle,
                meetingStart: previewCalendar.date(byAdding: .day, value: -7, to: previewNow),
                key: "preview-action-1",
                owner: "Aino",
                task: "Share updated rollout schedule before Tuesday",
                summaryDone: false,
                isDone: doneKeys.contains("preview-action-1")
            ),
            MeetingActionItem(
                meeting: lastFolder,
                meetingTitle: occurrence.displayTitle,
                meetingStart: previewCalendar.date(byAdding: .day, value: -7, to: previewNow),
                key: "preview-action-2",
                owner: "Me",
                task: "Verify auto-record behavior with calendar reminders",
                summaryDone: false,
                isDone: doneKeys.contains("preview-action-2")
            )
        ]
        let sampleContext = MeetingPrepContext(
            lastMeeting: PreviousMeetingPrep(
                folder: lastFolder,
                title: occurrence.displayTitle,
                date: previewCalendar.date(byAdding: .day, value: -7, to: previewNow),
                summaryExcerpt: "Agreed to ship the native Home hub with Meeting Prep first, keeping everything local unless Draft Brief is clicked.",
                openActionItems: sampleItems,
                carriedOverItems: [CarriedOverActionItem(owner: "Mikko", task: "Confirm onboarding copy")]
            ),
            relatedDocs: [
                PrepRelatedDoc(
                    vaultName: "Product Docs",
                    relativePath: "roadmap/home-page.md",
                    excerpt: "Home surfaces upcoming calls, per-meeting Auto-record, and recent summaries without idle status badges.",
                    fileURL: URL(fileURLWithPath: "/tmp/mysli-preview-docs/home-page.md")
                )
            ]
        )

        let sheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: previewNow,
            calendar: previewCalendar,
            isAutoRecordEnabled: previewAutoRecordIDs.contains(occurrence.id),
            initialNotes: previewPrepNotes[occurrence.id] ?? "",
            summaryTool: settings.summaryTool,
            summaryEngines: { [.cli(.claude)] },
            loadContext: { sampleContext },
            briefGenerator: PreviewPrepBriefGenerator(),
            onSetAutoRecord: { [weak self] enabled in
                guard let self else { return }
                if enabled { self.previewAutoRecordIDs.insert(occurrence.id) }
                else { self.previewAutoRecordIDs.remove(occurrence.id) }
                self.renderPreviewHome()
            },
            onSaveNotes: { [weak self] text in
                guard let self else { return }
                let hadNotes = !(self.previewPrepNotes[occurrence.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                self.previewPrepNotes[occurrence.id] = text
                let hasNotes = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hadNotes != hasNotes {
                    self.renderPreviewHome()
                }
            },
            toggleActionItem: { [weak self] item, done in
                if done { self?.previewDoneActionKeys.insert(item.key) }
                else { self?.previewDoneActionKeys.remove(item.key) }
            },
            openURL: { _ in },
            onOpenMeeting: { _ in },
            onRecordNow: { [weak self] _ in
                self?.previewLiveRecording = HomeLiveRecording(title: occurrence.displayTitle, isPaused: false)
                self?.renderPreviewHome()
            },
            onDismiss: { [weak self] sheetWindow in
                self?.settingsWindow.endPrepSheet(sheetWindow)
            }
        )
        settingsWindow.presentPrepSheet(sheet)
    }
}

private struct PreviewPrepBriefGenerator: MeetingPrepBriefGenerating {
    func generate(occurrence: CalendarOccurrence,
                  context: MeetingPrepContext,
                  prepNotes: String,
                  engines: [SummaryEngine]) async -> MeetingPrepBriefOutcome {
        .generated("""
            - Follow up on Aino's rollout schedule and verify auto-record with calendar reminders.
            - Review Mikko's carried-over onboarding copy check.
            - Align on final launch checklist from your prep notes.
            """)
    }
}

private struct DisabledLoginItem: LoginItemManaging {
    var isEnabled: Bool { false }
    func setEnabled(_ enabled: Bool) throws {}
}

private final class PreviewSleepPreventer: SleepPreventing {
    private(set) var isPreventing = false
    func begin(reason: String, keepDisplayAwake: Bool) -> Bool { isPreventing = true; return true }
    func end() { isPreventing = false }
}

private struct PreviewNotifier: Notifying {
    func requestPermission() {}
    func post(title: String, body: String, onClick: NotificationClick?) {}
}
