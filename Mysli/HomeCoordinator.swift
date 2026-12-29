import Cocoa

@MainActor
final class HomeCoordinator {
    struct Services {
        var permissionSnapshot: () -> PermissionSnapshot?
        var readyUpdate: () -> ReadyUpdate? = { nil }
        var restartToUpdate: () -> Void = {}
        var onDeviceAvailable: () -> Bool
        var keepAwakeRemaining: () -> String?
        var liveRecording: () -> HomeLiveRecording?
        var activeRecordingFolder: () -> MeetingFolder?
        var processingMeetings: () -> Set<MeetingFolder>
        var calendarAccess: () -> CalendarAccess
        var upcomingOccurrences: () -> [CalendarOccurrence]
        var isAutoRecordEnabled: (CalendarOccurrence.ID) -> Bool
        var lastDictationText: () -> String?
        var summaryEngines: @MainActor () async -> [SummaryEngine]
        var refreshCalendarReminders: () -> Void
        var openWordReview: () -> Void
        var turnOffKeepAwake: () -> Void
        var toggleKeepAwake: () -> Void = {}
        var startAdHocRecording: () -> Void
        var togglePauseRecording: () -> Void = {}
        var showRecordingControls: () -> Void
        var stopRecording: () -> Void
        var recordOccurrence: (CalendarOccurrence) -> Void
        var setAutoRecord: (Bool, CalendarOccurrence.ID) -> Void
        var openMeeting: (MeetingFolder) -> Void
        var openAllMeetings: () -> Void
        var copyLastDictation: (String) -> Void
        var takeScreenshot: () -> Void = {}
        var openClipboard: () -> Void = {}
        var openLauncher: () -> Void = {}
        var onActionItemToggled: () -> Void
        var knowledgeBaseStore: @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = {
            KnowledgeBaseStoreFactory.makeStore(for: $0)
        }
    }

    typealias TimerScheduler = (Date, TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    private let settings: Settings
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let workspaceWindow: WorkspaceWindowController
    private let onOpenSettingsPage: (SettingsPage) -> Void
    private let prepNotesStore: MeetingPrepNotesStore
    private let prepBriefGenerator: any MeetingPrepBriefGenerating
    private let services: Services
    private let now: () -> Date
    private let calendar: () -> Calendar
    private let scheduleTimer: TimerScheduler
    private let prepSheetSaveDebounce: Duration

    private var recentMeetings: [HomeRecentMeeting] = []
    private var recentMeetingsState = HomeRecentMeetingsState.loading
    private var filedKnowledgeBases: [MeetingFolder: [String]] = [:]
    private var locallyFiledKnowledgeBases: [MeetingFolder: [String]] = [:]
    private var openWordReviewCount = 0
    private(set) var recentLoadTask: Task<Void, Never>?
    private(set) var filedLoadTask: Task<Void, Never>?
    private(set) var keyRetryTask: Task<Void, Never>?
    private var recentLoadRevision = 0
    private var cancelMinuteTicker: (() -> Void)?
    private(set) var isHomeVisible = false

    init(settings: Settings,
         apiKeys: APIKeys,
         shellPaths: ShellToolPaths,
         workspaceWindow: WorkspaceWindowController,
         onOpenSettingsPage: @escaping (SettingsPage) -> Void,
         prepNotesStore: MeetingPrepNotesStore = MeetingPrepNotesStore(),
         prepBriefGenerator: any MeetingPrepBriefGenerating,
         services: Services,
         now: @escaping () -> Date = Date.init,
         calendar: @escaping () -> Calendar = { .current },
         scheduleTimer: @escaping TimerScheduler = HomeCoordinator.defaultTimerScheduler,
         prepSheetSaveDebounce: Duration = .milliseconds(350)) {
        self.settings = settings
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.workspaceWindow = workspaceWindow
        self.onOpenSettingsPage = onOpenSettingsPage
        self.prepNotesStore = prepNotesStore
        self.prepBriefGenerator = prepBriefGenerator
        self.services = services
        self.now = now
        self.calendar = calendar
        self.scheduleTimer = scheduleTimer
        self.prepSheetSaveDebounce = prepSheetSaveDebounce
    }

    isolated deinit {
        cancelMinuteTicker?()
        recentLoadTask?.cancel()
        filedLoadTask?.cancel()
        keyRetryTask?.cancel()
    }

    func start() {
        workspaceWindow.onHomeShown = { [weak self, apiKeys] in
            self?.refresh(reloadMeetings: true)
            self?.services.refreshCalendarReminders()
            self?.keyRetryTask?.cancel()
            self?.keyRetryTask = Task { @MainActor [weak self] in
                await apiKeys.retryUnreadable()
                guard !Task.isCancelled else { return }
                self?.renderSnapshot()
            }
        }
        workspaceWindow.onHomeVisibilityChanged = { [weak self] visible in
            self?.setHomeVisible(visible)
        }
        workspaceWindow.onHomeBecameKey = { [weak self] in
            self?.refresh(reloadMeetings: true)
        }
        workspaceWindow.onMeetingFiled = { [weak self] meeting, profile in
            guard let self else { return }
            var local = self.locallyFiledKnowledgeBases[meeting] ?? []
            if !local.contains(profile.displayName) {
                local.append(profile.displayName)
                self.locallyFiledKnowledgeBases[meeting] = local
            }
            var names = self.filedKnowledgeBases[meeting] ?? []
            if !names.contains(profile.displayName) {
                names.append(profile.displayName)
                self.filedKnowledgeBases[meeting] = names
                self.renderSnapshot()
            }
        }
        workspaceWindow.homeActions = HomeActions(
            onOpenPermissions: { [weak self] in self?.onOpenSettingsPage(.permissions) },
            onOpenAI: { [weak self] in self?.onOpenSettingsPage(.ai) },
            onOpenCalendarSettings: { [weak self] in self?.onOpenSettingsPage(.meetings) },
            onOpenMeetingsSettings: { [weak self] in self?.onOpenSettingsPage(.meetings) },
            onOpenWordReview: { [weak self] in self?.services.openWordReview() },
            onRestartToUpdate: { [weak self] in self?.services.restartToUpdate() },
            onTurnOffKeepAwake: { [weak self] in self?.services.turnOffKeepAwake() },
            onToggleKeepAwake: { [weak self] in self?.services.toggleKeepAwake() },
            onStartAdHocRecording: { [weak self] in self?.services.startAdHocRecording() },
            onTogglePauseRecording: { [weak self] in self?.services.togglePauseRecording() },
            onShowRecordingControls: { [weak self] in self?.services.showRecordingControls() },
            onStopRecording: { [weak self] in self?.services.stopRecording() },
            onRecordOccurrence: { [weak self] occurrence in
                self?.services.recordOccurrence(occurrence)
            },
            onPrepOccurrence: { [weak self] occurrence in
                self?.openPrepSheet(for: occurrence)
            },
            onToggleAutoRecord: { [weak self] occurrence, enabled in
                self?.services.setAutoRecord(enabled, occurrence.id)
            },
            onOpenMeeting: { [weak self] folder in self?.services.openMeeting(folder) },
            onSendMeetingToKB: { [weak self] folder in
                guard let self else { return }
                let title = self.recentMeetings.first { $0.folder == folder }?.title
                _ = self.workspaceWindow.openFilingSheet(for: folder, title: title)
            },
            onOpenAllMeetings: { [weak self] in self?.services.openAllMeetings() },
            onSubmitAsk: { [weak self] question in
                _ = self?.workspaceWindow.askFromHome(question)
            },
            onCopyLastDictation: { [weak self] text in self?.services.copyLastDictation(text) },
            onTakeScreenshot: { [weak self] in self?.services.takeScreenshot() },
            onOpenClipboard: { [weak self] in self?.services.openClipboard() },
            onOpenLauncher: { [weak self] in self?.services.openLauncher() }
        )
        apiKeys.addObserver { [weak self] in self?.renderSnapshot() }
        shellPaths.addObserver { [weak self] in self?.renderSnapshot() }
    }

    func shutDown() {
        setHomeVisible(false)
        recentLoadTask?.cancel()
        recentLoadTask = nil
        filedLoadTask?.cancel()
        filedLoadTask = nil
        keyRetryTask?.cancel()
        keyRetryTask = nil
    }

    func prepNotesForEvent(_ id: CalendarOccurrence.ID) -> String? {
        let text = prepNotesStore.notes(for: id).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func clearPrepNotes(for id: CalendarOccurrence.ID) {
        prepNotesStore.clearNotes(for: id)
        renderSnapshot()
    }

    func refresh(reloadMeetings: Bool) {
        renderSnapshot()
        guard reloadMeetings else { return }
        recentLoadRevision += 1
        let revision = recentLoadRevision
        locallyFiledKnowledgeBases.removeAll()
        let root = settings.meetingsFolder
        let knownWordsURL = settings.knownWordsFile
        let activeRecording = services.activeRecordingFolder()
        let processing = services.processingMeetings()
        let currentCalendar = calendar()
        let enabledKBs = settings.enabledKnowledgeBases
        let makeStore = services.knowledgeBaseStore
        recentLoadTask?.cancel()
        filedLoadTask?.cancel()
        filedLoadTask = nil
        recentLoadTask = Task { @MainActor [weak self] in
            let loaded = await HomeRecentMeetingLoader.loadOffMainActor(
                in: root,
                knownWords: { KnownWordsFile(url: { knownWordsURL }).read() },
                activeRecording: activeRecording,
                processingMeetings: processing,
                calendar: currentCalendar
            )
            guard !Task.isCancelled, let self, self.recentLoadRevision == revision else { return }
            self.recentMeetings = loaded.recent
            self.recentMeetingsState = loaded.isUnreadable ? .unreadable : .loaded
            self.openWordReviewCount = loaded.openWordReviewCount
            if enabledKBs.isEmpty {
                self.filedKnowledgeBases = [:]
                self.locallyFiledKnowledgeBases = [:]
            }
            self.renderSnapshot()
            guard !enabledKBs.isEmpty else { return }
            let enabledNames = Set(enabledKBs.map(\.displayName))
            self.filedLoadTask = Task { @MainActor [weak self] in
                let filed = await HomeRecentMeetingLoader.loadFiledKnowledgeBases(
                    for: loaded.recent,
                    knowledgeBases: enabledKBs,
                    makeStore: makeStore
                )
                guard !Task.isCancelled, let self, self.recentLoadRevision == revision else { return }
                var merged = filed
                for (folder, localNames) in self.locallyFiledKnowledgeBases {
                    for name in localNames where enabledNames.contains(name) {
                        if !(merged[folder]?.contains(name) ?? false) {
                            merged[folder, default: []].append(name)
                        }
                    }
                }
                self.filedKnowledgeBases = merged
                self.renderSnapshot()
            }
        }
    }

    func renderSnapshot() {
        let upcoming: [HomeUpcomingMeeting] = services.upcomingOccurrences().map { occurrence in
            HomeUpcomingMeeting(
                occurrence: occurrence,
                isAutoRecordEnabled: services.isAutoRecordEnabled(occurrence.id),
                hasPrepNotes: prepNotesStore.hasNotes(for: occurrence.id)
            )
        }

        let live = services.liveRecording()
        let keepAwakeRemaining = services.keepAwakeRemaining()
        let attention = HomeAttentionBuilder.build(
            requiredPermissions: settings.requiredPermissions,
            permissionSnapshot: services.permissionSnapshot(),
            meetingsEnabled: settings.meetingsEnabled,
            dictationEnabled: settings.dictationEnabled,
            summaryTool: settings.summaryTool,
            ollamaModel: settings.ollamaModel,
            dictationPolishTool: settings.dictationPolishToolInEffect(keys: apiKeys),
            hasKey: apiKeys.saved.contains,
            keyRejected: { [apiKeys] in apiKeys.keyState(for: $0) == .rejected },
            shellPaths: shellPaths,
            onDeviceAvailable: services.onDeviceAvailable(),
            openWordReviewCount: openWordReviewCount,
            keepAwakeRemaining: settings.keepAwakeEnabled ? nil : keepAwakeRemaining,
            readyUpdate: services.readyUpdate()
        )

        let enabledKBs = settings.enabledKnowledgeBases
        let askKBs = settings.askKnowledgeBases
        let summaryTool = settings.summaryTool
        let canAsk = (settings.meetingsEnabled || !askKBs.isEmpty) && summaryTool != .appleOnDevice
        let canSendToKB = !enabledKBs.isEmpty && summaryTool != .appleOnDevice
        let quickActions = HomeQuickActionsBuilder.build(
            meetingsEnabled: settings.meetingsEnabled,
            isRecording: live != nil,
            keepAwakeEnabled: settings.keepAwakeEnabled,
            keepAwakeRemaining: keepAwakeRemaining,
            screenshotsEnabled: settings.screenshotShortcutsEnabled,
            clipboardEnabled: settings.clipboardHistoryEnabled,
            launcherEnabled: settings.launcherEnabled
        )
        let dictationHint: String?
        if settings.dictationEnabled && !settings.meetingsEnabled {
            if settings.dictationKeyMode == .fn {
                dictationHint = "Hold Fn to dictate"
            } else {
                dictationHint = settings.keyCombination(for: .dictation).map { "Hold \($0.compactLabel) to dictate" }
            }
        } else {
            dictationHint = nil
        }

        let recentWithFiling: [HomeRecentMeeting] = recentMeetings.map { meeting in
            var copy = meeting
            copy.filedInKnowledgeBases = enabledKBs.isEmpty ? [] : (filedKnowledgeBases[meeting.folder] ?? [])
            return copy
        }

        let snapshot = HomeSnapshot(
            // Home shows no seconds, so two renders in one minute are equal and rebuild nothing.
            now: Date(timeIntervalSinceReferenceDate: floor(now().timeIntervalSinceReferenceDate / 60) * 60),
            calendar: calendar(),
            meetingsEnabled: settings.meetingsEnabled,
            liveRecording: live,
            calendarAccess: services.calendarAccess(),
            upcomingMeetings: upcoming,
            recentMeetings: recentWithFiling,
            recentMeetingsState: recentMeetingsState,
            attentionItems: attention,
            lastDictationText: services.lastDictationText(),
            canAsk: canAsk,
            hasAskKnowledgeBases: !askKBs.isEmpty,
            canSendToKnowledgeBase: canSendToKB,
            quickActions: quickActions,
            dictationHint: dictationHint
        )
        workspaceWindow.renderHome(snapshot)
    }

    func setHomeVisible(_ visible: Bool) {
        guard visible != isHomeVisible else { return }
        isHomeVisible = visible
        cancelMinuteTicker?()
        cancelMinuteTicker = nil
        guard visible else { return }
        let firstFire = Self.nextMinuteBoundary(after: now())
        cancelMinuteTicker = scheduleTimer(firstFire, 60) { [weak self] in
            self?.renderSnapshot()
        }
    }

    func openPrepSheet(for occurrence: CalendarOccurrence) {
        let meetingsRoot = settings.meetingsFolder
        let knowledgeBases = settings.enabledKnowledgeBases
        let currentNow = now()
        let currentCalendar = calendar()
        let sheet = MeetingPrepSheetController(
            occurrence: occurrence,
            now: currentNow,
            calendar: currentCalendar,
            isAutoRecordEnabled: services.isAutoRecordEnabled(occurrence.id),
            initialNotes: prepNotesStore.notes(for: occurrence.id),
            summaryTool: settings.summaryTool,
            summaryEngines: services.summaryEngines,
            loadContext: {
                await MeetingPrepLoader().load(
                    occurrence: occurrence,
                    meetingsRoot: meetingsRoot,
                    knowledgeBases: knowledgeBases,
                    calendar: currentCalendar
                )
            },
            briefGenerator: prepBriefGenerator,
            saveDebounce: prepSheetSaveDebounce,
            onSetAutoRecord: { [weak self] enabled in
                self?.services.setAutoRecord(enabled, occurrence.id)
            },
            onSaveNotes: { [weak self] text in
                guard let self else { return }
                let hadNotes = self.prepNotesStore.hasNotes(for: occurrence.id)
                self.prepNotesStore.save(text, for: occurrence)
                if hadNotes != self.prepNotesStore.hasNotes(for: occurrence.id) {
                    self.renderSnapshot()
                }
            },
            toggleActionItem: { [weak self] item, done in
                try MeetingActionItemStateStore.setDone(done, for: item)
                self?.services.onActionItemToggled()
            },
            onOpenMeeting: { [weak self] folder in
                self?.services.openMeeting(folder)
            },
            onDismiss: { [weak self] sheetWindow in
                self?.workspaceWindow.endPrepSheet(sheetWindow)
            }
        )
        workspaceWindow.presentPrepSheet(sheet)
    }

    static func nextMinuteBoundary(after date: Date) -> Date {
        let seconds = date.timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: (floor(seconds / 60) + 1) * 60)
    }

    static let defaultTimerScheduler: TimerScheduler = { fireDate, interval, callback in
        let timer = Timer(fire: fireDate, interval: interval, repeats: interval > 0) { _ in
            Task { @MainActor in callback() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }
}
