import Cocoa

@MainActor
final class HomeCoordinator {
    struct Services {
        var permissionSnapshot: () -> PermissionSnapshot?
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
        var startAdHocRecording: () -> Void
        var showRecordingControls: () -> Void
        var stopRecording: () -> Void
        var recordOccurrence: (CalendarOccurrence, String?) -> Void
        var setAutoRecord: (Bool, CalendarOccurrence.ID) -> Void
        var openMeeting: (MeetingFolder) -> Void
        var openAllMeetings: () -> Void
        var copyLastDictation: (String) -> Void
        var onActionItemToggled: () -> Void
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
    private var openWordReviewCount = 0
    private var recentLoadTask: Task<Void, Never>?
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
        workspaceWindow.homeActions = HomeActions(
            onOpenPermissions: { [weak self] in self?.onOpenSettingsPage(.permissions) },
            onOpenAI: { [weak self] in self?.onOpenSettingsPage(.ai) },
            onOpenCalendarSettings: { [weak self] in self?.onOpenSettingsPage(.meetings) },
            onOpenMeetingsSettings: { [weak self] in self?.onOpenSettingsPage(.meetings) },
            onOpenWordReview: { [weak self] in self?.services.openWordReview() },
            onTurnOffKeepAwake: { [weak self] in self?.services.turnOffKeepAwake() },
            onStartAdHocRecording: { [weak self] in self?.services.startAdHocRecording() },
            onShowRecordingControls: { [weak self] in self?.services.showRecordingControls() },
            onStopRecording: { [weak self] in self?.services.stopRecording() },
            onRecordOccurrence: { [weak self] occurrence in
                self?.services.recordOccurrence(occurrence, nil)
            },
            onPrepOccurrence: { [weak self] occurrence in
                self?.openPrepSheet(for: occurrence)
            },
            onToggleAutoRecord: { [weak self] occurrence, enabled in
                self?.services.setAutoRecord(enabled, occurrence.id)
            },
            onOpenMeeting: { [weak self] folder in self?.services.openMeeting(folder) },
            onOpenAllMeetings: { [weak self] in self?.services.openAllMeetings() },
            onCopyLastDictation: { [weak self] text in self?.services.copyLastDictation(text) }
        )
        apiKeys.addObserver { [weak self] in self?.renderSnapshot() }
        shellPaths.addObserver { [weak self] in self?.renderSnapshot() }
    }

    func shutDown() {
        setHomeVisible(false)
        recentLoadTask?.cancel()
        recentLoadTask = nil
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
        let root = settings.meetingsFolder
        let knownWordsURL = settings.knownWordsFile
        let activeRecording = services.activeRecordingFolder()
        let processing = services.processingMeetings()
        let currentCalendar = calendar()
        recentLoadTask?.cancel()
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
            self.openWordReviewCount = loaded.openWordReviewCount
            self.renderSnapshot()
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

        let attention = HomeAttentionBuilder.build(
            requiredPermissions: settings.requiredPermissions,
            permissionSnapshot: services.permissionSnapshot(),
            meetingsEnabled: settings.meetingsEnabled,
            dictationEnabled: settings.dictationEnabled,
            summaryTool: settings.summaryTool,
            dictationPolishTool: settings.dictationPolishToolInEffect(keys: apiKeys),
            hasKey: apiKeys.saved.contains,
            keyRejected: { [apiKeys] in apiKeys.keyState(for: $0) == .rejected },
            shellPaths: shellPaths,
            onDeviceAvailable: services.onDeviceAvailable(),
            openWordReviewCount: openWordReviewCount,
            keepAwakeRemaining: services.keepAwakeRemaining()
        )

        let snapshot = HomeSnapshot(
            now: now(),
            calendar: calendar(),
            meetingsEnabled: settings.meetingsEnabled,
            liveRecording: services.liveRecording(),
            calendarAccess: services.calendarAccess(),
            upcomingMeetings: upcoming,
            recentMeetings: recentMeetings,
            attentionItems: attention,
            lastDictationText: services.lastDictationText()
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
            onRecordNow: { [weak self] notes in
                self?.services.recordOccurrence(occurrence, notes)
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
