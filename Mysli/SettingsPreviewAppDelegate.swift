import Cocoa

@MainActor
final class SettingsPreviewAppDelegate: NSObject, NSApplicationDelegate {
    let statusMenu: StatusMenu
    let workspaceWindow: WorkspaceWindowController
    let settingsWindow: SettingsWindowController
    private let activation: OrdinaryWindowActivation
    private let keepAwake: KeepAwakeController
    private let settings: Settings
    private var statusItem: NSStatusItem?
    private var previewAutoRecordIDs: Set<CalendarOccurrence.ID> = []
    private var previewPrepNotes: [CalendarOccurrence.ID: String] = [:]
    private var previewDoneActionKeys: Set<String> = []
    private var previewLiveRecording: HomeLiveRecording?
    private var previewSpotlightIndex = 0
    private let previewNow: Date
    private let previewCalendar: Calendar
    private let previewOccurrences: [CalendarOccurrence]
    private let previewRecentMeetings: [HomeRecentMeeting]
    private let previewMeetingsFolder: PreviewMeetingsFolder
    private let problemReportWindow: ProblemReportWindowController

    init(defaults: UserDefaults = UserDefaults(suiteName: "Mysli.TestHost")!,
         present: (@MainActor (NSWindow) -> Void)? = nil,
         activation: OrdinaryWindowActivation = .shared) {
        self.activation = activation
        let settings = Settings(defaults: defaults, loginItem: DisabledLoginItem())
        self.settings = settings

        let fixture = PreviewHomeFixture.make()
        previewCalendar = fixture.calendar
        previewNow = fixture.now
        previewOccurrences = fixture.occurrences
        previewAutoRecordIDs = [fixture.occurrences[1].id]
        previewPrepNotes = [fixture.occurrences[0].id: "Confirm rollout checklist and release notes."]

        let meetingsFolder = PreviewMeetingsFolder(now: fixture.now, calendar: fixture.calendar)
        previewMeetingsFolder = meetingsFolder
        previewRecentMeetings = meetingsFolder.recentMeetings

        keepAwake = KeepAwakeController(wakeManager: WakeManager(preventer: PreviewSleepPreventer()),
                                        keepDisplayAwake: settings.keepDisplayAwake, notifier: PreviewNotifier())
        settingsWindow = SettingsWindowController(
            settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            permissionActions: .inert, meetingLanguages: FixedMeetingLanguages.sample, openURL: { _ in },
            present: present ?? SettingsWindowController.presentWindow, activation: activation)
        problemReportWindow = ProblemReportWindowController(
            reader: EmptyProblemReportLog(), launchDate: fixture.now, mailer: .inert, activation: activation,
            present: present ?? { $0.makeKeyAndOrderFront(nil) })

        let viewerServices = MeetingViewerServices(
            meetingsFolder: { meetingsFolder.ensurePopulated() },
            recordingMeeting: { nil },
            hasJob: { _ in false },
            wordsToCheck: { folder in folder.name == "2026-12-19_15-30" ? 2 : 0 },
            knownWords: { .empty },
            checkWords: { _ in },
            canUpdateSummary: { _ in true },
            updateSummary: { _, _ in },
            updateNotes: { _ in },
            canRetry: { _ in false },
            retry: { _ in },
            notesView: { folder in
                let session = try MeetingTypedNotesSession(meeting: folder)
                return MeetingTypedNotesView(session: session, requestUpdate: {}, confirmReload: { _ in false })
            },
            leftNotes: { _ in },
            openURL: { _ in },
            showInFinder: { _ in },
            copy: { _ in },
            summaryEngines: { [.cli(.claude)] },
            summaryTool: { settings.summaryTool },
            asker: PreviewMeetingAsker(meetings: meetingsFolder.recentMeetings)
        )
        workspaceWindow = WorkspaceWindowController(
            services: viewerServices,
            now: { fixture.now },
            activation: activation,
            present: present ?? WorkspaceWindowController.presentWindow
        )
        workspaceWindow.attachSettings(settingsWindow)

        statusMenu = StatusMenu(sections: [
            EnabledMenuSection(ScreenshotsMenuSection(settings: settings,
                                                      onDurationChanged: { [weak settingsWindow] in settingsWindow?.refresh() }),
                               isEnabled: { settings.screenshotShortcutsEnabled }),
            EnabledMenuSection(keepAwake, isEnabled: { settings.keepAwakeEnabled })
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
        workspaceWindow.onOpenSettings = { [weak self] page in self?.settingsWindow.show(page) }
        statusMenu.onOpenHome = { [weak self] in self?.workspaceWindow.show(.home) }
        statusMenu.onShowSettings = { [weak self] in self?.settingsWindow.show(.general) }
        statusMenu.setWhatsNewVisible(true)
        statusMenu.onShowWhatsNew = { [weak self] in self?.presentNextPreviewSpotlight(in: .workspace) }
        settingsWindow.onShowWhatsNew = { [weak self] in self?.presentNextPreviewSpotlight(in: .settings) }
        statusMenu.onReportProblem = { [weak self] in
            self?.problemReportWindow.show(entryPoint: .statusMenu, context: .sample())
        }
        settingsWindow.onReportProblem = { [weak self] in
            self?.problemReportWindow.show(entryPoint: .settingsHelp, context: .sample())
        }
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
        workspaceWindow.show(.home, spotlight: .suppress)
        if let requested = Self.requestedPreviewSpotlightID(),
           let spotlight = FeatureSpotlight.spotlight(for: requested) {
            presentPreviewSpotlight(spotlight, in: .workspace)
        }
    }

    private static func requestedPreviewSpotlightID() -> FeatureSpotlightID? {
        for argument in ProcessInfo.processInfo.arguments {
            guard argument.hasPrefix("--spotlight=") else { continue }
            let raw = String(argument.dropFirst("--spotlight=".count))
            return FeatureSpotlightID(rawValue: raw)
        }
        return nil
    }

    private func presentNextPreviewSpotlight(in target: FeatureSpotlightCoordinator.Target) {
        let all = FeatureSpotlight.all
        guard !all.isEmpty else { return }
        let spotlight = all[previewSpotlightIndex % all.count]
        previewSpotlightIndex += 1
        switch target {
        case .workspace:
            workspaceWindow.show(.home, spotlight: .suppress)
        case .settings:
            if !settingsWindow.isWindowShowingSettings {
                settingsWindow.show(.general, spotlight: .suppress)
            }
        }
        presentPreviewSpotlight(spotlight, in: target)
    }

    private func presentPreviewSpotlight(_ spotlight: FeatureSpotlight, in target: FeatureSpotlightCoordinator.Target) {
        let dismiss: (Bool) -> Void = { [weak self] restoreFocus in
            switch target {
            case .workspace:
                self?.workspaceWindow.dismissSpotlight(animated: true, restoreFocus: restoreFocus)
            case .settings:
                self?.settingsWindow.dismissSpotlight(animated: true, restoreFocus: restoreFocus)
            }
        }
        let onPrimaryAction: () -> Void = { [weak self] in
            guard let self else { return }
            dismiss(false)
            switch spotlight.action {
            case .enableTeamsSpeakerNames:
                self.settings.teamsSpeakerNamesEnabled = true
                self.settingsWindow.refresh()
                self.settingsWindow.show(.meetings, spotlight: .suppress)
            case .openSettingsPage(let page):
                self.settingsWindow.show(page, spotlight: .suppress)
            case .openWorkspaceAsk:
                self.workspaceWindow.show(.ask, spotlight: .suppress)
            }
        }
        switch target {
        case .workspace:
            workspaceWindow.presentSpotlight(
                spotlight,
                canRemindLater: true,
                onPrimaryAction: onPrimaryAction,
                onRemindOrDismiss: { dismiss(true) },
                onDismissPermanently: { dismiss(true) }
            )
        case .settings:
            settingsWindow.presentSpotlight(
                spotlight,
                canRemindLater: true,
                onPrimaryAction: onPrimaryAction,
                onRemindOrDismiss: { dismiss(true) },
                onDismissPermanently: { dismiss(true) }
            )
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !activation.hasOpenWindows else { return true }
        workspaceWindow.show(.home)
        return false
    }

    private func wirePreviewHome() {
        workspaceWindow.homeActions = HomeActions(
            onOpenPermissions: { [weak self] in self?.settingsWindow.show(.permissions) },
            onOpenAI: { [weak self] in self?.settingsWindow.show(.ai) },
            onOpenCalendarSettings: { [weak self] in self?.settingsWindow.show(.meetings) },
            onOpenMeetingsSettings: { [weak self] in self?.settingsWindow.show(.meetings) },
            onOpenWordReview: { },
            onTurnOffKeepAwake: { [weak self] in
                self?.keepAwake.deactivate()
                self?.renderPreviewHome()
            },
            onToggleKeepAwake: { [weak self] in
                guard let self else { return }
                if self.keepAwake.activeSessionLabel != nil {
                    self.keepAwake.deactivate()
                } else {
                    self.keepAwake.select(.timed(60 * 60))
                }
                self.renderPreviewHome()
            },
            onStartAdHocRecording: { [weak self] in
                self?.previewLiveRecording = HomeLiveRecording(title: "Ad-hoc Meeting", isPaused: false)
                self?.renderPreviewHome()
            },
            onTogglePauseRecording: { [weak self] in
                guard let self, let live = self.previewLiveRecording else { return }
                self.previewLiveRecording = HomeLiveRecording(title: live.title, isPaused: !live.isPaused)
                self.renderPreviewHome()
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
            onOpenMeeting: { [weak self] folder in
                guard let self else { return }
                _ = self.previewMeetingsFolder.ensurePopulated()
                self.workspaceWindow.showMeeting(folder)
            },
            onSendMeetingToKB: { [weak self] folder in
                guard let self else { return }
                _ = self.previewMeetingsFolder.ensurePopulated()
                self.workspaceWindow.showMeeting(folder)
            },
            onOpenAllMeetings: { [weak self] in
                self?.workspaceWindow.showMeetingsLibrary()
            },
            onSubmitAsk: { [weak self] question in
                _ = self?.workspaceWindow.askFromHome(question)
            },
            onCopyLastDictation: { _ in },
            onTakeScreenshot: { },
            onOpenClipboard: { },
            onOpenLauncher: { }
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
        let keepAwakeRemaining = keepAwake.activeSessionLabel
        var attention = [HomeAttentionItem(kind: .wordsToCheck(count: 2))]
        if !settings.keepAwakeEnabled, let remaining = keepAwakeRemaining {
            attention.append(HomeAttentionItem(kind: .keepAwakeActive(remaining: remaining)))
        }
        let quickActions = HomeQuickActionsBuilder.build(
            meetingsEnabled: settings.meetingsEnabled,
            isRecording: previewLiveRecording != nil,
            keepAwakeEnabled: settings.keepAwakeEnabled,
            keepAwakeRemaining: keepAwakeRemaining,
            screenshotsEnabled: settings.screenshotShortcutsEnabled,
            clipboardEnabled: settings.clipboardHistoryEnabled,
            launcherEnabled: settings.launcherEnabled
        )
        let recent = previewRecentMeetings.enumerated().map { index, item in
            var copy = item
            if index == 0 {
                copy.filedInKnowledgeBases = ["Product Docs"]
            }
            return copy
        }
        let snapshot = HomeSnapshot(
            now: previewNow,
            calendar: previewCalendar,
            meetingsEnabled: settings.meetingsEnabled,
            liveRecording: previewLiveRecording,
            calendarAccess: .full,
            upcomingMeetings: upcoming,
            recentMeetings: recent,
            attentionItems: attention,
            lastDictationText: "Let's ship the native Home page and Meeting Prep sheet after verification.",
            canAsk: settings.meetingsEnabled && settings.summaryTool != .appleOnDevice,
            hasAskKnowledgeBases: true,
            canSendToKnowledgeBase: settings.summaryTool != .appleOnDevice,
            quickActions: quickActions
        )
        workspaceWindow.renderHome(snapshot)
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
                summaryExcerpt: "Agreed to ship the native Home hub with Meeting Prep first, keeping everything local unless Write Brief is clicked.",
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
            onOpenMeeting: { [weak self] folder in
                guard let self else { return }
                _ = self.previewMeetingsFolder.ensurePopulated()
                self.workspaceWindow.showMeeting(folder)
            },
            onDismiss: { [weak self] sheetWindow in
                self?.workspaceWindow.endPrepSheet(sheetWindow)
            }
        )
        workspaceWindow.presentPrepSheet(sheet)
    }
}

private final class PreviewMeetingsFolder {
    let rootURL: URL
    let recentMeetings: [HomeRecentMeeting]
    private var populated = false

    init(now: Date, calendar: Calendar) {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mysli-preview-meetings-\(UUID().uuidString)", isDirectory: true)
        recentMeetings = [
            HomeRecentMeeting(
                folder: MeetingFolder(url: rootURL.appendingPathComponent("2026-12-20_10-00")),
                title: "Morning Standup",
                date: calendar.date(byAdding: .hour, value: -3, to: now),
                status: .summarized
            ),
            HomeRecentMeeting(
                folder: MeetingFolder(url: rootURL.appendingPathComponent("2026-12-19_15-30")),
                title: "Architecture Review",
                date: calendar.date(byAdding: .day, value: -1, to: now),
                status: .wordsToCheck(2)
            ),
            HomeRecentMeeting(
                folder: MeetingFolder(url: rootURL.appendingPathComponent("2026-12-17_11-00")),
                title: "Vendor Security Sync",
                date: calendar.date(byAdding: .day, value: -3, to: now),
                status: .summarized
            )
        ]
    }

    deinit {
        if populated {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }

    func ensurePopulated() -> URL {
        guard !populated else { return rootURL }
        populated = true
        let summaries = [
            """
            ## Executive summary
            - Team aligned on shipping the unified workspace window on Monday.
            - Aino owns the rollout checklist; Mikko finishes the release notes.

            ## Action items
            - [ ] Aino: Share updated rollout schedule before Tuesday.
            - [x] Me: Verify auto-record behavior with calendar reminders.
            """,
            """
            ## Executive summary
            - Adopted one Tahoe Liquid Glass workspace window for Home, Meetings, and Ask.
            - Kept Settings separate as a standard macOS Settings window (`⌘,`).

            ## Decisions
            - Load the meeting library lazily so opening Home never reads summaries.
            """,
            """
            ## Executive summary
            - Reviewed local-first privacy guarantees and API key storage in Keychain.
            - Confirmed zero background network traffic when Apple on-device is active.
            """
        ]
        for (meeting, body) in zip(recentMeetings, summaries) {
            do {
                try FileManager.default.createDirectory(at: meeting.folder.url, withIntermediateDirectories: true)
                try meeting.folder.saveDisplayTitle(meeting.title)
                try meeting.folder.write(SummaryDocument.markdown(title: meeting.title, body: body), to: .summary)
                let transcript = """
                # \(meeting.title)
                Duration: 00:18:00

                **[00:00:12] Me:** Let's review the key updates for \(meeting.title).
                **[00:00:35] Them:** Everything is on track and ready for final checks.
                """
                try meeting.folder.write(transcript, to: .transcript)
                try meeting.folder.write(MeetingNoteDocument.render([
                    MeetingNoteEntry(time: .recording(18), text: "Follow up on \(meeting.title) next week.")
                ]), to: .notes)
            } catch {
                // Best-effort synthetic preview data.
            }
        }
        return rootURL
    }
}

private struct PreviewMeetingAsker: MeetingAsking {
    let meetings: [HomeRecentMeeting]

    func ask(_ question: String,
             in meetingsFolder: URL,
             engines: [SummaryEngine]) async -> MeetingAskOutcome {
        await ask(question, in: meetingsFolder, knowledgeBases: [], scope: .meetings, engines: engines)
    }

    func ask(_ question: String,
             in root: URL,
             knowledgeBases: [KnowledgeBaseProfile],
             scope: MeetingAskScope,
             engines: [SummaryEngine]) async -> MeetingAskOutcome {
        let sources = meetings.prefix(2).enumerated().map { index, item in
            MeetingAskSource(number: index + 1, meeting: item.folder, title: item.title, start: item.date)
        }
        return .answered(MeetingAskAnswer(
            markdown: """
            The team aligned on shipping the unified Tahoe workspace window for **Home**, **Meetings**, and **Ask** [1][2].

            - **Rollout:** Aino owns the rollout checklist before Tuesday [1].
            - **Architecture:** Meetings loads lazily on user action while Settings stays on `⌘,` [2].
            """,
            sources: sources,
            usedFallback: false,
            checkedSummaryCount: meetings.count,
            scope: scope
        ))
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

struct PreviewHomeFixture {
    let calendar: Calendar
    let now: Date
    let occurrences: [CalendarOccurrence]
    let recentMeetings: [HomeRecentMeeting]

    static func make() -> PreviewHomeFixture {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let baseNow = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 13, minute: 50)) ?? Date()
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
        let previewRoot = URL(fileURLWithPath: "/tmp/mysli-preview-meetings", isDirectory: true)
        let recent = [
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
        return PreviewHomeFixture(calendar: calendar, now: baseNow, occurrences: [nextEvent, laterOne, laterTwo], recentMeetings: recent)
    }
}
