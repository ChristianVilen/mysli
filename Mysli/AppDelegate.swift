import Cocoa
import os
import UserNotifications

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private let launchDate = Date()
    private let logFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/\(Bundle.main.appName)", isDirectory: true)
    private lazy var logFiles = LogFiles(folder: logFolder, onFailure: { LogOutput.shared.reportFileFailure($0) })
    private lazy var logReader = LogFileReader(folder: logFolder)
    private lazy var logWindow = LogWindowController(
        reader: logReader, launchDate: launchDate,
        deleteLogs: { [logFiles] in try await logFiles.deleteAll() }
    )
    private lazy var stateLog = AppStateLog(setup: { [unowned self] in
        AppStateLog.Setup(tools: settings.enabledTools, summaryTool: settings.summaryTool, polishTool: dictationPolishLauncher.tool,
                          meetingLanguage: settings.meetingLanguage, dictationLanguage: settings.dictationLanguage,
                          keys: Dictionary(uniqueKeysWithValues: LLMProvider.allCases.map { ($0, .init(of: $0, in: apiKeys)) }),
                          speechModels: speechModels.state)
    })
    private lazy var problemReportWindow = ProblemReportWindowController(reader: logReader, launchDate: launchDate)
    private var statusItem: NSStatusItem!
    private let appName = Bundle.main.appName
    private lazy var hotkeyManager = HotkeyManager(combinations: { [settings] in settings.shortcutCombinations })
    private let settings = Settings()
    private let httpTransport = URLSessionTransport()
    private lazy var apiKeys = APIKeys(store: KeychainAPIKeyStore(), check: APIKeyEntry.providerCheck(transport: httpTransport))
    private lazy var tools = ToolController(settings: settings,
        applyEffect: { [weak self] in self?.applyToolEffect($0, enabled: $1) },
        setCalendarReminders: { [weak self] in await self?.calendarReminders?.setEnabled($0) })
    private let imageStore = ImageStore()
    private lazy var captureFlow = CaptureFlow(
        selection: SelectionSession(),
        capture: CaptureManager(store: imageStore),
        thumbnails: thumbnailStack,
        thumbnailDuration: { [settings] in settings.thumbnailDuration },
        endMenuTracking: { [weak self] in await self?.endMenuTracking() },
        extraExcludedWindowIDs: { [weak self] in
            guard let windowNumber = self?.launcherPanel?.windowNumber, windowNumber > 0 else { return [] }
            return [CGWindowID(windowNumber)]
        }
    )
    private lazy var thumbnailStack = ThumbnailStackManager(store: imageStore)
    private var editorWindows: [EditorWindow] = []
    private let activeRecordingMeeting = OSAllocatedUnfairLock<MeetingFolder?>(initialState: nil)
    private lazy var keepAwake = KeepAwakeController(keepDisplayAwake: settings.keepDisplayAwake,
                                                     rekku: RekkuAwakeMonitor())
    private var windowTilingIfLoaded: WindowTilingController?
    private var windowTiling: WindowTilingController {
        if let existing = windowTilingIfLoaded { return existing }
        let controller = WindowTilingController()
        windowTilingIfLoaded = controller
        return controller
    }
    private let clipboardHistory = ClipboardHistoryController()
    private lazy var clipboardPanel = ClipboardPanel(controller: clipboardHistory)
    private lazy var launcherAppIndex = LauncherAppIndex()
    private let protectedFoldersAllowed = OSAllocatedUnfairLock(initialState: false)
    private lazy var launcherFileIndex = LauncherFileIndex(
        excludedFolder: settings.meetingsFolder,
        allowsProtectedFolders: { [protectedFoldersAllowed] in protectedFoldersAllowed.withLock { $0 } }
    )
    private var launcherFileIndexStarted = false
    private lazy var launcherFrecency = LauncherFrecencyStore()
    private lazy var launcherEmojiIndex = LauncherEmojiIndex()
    private lazy var launcherContentLoader = SystemFileContentLoader(excludedFolder: settings.meetingsFolder)
    private var launcherController: LauncherController?
    private var launcherPanel: LauncherPanel?
    private lazy var knownWords = KnownWordsFile(url: { [settings] in settings.knownWordsFile })
    private lazy var whisperTranscriber = WhisperKitTranscriber()
    private lazy var dictationKeys = SystemDictationKeyInput(manager: hotkeyManager, mode: settings.dictationKeyMode)
    private lazy var dictationContext = DictationContext(knownWords: knownWords,
        nearbyText: { [settings] in settings.dictationNearbyText },
        polishTool: { [dictationPolishLauncher] in dictationPolishLauncher.tool })
    private lazy var dictationPasteboard = DictationPasteboard(schedule: { DictationTimer.schedule($0, $1) },
        adoptOwnWrite: { [clipboardHistory] in clipboardHistory.adoptOwnWrite($0) })
    private lazy var microphones = CoreAudioMicrophones()
    private let onDevicePolisher = AppleOnDevicePolisher()
    private lazy var dictationPolishLauncher = DictationPolishLauncher(
        keys: apiKeys, transport: httpTransport,
        chosenTool: { [settings] in settings.dictationPolishTool },
        anthropicModel: { [settings] in settings.dictationAnthropicModel },
        geminiModel: { [settings] in settings.dictationGeminiModel },
        onDevicePolisher: onDevicePolisher,
        launchProcess: { try await DictationClaudeProcess.launch() })
    private lazy var dictationPolisher: DictationPolisher = {
        let polisher = DictationPolisher(
            launch: { [dictationPolishLauncher] in try await dictationPolishLauncher.launch() },
            tool: { [dictationPolishLauncher] in dictationPolishLauncher.tool })
        dictationPolishLauncher.onPathChange = { [weak polisher] in polisher?.replaceIdleChild() }
        return polisher
    }()
    private lazy var dictation: DictationController = DictationController(
        keys: dictationKeys,
        recorder: DictationMicrophone(microphones: microphones,
                                      selectedMicrophone: { [settings] in settings.microphone }),
        microphones: microphones,
        selectMicrophone: { [weak self] in self?.chooseMicrophone($0) },
        speech: DictationSpeech(transcriber: whisperTranscriber,
                                language: { [settings] in settings.dictationLanguage }),
        polisher: dictationPolisher, paster: dictationPasteboard, targeting: dictationContext,
        now: { ProcessInfo.processInfo.systemUptime }, schedule: { DictationTimer.schedule($0, $1) },
        prepareText: { [dictationContext] in await dictationContext.prepareText($0, languageCode: $1, for: $2) },
        keepUnpasted: { [clipboardHistory] in clipboardHistory.keep($0.value) })
    private lazy var dictationPanel = DictationPanel()
    private lazy var dictationSetup = DictationSetup(settings: settings, permissions: permissions, controller: dictation,
        toolsAreChosen: { [unowned self] in onboarding.toolsAreChosen },
        configureKey: { [dictationKeys] in dictationKeys.configure(mode: $0) },
        requestFnPermission: { [weak self] in self?.permissions.requestInputMonitoring() })
    private var dictationPermissionTask: Task<Void, Never>?
    private var dictationQuitWait: Task<Void, Never>?
    private lazy var whisperLiveTranscriber = WhisperLiveTranscriber(
        recognizer: WhisperLiveRemoteRecognizer(transcriber: whisperTranscriber))
    private lazy var meetingRecorder = MeetingRecorder(
        permissions: permissions,
        root: { [settings] in settings.meetingsFolder },
        language: { [settings] in settings.meetingLanguage },
        microphone: { [settings, microphones] in
            MicrophoneChoice(selected: settings.microphone, devices: microphones.inputDevices())
        },
        isLidClosed: MacLid.isClosed,
        liveTranscriber: FixedLanguageLiveTranscriber(whisper: whisperLiveTranscriber),
        automaticLiveTranscriber: whisperLiveTranscriber,
        teamsSpeakerNamesEnabled: { [settings] in settings.teamsSpeakerNamesEnabled },
        earlyTranscript: { [whisperTranscriber] in
            EarlyTranscriptWorker(meeting: $0, transcriber: whisperTranscriber, language: $1)
        }
    )
    private lazy var meetingTranscribers: [any Transcribing] = [whisperTranscriber, SpeechTranscriberAdapter()]
    private let roomLabeller = SpeakerKitRoomLabeller()
    private lazy var speechModels = SpeechModels(
        meetingTranscribers: meetingTranscribers, dictationTranscriber: whisperTranscriber, roomLabeller: roomLabeller,
        needs: { [settings] in
            SpeechModelNeeds(meetingLanguage: settings.meetingsEnabled ? settings.meetingLanguage : nil,
                             dictation: settings.dictationEnabled)
        },
        mayDownload: { [unowned self] in onboarding.toolsAreChosen },
        isBusy: { [unowned self] in
            meetingRecorder.phase != .idle || meetingNotes.isBusy || ![.disabled, .idle].contains(dictation.presentation)
        })
    private lazy var meetingNotes = MeetingNotesController(
        recorder: meetingRecorder,
        root: { [settings] in settings.meetingsFolder },
        processor: MeetingProcessor(transcribers: meetingTranscribers,
                                    roomLabeller: roomLabeller,
                                    summarizer: Summarizer(
                                        keys: apiKeys.store, transport: httpTransport, shellPaths: .shared,
                                        context: MeetingContextFile(url: { [settings] in settings.meetingContextFile }),
                                        onDeviceModel: onDevicePolisher),
                                    knownWords: { [knownWords] in try knownWords.load() },
                                    knowledgeBases: { [settings] in settings.summaryContextKnowledgeBases },
                                    isOrdinary: OrdinaryWords.dictionaryCheck(language: { [settings] in settings.meetingLanguage }),
                                    language: { [settings] in settings.meetingLanguage }),
        wordsToCheck: { [knownWords] in WordReview.openQuestionCount(of: $0, knownWords: knownWords.read()) },
        listMeetings: MeetingListing.backgroundRunner(knownWords: { [knownWords] in knownWords.read() }),
        summaryEngines: { [settings] in settings.summaryEngines },
        summaryStyle: { [settings] in settings.summaryStyle },
        summaryLanguage: { [settings] in settings.summaryLanguage },
        isScreenShared: { ScreenShareObserver.isSharingNow() },
        upcomingOccurrences: { [weak self] in self?.calendarReminders?.upcomingOccurrences ?? [] },
        sleepPreventer: IOKitSleepPreventer(log: .meeting)
    )
    private lazy var meetingControlsPanel = MeetingControlsPanel(
        recorder: meetingRecorder, settings: settings,
        liveRemoteWorker: LiveRemoteWhisperWorker(recognizer: WhisperLiveRemoteRecognizer(transcriber: whisperTranscriber)))
    private lazy var screenshotFlights = ScreenshotFlights(controls: meetingControlsPanel, recorder: meetingRecorder,
                                                           save: meetingNotes.attachScreenshotToActiveMeeting)
    private lazy var notesHosting = MeetingNotesHosting(panel: meetingControlsPanel, recorder: meetingRecorder,
                                                        notes: meetingNotes,
                                                        showInViewer: { [weak self] in self?.viewMeeting($0, pane: .notes) })
    private lazy var screenShareObserver: any ScreenShareObserving = ScreenShareObserver(
        isRecorderBusy: { [unowned self] in meetingRecorder.phase != .idle },
        isEnabled: { [settings] in settings.autoHidePillWhenSharing },
        onSharingChanged: { [weak self] in self?.meetingRecorder.setScreenSharing($0) }
    )
    private lazy var backgroundGenerator = MeetingBackgroundGenerator(keys: apiKeys.store, transport: httpTransport, shellPaths: .shared)
    private lazy var meetingAsker = MeetingAsker(keys: apiKeys.store, transport: httpTransport, shellPaths: .shared)
    private lazy var knowledgeBaseFiler = KnowledgeBaseFiler(
        keys: apiKeys.store, transport: httpTransport, shellPaths: .shared,
        isOrdinary: OrdinaryWords.dictionaryCheck(language: { [settings] in settings.meetingLanguage })
    )
    private lazy var homeCoordinator = HomeCoordinator(
        settings: settings,
        apiKeys: apiKeys,
        shellPaths: .shared,
        workspaceWindow: workspaceWindow,
        onOpenSettingsPage: { [weak self] page in
            self?.settingsWindow.show(page)
            Task { await self?.calendarReminders?.refresh() }
        },
        prepBriefGenerator: MeetingPrepBriefGenerator(keys: apiKeys.store, transport: httpTransport, shellPaths: .shared),
        services: HomeCoordinator.Services(
            permissionSnapshot: { [weak self] in
                guard let self, self.permissionHandlingEnabled else { return nil }
                return self.permissions.snapshot
            },
            readyUpdate: { [weak self] in self?.updates.readyUpdate },
            restartToUpdate: { [weak self] in self?.updates.restartToInstallUpdate() },
            onDeviceAvailable: { [onDevicePolisher] in onDevicePolisher.isAvailable },
            keepAwakeRemaining: { [weak self] in self?.keepAwake.activeSessionLabel },
            liveRecording: { [weak self] in
                guard let self, self.meetingRecorder.phase.isCapturing else { return nil }
                return HomeLiveRecording(
                    title: self.meetingRecorder.displayTitle ?? "Meeting Recording",
                    isPaused: self.meetingRecorder.phase == .paused
                )
            },
            activeRecordingFolder: { [weak self] in self?.meetingRecorder.activeMeeting },
            processingMeetings: { [weak self] in self?.meetingNotes.activeJobMeetings ?? [] },
            calendarAccess: { [weak self] in
                guard let self else { return .notDetermined }
                return self.calendarReminders?.calendarAccess ?? self.calendarSource.authorization
            },
            upcomingOccurrences: { [weak self] in self?.calendarReminders?.upcomingOccurrences ?? [] },
            isAutoRecordEnabled: { [weak self] in self?.calendarReminders?.isAutoRecordEnabled(for: $0) ?? false },
            lastDictationText: { [weak self] in self?.dictation.lastDictation?.selectedText.value },
            summaryEngines: { [weak self] in await self?.makeSummaryEngines() ?? [] },
            refreshCalendarReminders: { [weak self] in Task { await self?.calendarReminders?.refresh() } },
            openWordReview: { [weak self] in self?.wordReviewWindow.show(nil) },
            turnOffKeepAwake: { [weak self] in self?.keepAwake.deactivate() },
            toggleKeepAwake: { [weak self] in
                guard let self else { return }
                if self.keepAwake.activeSessionLabel != nil {
                    self.keepAwake.deactivate()
                } else {
                    self.keepAwake.select(.timed(60 * 60))
                }
            },
            startAdHocRecording: { [weak self] in Task { await self?.meetingRecorder.startManually(from: .home) } },
            togglePauseRecording: { [weak self] in self?.meetingRecorder.togglePause() },
            showRecordingControls: { [weak self] in self?.meetingRecorder.showControls() },
            stopRecording: { [weak self] in self?.meetingRecorder.stopRecording(source: .home) },
            recordOccurrence: { [weak self] occurrence in
                Task { _ = await self?.calendarReminders?.startRecording(for: occurrence) }
            },
            setAutoRecord: { [weak self] enabled, id in
                self?.calendarReminders?.setAutoRecord(enabled, for: id)
            },
            openMeeting: { [weak self] folder in self?.viewMeeting(folder) },
            openAllMeetings: { [weak self] in self?.showMeetings() },
            copyLastDictation: { [weak self] text in self?.copyLastDictation(text) },
            takeScreenshot: { [weak self] in self?.startCapture(.interactive) },
            openClipboard: { [weak self] in self?.toggleClipboardPanel() },
            openLauncher: { [weak self] in self?.toggleLauncherPanel() },
            onActionItemToggled: { [weak self] in self?.workspaceWindow.refreshMeetings() }
        )
    )
    private lazy var workspaceWindow: WorkspaceWindowController = makeWorkspaceWindow()
    private lazy var featureSpotlights = FeatureSpotlightCoordinator(
        store: FeatureSpotlightStore(defaults: .standard),
        settings: settings,
        workspaceWindow: workspaceWindow,
        settingsWindow: settingsWindow,
        services: FeatureSpotlightCoordinator.Services(
            onboardingFinished: { [unowned self] in onboarding.isFinished },
            hasActiveSheet: { [unowned self] target in
                switch target {
                case .workspace: workspaceWindow.hasActiveSheet
                case .settings: settingsWindow.hasActiveSheet
                }
            },
            accessibilityGranted: { [unowned self] in permissions.accessibility },
            onDeviceSummaryAvailable: { [onDevicePolisher] in onDevicePolisher.isAvailable },
            isRecordingOrDictating: { [unowned self] in
                meetingRecorder.phase.isCapturing || ![.disabled, .idle].contains(dictation.presentation)
            },
            isScreenSharing: { ScreenShareObserver.isSharingNow() },
            requestAccessibility: { [weak self] in self?.permissionActions.accessibility() },
            onAvailabilityChanged: { [weak self] available in self?.statusMenu.setWhatsNewVisible(available) }
        )
    )
    private(set) var calendarReminders: CalendarReminderController?
    private var calendarReminderStartup: Task<Void, Never>?
    private lazy var wordReview = WordReviewController(
        root: { [settings] in settings.meetingsFolder },
        knownWords: knownWords,
        scanReviews: WordReview.backgroundRunner,
        isOrdinary: OrdinaryWords.dictionaryCheck(language: { [settings] in settings.meetingLanguage }),
        requestUpdate: { [weak self] in self?.meetingNotes.updateNotes($0) },
        viewMeeting: { [weak self] in self?.viewMeeting($0) }
    )
    private lazy var wordReviewWindow = WordReviewWindowController(controller: wordReview)
    private lazy var statusMenu = StatusMenu(sections: [
        EnabledMenuSection(meetingNotes, isEnabled: { [settings] in settings.meetingsEnabled }),
        ToolsMenuSection(isOn: { [settings] in settings.enabledTools.contains($0) },
                         combinations: { [settings] in settings.shortcutCombinations },
                         start: { [weak self] in self?.startFromMenuRow($0) }),
        EnabledMenuSection(MicrophoneMenuSection(microphones: microphones,
                                                 selected: { [settings] in settings.microphone },
                                                 choose: { [weak self] in self?.chooseMicrophone($0) }),
                           isEnabled: { [settings] in settings.meetingsEnabled || settings.dictationEnabled }),
        EnabledMenuSection(keepAwake, isEnabled: { [settings] in settings.keepAwakeEnabled })
    ])
    private lazy var onboarding = Onboarding(settings: settings, defaults: .standard, screenshotConflicts: { [hotkeyManager] in
        hotkeyManager.systemConflicts(among: Set(SystemShortcutConflictSpec.screenshots.shortcuts))
    })
    private lazy var updateRelaunch = UpdateRelaunchGate(activity: { [unowned self] in
        UpdateRelaunchGate.Activity(recorder: meetingRecorder.phase, dictation: dictation.presentation,
                                    pasteRestoreOwed: dictationPasteboard.isBusy,
                                    meetingNotesBusy: meetingNotes.isBusy || meetingNotes.isCleaningUpAudio,
                                    hasUnsavedTypedNotes: meetingNotes.hasUnsavedTypedNotes,
                                    editorOpen: !editorWindows.isEmpty)
    })
    private lazy var updates: AppUpdating = SparkleUpdater.start(relaunchGate: updateRelaunch,
                                                                 notifier: SystemNotifier.shared) ?? UpdatesOff()
    private lazy var permissionActions = PermissionActions(
        accessibility: { [weak self] in self?.permissions.requestAccessibility() },
        screenRecording: { [weak self] in self?.permissions.requestScreenRecording() },
        microphone: { [weak self] in Task { _ = await self?.permissions.requestMicrophone() } },
        calendar: { [weak self] in Task { await self?.permissions.requestCalendar() } },
        notifications: { [weak self] in Task { await self?.permissions.requestNotifications() } },
        keyboardSettings: { [weak self] in self?.permissions.openSettings(.keyboardShortcuts) },
        inputMonitoring: { [weak self] in self?.permissions.requestInputMonitoring() },
        filesAndFolders: { [weak self] in
            Task { @MainActor in
                await self?.permissions.requestFilesAndFolders()
                if self?.permissions.filesAndFolders == .granted, self?.launcherFileIndexStarted == true {
                    self?.launcherFileIndex.resyncProtectedFolders()
                }
            }
        })
    private lazy var settingsWindow = SettingsWindowController(settings: settings, apiKeys: apiKeys, shellPaths: .shared,
        ollamaModels: OllamaModels(transport: httpTransport, port: { [settings] in settings.ollamaPort }),
        backgroundGenerator: backgroundGenerator,
        knowledgeBaseDetector: KnowledgeBaseSetupAssistant(keys: apiKeys.store, transport: httpTransport, shellPaths: .shared),
        knownWordsFile: knownWords,
        onboarding: onboarding, permissionActions: permissionActions, microphones: microphones,
        meetingLanguages: AppleLiveTranscriber(), speechModels: speechModels,
        meetingAudio: MeetingAudioServices(count: MeetingAudioServices.countInTask { [weak self] in await self?.meetingNotes.audioUsage() },
                                           cleanUp: { [weak self] in await self?.meetingNotes.cleanUpAudio($0) }),
        onDeviceAvailable: { [onDevicePolisher] in onDevicePolisher.isAvailable }, updates: updates,
        moveToApplications: MoveToApplications().updatesCanFail(updaterIsOn: SparkleUpdater.hasFeed())
            ? { [weak self] in self?.moveToApplications() } : nil)
    private lazy var permissionGuide = PermissionGuideController(
        permissions: permissions, actions: permissionActions,
        required: { [unowned self] in onboarding.currentRequiredPermissions },
        systemSettings: { [window = SystemSettingsWindow()] in window.state() }, screens: SystemScreens(),
        schedule: { DictationTimer.schedule($0, $1) }, frameTicks: DisplayFrameTicks.start)
    private lazy var calendarSource = EventKitCalendarSource()
    private lazy var permissions = PermissionsManager(
        calendarAccess: { [unowned self] in calendarSource.authorization },
        requestCalendarAccess: { [unowned self] in await calendarSource.requestAccess() },
        notificationAccess: {
            NotificationAccess(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
        },
        requestNotificationAccess: {
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true
        },
        filesAndFoldersAccess: { [settings] in
            PermissionsManager.systemFilesAndFoldersAccess(requested: { settings.launcherProtectedFoldersRequested })
        },
        requestFilesAndFoldersAccess: { [settings] in
            await PermissionsManager.systemRequestFilesAndFoldersAccess(markRequested: {
                settings.launcherProtectedFoldersRequested = true
            })
        })
    // False until setupPermissions() reads the grants. Hotkey setup calls updateStatus() before that,
    // and grants that were not read yet must not show warnings or open screenshot setup.
    private var permissionHandlingEnabled = false
    // False until the launch passes the move question. A quit or Dock reopen before that
    // must not create lazy services or windows prematurely.
    private var servicesStarted = false

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard servicesStarted else { return true }
        guard !OrdinaryWindowActivation.shared.hasOpenWindows else { return true }
        if !onboarding.isFinished {
            settingsWindow.show()
        } else {
            workspaceWindow.show(.home)
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard servicesStarted else { return .terminateNow }
        if meetingNotes.hasUnsavedTypedNotes {
            let alert = NSAlert()
            alert.messageText = "Some meeting notes are not saved"
            alert.informativeText = "Keep editing to retry the save or copy your draft. Quit without saving discards the unsaved text."
            if meetingRecorder.phase.isCapturing {
                alert.informativeText += " The recording also stops, and processing resumes when \(appName) opens again."
            }
            alert.addButton(withTitle: "Keep editing")
            alert.addButton(withTitle: "Quit without saving")
            NSApp.activate()
            if alert.runModal() == .alertSecondButtonReturn { return finishTermination() }
            for meeting in meetingNotes.unsavedNotesMeetings { openTypedNotes(meeting) }
            return .terminateCancel
        }
        guard meetingRecorder.phase.isCapturing else { return finishTermination() }
        let alert = NSAlert()
        alert.messageText = "Stop Recording and Quit?"
        alert.informativeText = "\(appName) is recording a meeting. If you quit, the recording stops, and \(appName) makes the notes the next time it opens."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn ? finishTermination() : .terminateCancel
    }

    private func finishTermination() -> NSApplication.TerminateReply {
        guard EditorWindow.mayQuit(with: editorWindows) else { return .terminateCancel }
        dictationPermissionTask?.cancel()
        dictation.shutDownForTermination()
        guard dictationPasteboard.isBusy else { return .terminateNow }
        if dictationQuitWait == nil {
            dictationQuitWait = Task { [dictationPasteboard] in
                await dictationPasteboard.whenIdle()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if servicesStarted {
            dictationPermissionTask?.cancel()
            dictation.shutdown()
            dictationPanel.close()
            hotkeyManager.stop()
            windowTilingIfLoaded?.stopObserving()
            keepAwake.deactivate()
            keepAwake.stopObserving()
            clipboardHistory.disable()
            if settings.launcherEnabled || launcherController != nil {
                launcherAppIndex.stop()
                launcherFileIndex.stop()
                launcherFrecency.flush()
            }
            launcherPanel?.close()
            calendarReminderStartup?.cancel()
            calendarReminders?.shutDown()
            homeCoordinator.shutDown()
            SystemNotifier.shared.onCalendarReminder = nil
            screenShareObserver.stop()
            meetingNotes.shutDown()
        }
        stateLog.quit()
        if !logFiles.flush(timeout: 2) {
            LogOutput.shared.reportFileFailure(POSIXError(.ETIMEDOUT))
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LogOutput.shared.enableFiles(logFiles)
        Log.app.notice("Mysli launched: version \(Bundle.main.shortVersion, privacy: .public), macOS \(ProcessInfo.processInfo.operatingSystemVersionString, privacy: .public)")
        stateLog.logPreviousRun(from: LogFileReader(folder: logFolder))
        // Before the status item and the setup guide, so that a move quits before anything starts.
        if MoveToApplications().askToMove(updaterIsOn: SparkleUpdater.hasFeed()) {
            NSApp.terminate(nil)
            return
        }
        servicesStarted = true
        setupMenuBar()
        homeCoordinator.start()
        setupThumbnailStack()
        setupKeepAwake()
        setupClipboardHistory()
        setupMeetingNotes()
        UNUserNotificationCenter.current().delegate = SystemNotifier.shared
        SystemNotifier.shared.onCheckWords = { [weak self] in self?.wordReviewWindow.show($0) }
        SystemNotifier.shared.onViewMeeting = { [weak self] in self?.viewMeeting($0) }
        SystemNotifier.shared.onRestartToUpdate = { [weak self] in self?.updates.restartToInstallUpdate() }
        setupCalendarReminders()
        setupHotkey()
        apiKeys.addObserver { [weak self] in self?.stateLog.setupMayHaveChanged() }
        Task { [apiKeys] in await apiKeys.load() }
        Task { await ShellToolPaths.shared.lookUp() }
        setupDictation()
        onboarding.onApplyChoices = { [weak self] in
            guard let self else { return }
            stateLog.onboardingChose($0.tools)
            tools.apply($0)
            // `apply` runs no effect for a tool that keeps its default, and these waited for the choice.
            dictationSetup.refresh()
            if settings.meetingsEnabled { meetingNotes.resumeUnfinished() }
            speechModels.update()
        }
        setupSpeechModels()
        setupPermissions()
        featureSpotlights.start()
        if settings.clipboardHistoryEnabled {
            clipboardHistory.enable()
        }
        if settings.launcherEnabled {
            enableLauncher()
        }
        // Processing downloads a missing speech model, so before the choice it waits for `onApplyChoices`.
        if settings.meetingsEnabled, onboarding.toolsAreChosen { meetingNotes.resumeUnfinished() }
        stateLog.start()
    }

    private func setupCalendarReminders() {
        let notifications = CalendarReminderNotifications()
        let controller = CalendarReminderController(source: calendarSource, notifications: notifications,
            recorder: meetingRecorder, driver: CalendarReminderDriver(), settings: settings,
            store: CalendarReminderStore(defaults: .standard), notifier: SystemNotifier.shared)
        SystemNotifier.shared.onCalendarReminder = { [weak controller] action, token in
            await controller?.handle(action, token: token)
        }
        controller.onStatusChange = { [weak self, weak controller] in
            guard let controller else { return }
            self?.settingsWindow.showCalendarStatus(controller.status)
            self?.permissions.refresh()
            self?.homeCoordinator.renderSnapshot()
        }
        controller.onUpcomingChange = { [weak self] in
            self?.homeCoordinator.renderSnapshot()
        }
        controller.prepNotesForEvent = { [weak self] id in
            self?.homeCoordinator.prepNotesForEvent(id)
        }
        controller.clearPrepNotes = { [weak self] id in
            self?.homeCoordinator.clearPrepNotes(for: id)
        }
        calendarReminders = controller
        calendarReminderStartup = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            await self.calendarReminders?.resume()
            await notifications.prepare()
        }
    }

    private func setupPermissions() {
        permissionHandlingEnabled = true
        permissions.onChange = { [weak self] in self?.permissionsChanged() }
        permissions.onPaneOpened = { [weak self] in self?.permissionGuide.paneOpened($0) }
        permissions.startMonitoring()
        // An accessory app rarely becomes active, so also re-check every time
        // the status menu opens — otherwise a revocation made in System
        // Settings would leave the warning badge stale until Permissions opens.
        statusMenu.onMenuWillOpen = { [weak self] in
            self?.permissions.refresh()
            self?.hotkeyManager.isStatusMenuOpen = true
            self?.updateStatus()
            self?.featureSpotlights.refreshMenuAvailability()
        }
        statusMenu.onMenuDidClose = { [weak self] in self?.hotkeyManager.isStatusMenuOpen = false }
        Task {
            await permissions.refreshAndWait()
            stateLog.permissionsAtLaunch(permissions.snapshot)
            permissionsChanged()
            let destination = onboarding.launchDestination(for: permissions.snapshot)
            switch destination {
            case .onboarding: settingsWindow.show()
            case .permissions: settingsWindow.show(.permissions)
            case .none: break
            }
            // After the Mysli window shows, so that System Settings comes in front of it.
            if onboarding.guideMayResumeAtLaunch {
                permissionGuide.resumeAtLaunch(returningTo: destination == .none ? nil : settingsWindow.activeWindow)
            }
        }
    }

    private func applyToolEffect(_ tool: MysliTool, enabled: Bool) {
        switch tool {
        case .screenshots:
            hotkeyManager.screenshotsEnabled = enabled
            if !enabled { thumbnailStack.closeAll() }
        case .windows:
            hotkeyManager.tilingEnabled = enabled
            if !enabled { windowTilingIfLoaded?.stopObserving() }
        case .clipboard:
            hotkeyManager.clipboardHistoryEnabled = enabled
            if enabled {
                clipboardHistory.enable()
            } else {
                clipboardHistory.disable()
                if clipboardPanel.isVisible { clipboardPanel.dismiss() }
            }
        case .keepAwake:
            if !enabled { keepAwake.deactivate() }
        case .meetings:
            if enabled { meetingNotes.resumeUnfinished() }
            speechModels.update()
        case .dictation:
            dictationPermissionTask?.cancel()
            dictationSetup.refresh()
            if enabled, onboarding.isFinished { requestDictationAccess() }
            speechModels.update()
        case .launcher:
            hotkeyManager.launcherEnabled = enabled
            if enabled {
                enableLauncher()
            } else {
                disableLauncher()
            }
        }
    }

    private func setupSpeechModels() {
        speechModels.addObserver { [weak self] in self?.stateLog.setupMayHaveChanged() }
        speechModels.addObserver { [weak self] in
            // Dictation that stopped after a failed download starts again when Try Again brings the model.
            guard let self, speechModels.state == .ready, settings.dictationEnabled, permissionHandlingEnabled else { return }
            dictationSetup.refresh()
        }
        settingsWindow.onMeetingLanguageChanged = { [weak self] in self?.speechModels.update() }
        speechModels.update()
    }

    private func permissionsChanged() {
        stateLog.permissionsChanged(permissions.snapshot)
        let protectedAllowed = permissions.filesAndFolders == .granted
        let protectedChanged = protectedFoldersAllowed.withLock { current -> Bool in
            guard current != protectedAllowed else { return false }
            current = protectedAllowed
            return true
        }
        if protectedChanged, launcherFileIndexStarted {
            launcherFileIndex.resyncProtectedFolders()
        }
        dictationSetup.refresh()
        updateStatus()
        settingsWindow.renderPermissions(permissions.snapshot)
        permissionGuide.render(permissions.snapshot)
        homeCoordinator.renderSnapshot()
        featureSpotlights.refreshMenuAvailability()
        // A calendar grant from the Permissions page lets reminders that wait for access start.
        Task { await calendarReminders?.refresh() }
    }

    private func setupDictation() {
        dictationPanel.microphoneMenuItems = { [settings, microphones] target, action in
            MicrophoneOption.menuItems(selected: settings.microphone, devices: microphones.inputDevices(),
                                       target: target, action: action)
        }
        dictationPanel.onMicrophoneMenuWillOpen = { [weak self] in
            self?.dictation.pauseNoticeExpiry()
        }
        dictationPanel.onMicrophoneMenuDidClose = { [weak self] in
            self?.dictation.resumeNoticeExpiry()
        }
        dictationPanel.onSelectMicrophone = { [weak self] device in
            self?.dictation.switchMicrophone(to: device)
        }
        dictation.onChange = { [weak self] in
            guard let self else { return }
            dictationPanel.show(dictation.presentation)
            updateStatus()
            speechModels.activityChanged()
            homeCoordinator.renderSnapshot()
        }
        dictationKeys.onAvailabilityChange = { [weak self] in self?.updateStatus() }
        settingsWindow.onDictationKeyChanged = { [weak self] in
            guard let self else { return }
            dictationPermissionTask?.cancel()
            dictationSetup.refresh()
            if settings.dictationEnabled, onboarding.isFinished { requestDictationAccess() }
        }
        settingsWindow.onDictationPolishToolChanged = { [weak self] in
            self?.dictationPolishLauncher.toolChanged()
        }
        settingsWindow.onDictationKeyboardSettings = { [weak self] in self?.permissions.openSettings(.keyboard) }
        ShellToolPaths.shared.addObserver { [weak self] in
            guard let self, settings.dictationEnabled else { return }
            dictationPolisher.retryIfNeeded()
        }
    }

    private func requestDictationAccess() {
        dictationPermissionTask?.cancel()
        dictationPermissionTask = Task { [weak self] in await self?.dictationSetup.requestAccess() }
    }

    private func showScreenshotSetupIfNeeded() {
        guard permissionHandlingEnabled, !settings.didShowScreenshotShortcutSetup,
              hotkeyManager.issues.contains(where: { $0.shortcut.isScreenshot && $0.isDefaultSystemConflict }) else { return }
        settingsWindow.showScreenshotSetupIfNeeded(issues: hotkeyManager.issues)
    }

    private func scheduleScreenshotSetup() {
        guard permissionHandlingEnabled, !settings.didShowScreenshotShortcutSetup else { return }
        // Default mode waits for menu tracking and window-close handling to finish.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.showScreenshotSetupIfNeeded() }
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatus()
        statusMenu.onOpenHome = { [weak self] in self?.workspaceWindow.show(.home) }
        statusMenu.onShowSettings = { [weak self] in
            self?.settingsWindow.show(.general)
            Task { await self?.calendarReminders?.refresh() }
        }
        statusMenu.onShowWhatsNew = { [weak self] in
            self?.featureSpotlights.presentManual()
        }
        statusMenu.onCheckForUpdates = { [weak self] in self?.checkForUpdates() }
        statusMenu.onRestartToUpdate = { [weak self] in self?.updates.restartToInstallUpdate() }
        statusItem.menu = statusMenu.menu
        NSApp.mainMenu = statusMenu.applicationMenu()
        tools.onChange = { [weak self] in
            guard let self else { return }
            settingsWindow.refresh()
            permissions.refresh()
            permissionsChanged()
        }
        workspaceWindow.attachSettings(settingsWindow)
        settingsWindow.onOnboardingFinished = { [weak self] in
            self?.featureSpotlights.refreshMenuAvailability()
        }
        settingsWindow.onToolChanged = { [weak self] in self?.tools.setEnabled($0, enabled: $1) }
        settingsWindow.onCalendarRemindersChanged = { [weak self] enabled in
            self?.tools.setCalendarReminders(enabled)
        }
        settingsWindow.onCalendarReminderRulesChanged = { [weak self] in
            Task { await self?.calendarReminders?.refresh() }
        }
        settingsWindow.onPermissionsVisibilityChanged = { [weak self] visible in
            guard let self else { return }
            if visible {
                permissions.refresh()
                permissionsChanged()
                permissions.startPolling(for: .permissionsPage)
            } else {
                permissions.stopPolling(for: .permissionsPage)
            }
        }
        settingsWindow.onMeetingsFolderChanged = { [weak self] _ in
            guard let self else { return }
            self.meetingNotes.meetingsFolderChanged()
            self.workspaceWindow.refreshMeetings()
            self.homeCoordinator.refresh(reloadMeetings: true)
            if self.settings.launcherEnabled || self.launcherController != nil {
                self.launcherFileIndex.updateExcludedFolder(self.settings.meetingsFolder)
                self.launcherContentLoader.updateExcludedFolder(self.settings.meetingsFolder)
            }
        }
        settingsWindow.onActionItemsViewChanged = { [weak self] in self?.workspaceWindow.refreshMeetings() }
        settingsWindow.onKnowledgeBasesChanged = { [weak self] in
            self?.workspaceWindow.refreshMeetings()
            self?.homeCoordinator.refresh(reloadMeetings: self?.homeCoordinator.isHomeVisible == true)
            self?.featureSpotlights.refreshMenuAvailability()
        }
        settingsWindow.onLiveTranslationTargetChanged = { [weak self] target in
            guard let self, self.settings.meetingsEnabled else { return }
            self.meetingControlsPanel.setLiveTranslationTarget(target)
        }
        settingsWindow.onAutoHidePillWhenSharingChanged = { [weak self] in
            self?.screenShareObserver.reconcile()
        }
        settingsWindow.onShortcutsChanged = { [weak self] in
            guard let self else { return }
            hotkeyManager.refresh()
            dictationSetup.refresh()
            updateStatus()
        }
        settingsWindow.onShortcutRecordingChanged = { [weak self] recording in
            self?.hotkeyManager.isSuspended = recording
        }
        settingsWindow.onClearLauncherHistory = { [weak self] in
            guard let self else { return }
            if let controller = self.launcherController {
                controller.clearHistory()
            } else {
                self.launcherFrecency.clear()
            }
        }
        statusMenu.onShowLog = { [weak self] in self?.logWindow.show() }
        statusMenu.onAllowPermission = { [weak self] in self?.permissionActions.allow($0) }
        statusMenu.onReportProblem = { [weak self] in self?.showProblemReport(from: .statusMenu) }
        settingsWindow.onReportProblem = { [weak self] in self?.showProblemReport(from: .settingsHelp) }
        statusMenu.onOpenKeyboardSettings = { [weak self] in self?.permissions.openSettings(.keyboardShortcuts) }
        statusMenu.onShowScreenshotShortcuts = { [weak self] in self?.settingsWindow.show(.screenshots) }
        statusMenu.onShowLauncherShortcuts = { [weak self] in self?.settingsWindow.show(.launcher) }
        updates.onReadyUpdateChange = { [weak self] in self?.readyUpdateChanged() }
        readyUpdateChanged()
    }

    private func readyUpdateChanged() {
        statusMenu.showReadyUpdate(updates.readyUpdate)
        settingsWindow.refreshUpdates()
        homeCoordinator.renderSnapshot()
    }

    private func moveToApplications() {
        let mover = MoveToApplications()
        guard mover.confirmMoveWhileRunning() else { return }
        let move = { if mover.moveNow() { NSApp.terminate(nil) } }
        if !updateRelaunch.shouldPostpone(relaunch: move) { move() }
    }

    private func checkForUpdates() {
        guard updates.isAvailable else {
            let alert = NSAlert()
            alert.messageText = "Updates are off in this build"
            alert.informativeText = "\(appName) \(updates.version)"
            alert.addButton(withTitle: "OK")
            NSApp.activate()
            alert.runModal()
            return
        }
        updates.checkForUpdates()
    }

    private func setupClipboardHistory() {
        clipboardPanel.bindController()
        clipboardHistory.onPasteNotAllowed = { [weak self] in
            self?.permissions.refresh()
            self?.settingsWindow.show(.permissions)
        }

        imageStore.onDeletedHash = { [weak self] hash in
            self?.clipboardHistory.removeItem(hash: hash)
        }
    }

    private func setupHotkey() {
        hotkeyManager.onChange = { [weak self] in self?.updateStatus() }
        hotkeyManager.onAction = { [weak self] in self?.perform($0) }
        hotkeyManager.screenshotsEnabled = settings.screenshotShortcutsEnabled
        hotkeyManager.tilingEnabled = settings.windowTilingEnabled
        hotkeyManager.clipboardHistoryEnabled = settings.clipboardHistoryEnabled
        hotkeyManager.launcherEnabled = settings.launcherEnabled
        hotkeyManager.start()
    }

    private func perform(_ action: HotkeyAction, fromMenuRow: Bool = false) {
        switch action {
        case .captureArea: startCapture(.interactive, fromMenuRow: fromMenuRow)
        case .captureFullScreen: startCapture(.fullScreen, fromMenuRow: fromMenuRow)
        case .tile(let tilingAction): tile(tilingAction)
        case .showClipboardHistory: afterMenuTracking { [weak self] in self?.toggleClipboardPanel() }
        case .toggleLauncher: toggleLauncherPanel()
        case .toggleEmojiPicker: toggleEmojiPickerPanel()
        case .toggleMenuSearch: toggleMenuSearchPanel()
        case .toggleFileSearch: toggleFileSearchPanel()
        }
    }

    private func startFromMenuRow(_ shortcut: HotkeyShortcut) {
        guard case .action(let action) = shortcut.binding else { return }
        perform(action, fromMenuRow: true)
    }

    /// A panel that opens while the menu tracks the mouse and the keys gets no keys, so the menu ends first.
    private func afterMenuTracking(_ action: @escaping @MainActor () -> Void) {
        guard statusMenu.isOpen else { return action() }
        Task {
            await endMenuTracking()
            action()
        }
    }

    private func endMenuTracking() async {
        guard statusMenu.isOpen else { return }
        statusMenu.menu.cancelTrackingWithoutAnimation()
        CFRunLoopWakeUp(CFRunLoopGetMain())
        // Wait for NSMenu tracking to unwind to default mode before
        // overlays push the crosshair cursor, activate, and take focus.
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.default]) {
                continuation.resume()
            }
        }
    }

    private func enableLauncher() {
        launcherAppIndex.start()
        if launcherFileIndexStarted {
            launcherFileIndex.updateExcludedFolder(settings.meetingsFolder)
        }
    }

    private func disableLauncher() {
        launcherPanel?.dismiss()
        launcherPanel = nil
        launcherController = nil
        launcherAppIndex.stop()
        if launcherFileIndexStarted {
            launcherFileIndex.stop()
            launcherFileIndexStarted = false
        }
    }

    private func ensureLauncherPanel() -> LauncherPanel {
        if !launcherFileIndexStarted {
            launcherFileIndexStarted = true
            let allowed = permissions.filesAndFolders == .granted
            protectedFoldersAllowed.withLock { $0 = allowed }
            launcherFileIndex.updateExcludedFolder(settings.meetingsFolder)
            launcherFileIndex.start()
        }
        if let existing = launcherPanel { return existing }
        let controller = launcherController ?? makeLauncherController()
        launcherController = controller
        let panel = LauncherPanel(controller: controller)
        panel.bindController()
        launcherPanel = panel
        return panel
    }

    private func makeLauncherController() -> LauncherController {
        let emojiInserter = LauncherEmojiInserter(
            pasteboard: dictationPasteboard,
            copyToPasteboard: LauncherEmojiInserter.systemCopyToPasteboard
        )
        return LauncherController(
            appIndex: launcherAppIndex,
            mysliState: { [weak self] in self?.currentLauncherMysliState() ?? LauncherMysliState() },
            appName: appName,
            meetingSource: LauncherMeetingSource(recording: { [activeRecordingMeeting] in
                activeRecordingMeeting.withLock { $0 }
            }),
            meetingsFolder: { [settings] in settings.meetingsFolder },
            frecencyStore: launcherFrecency,
            actions: .live(
                runMysliAction: { [weak self] in self?.runLauncherMysliAction($0) },
                openMeeting: { [weak self] in self?.viewMeeting(MeetingFolder(url: $0)) }
            ),
            emojiIndex: launcherEmojiIndex,
            emojiInserter: emojiInserter,
            emojiSkinTone: { [settings] in settings.launcherEmojiSkinTone },
            protectedFoldersAccess: { [permissions] in permissions.filesAndFolders },
            requestProtectedFolders: { [weak self] in self?.permissionActions.filesAndFolders() },
            fileIndex: launcherFileIndex,
            thumbnailLoader: SystemFileThumbnailLoader(),
            contentLoader: launcherContentLoader
        )
    }

    private func currentLauncherMysliState() -> LauncherMysliState {
        let keepAwakeLabel = keepAwake.activeSessionLabel
        return LauncherMysliState(
            enabledTools: settings.enabledTools,
            meetingState: MeetingRecordingState(phase: meetingRecorder.phase),
            meetingControlsHidden: meetingRecorder.isControlsHidden,
            keepAwakeActive: keepAwakeLabel != nil,
            keepAwakeLabel: keepAwakeLabel,
            hasLastDictation: dictation.canPasteLast
        )
    }

    private func toggleLauncherPanel() {
        guard settings.launcherEnabled else { return }
        ensureLauncherPanel().toggle()
    }

    private func toggleEmojiPickerPanel() {
        guard settings.launcherEnabled else { return }
        ensureLauncherPanel().toggle(mode: .emoji)
    }

    private func toggleMenuSearchPanel() {
        guard settings.launcherEnabled else { return }
        ensureLauncherPanel().toggle(mode: .menu)
    }

    private func toggleFileSearchPanel() {
        guard settings.launcherEnabled else { return }
        ensureLauncherPanel().toggle(mode: .files)
    }

    private func runLauncherMysliAction(_ actionID: LauncherMysliActionID) {
        switch actionID {
        case .startMeetingRecording:
            Task { await meetingRecorder.startManually(from: .launcher) }
        case .pauseMeetingRecording:
            meetingRecorder.pause()
        case .resumeMeetingRecording:
            meetingRecorder.resume()
        case .stopMeetingRecording:
            meetingRecorder.stopRecording(source: .launcher)
        case .writeMeetingNotes:
            meetingNotes.openCurrentTypedNotes()
        case .hideMeetingControls:
            meetingRecorder.dismissControls()
        case .showMeetingControls:
            meetingRecorder.showControls()
        case .openMeetings:
            showMeetings()
        case .keepAwake30m, .keepAwake1h, .keepAwake2h, .keepAwake4h, .keepAwakeIndefinitely:
            if let duration = actionID.wakeDuration { keepAwake.select(duration) }
        case .keepAwakeOff:
            keepAwake.deactivate()
        case .tileLeft, .tileRight, .tileTop, .tileBottom, .tileMaximize, .tileCenter:
            if let tiling = actionID.tilingAction { tile(tiling) }
        case .captureArea:
            startCapture(.interactive)
        case .captureFullScreen:
            startCapture(.fullScreen)
        case .openClipboardHistory:
            toggleClipboardPanel()
        case .pasteLastDictation:
            dictation.pasteLastAgain()
        case .openHome:
            workspaceWindow.show(.home)
        case .openSettings:
            settingsWindow.show(.general)
        case .openPermissions:
            settingsWindow.show(.permissions)
        case .openLogs:
            logWindow.show()
        }
    }

    private func toggleClipboardPanel() {
        if clipboardPanel.isVisible {
            clipboardPanel.dismiss()
        } else {
            clipboardPanel.show()
        }
    }

    private func tile(_ action: TilingAction) {
        permissions.refresh()
        // Mysli moves its own windows without Accessibility.
        guard permissions.accessibility || NSApp.isActive else {
            Log.tiling.notice("Tiling ignored: Accessibility is not allowed")
            settingsWindow.show(.permissions)
            return
        }
        windowTiling.tile(action)
    }

    /// A shortcut can take a picture of the open menu on purpose. A click on a menu row must not show the menu.
    private func startCapture(_ mode: CaptureFlow.Mode, fromMenuRow: Bool = false,
                              onCaptured: ((CaptureResult) -> Void)? = nil) {
        guard NSApp.modalWindow == nil, !CaptureFlow.isShowingSaveFailureAlert else {
            Log.capture.notice("Capture ignored: a message is open")
            return
        }
        // Screen Recording can be revoked at any time, so re-check at press
        // time so a missing grant opens Permissions instead of capturing a black frame.
        permissions.refresh()
        guard permissions.screenRecording else {
            Log.capture.notice("Capture ignored: Screen Recording is not allowed")
            // A press can come from inside the open menu, which would cover the window.
            statusMenu.menu.cancelTracking()
            settingsWindow.show(.permissions)
            return
        }
        // Read the ambient state at press time, before the Task hop
        let layout = SystemScreens().all
        let mouseLocation = NSEvent.mouseLocation
        let menuWindowIDs = fromMenuRow ? CGWindowListProvider.ownMenuWindowIDs() : []
        Task { @MainActor in
            if fromMenuRow { await self.endMenuTracking() }
            await self.captureFlow.start(mode, layout: layout, mouseLocation: mouseLocation,
                                         menuWindowIDs: menuWindowIDs, onCaptured: onCaptured)
        }
    }

    private func setupThumbnailStack() {
        thumbnailStack.onEdit = { [weak self] result, sourceFrame in
            self?.openEditor(result: result, from: sourceFrame)
        }
        thumbnailStack.onAttachToMeeting = { [weak self] result, sourceFrame in
            self?.attachScreenshotToActiveMeeting(result.image, from: sourceFrame) ?? false
        }
    }

    private func setupKeepAwake() {
        keepAwake.onStateChange = { [weak self] in
            self?.updateStatus()
            self?.homeCoordinator.renderSnapshot()
        }
        settingsWindow.onKeepScreenOnChanged = { [weak self] in self?.keepAwake.setDisplayAwake($0) }
        keepAwake.startObserving()
        updateStatus()
    }

    private func setupMeetingNotes() {
        meetingNotes.onStateChange = { [weak self] in
            self?.updateStatus()
            self?.speechModels.activityChanged()
            self?.calendarReminders?.recorderDidChange()
            self?.notesHosting.activeMeetingChanged()
            self?.workspaceWindow.refreshMeetings()
            let canAttach = self?.meetingRecorder.phase.isCapturing ?? false
            let activeMeeting = self?.meetingRecorder.activeMeeting
            self?.activeRecordingMeeting.withLock { $0 = activeMeeting }
            self?.thumbnailStack.setCanAttachToMeeting(canAttach)
            for editor in self?.editorWindows ?? [] {
                editor.canAttachToMeeting = canAttach
            }
            self?.screenShareObserver.reconcile()
            // The end notice says whether the typed notes are saved.
            if self?.meetingRecorder.phase == .idle { self?.meetingControlsPanel.reload() }
            self?.homeCoordinator.refresh(reloadMeetings: self?.homeCoordinator.isHomeVisible == true)
        }
        meetingRecorder.onShowPermissions = { [weak self] in self?.settingsWindow.show(.permissions) }
        meetingRecorder.hasUnsavedNotes = { [weak self] in self?.meetingNotes.unsavedNotesMeetings.contains($0) == true }
        meetingRecorder.startForRunningEvent = { [weak self] in
            await self?.calendarReminders?.startRecordingForRunningEvent(source: $0) ?? false
        }
        meetingRecorder.onReportProblem = { [weak self] in self?.showProblemReport(from: .recordingStartFailed) }
        settingsWindow.onMicrophoneChanged = { [weak self] in self?.microphoneChoiceChanged() }
        CoreAudioInput.onDevicesChange(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                self?.settingsWindow.microphonesConnectedOrRemoved()
                self?.meetingRecorder.microphoneMayHaveChanged()
            }
        }
        meetingNotes.onCheckWords = { [weak self] in self?.wordReviewWindow.show($0) }
        meetingNotes.onOpenTypedNotes = { [weak self] in self?.openTypedNotes($0) }
        meetingNotes.onMeetingsChanged = { [weak self] in
            self?.workspaceWindow.refreshMeetings()
            self?.homeCoordinator.refresh(reloadMeetings: self?.homeCoordinator.isHomeVisible == true)
        }
        meetingNotes.onShowMeetings = { [weak self] in self?.showMeetings() }
        meetingNotes.onViewMeeting = { [weak self] in self?.viewMeeting($0) }
        meetingNotes.onRecordOccurrence = { [weak self] occurrence in
            Task { _ = await self?.calendarReminders?.startRecording(for: occurrence, source: .menu) }
        }
        notesHosting.onPanelReleasedNotes = { [weak self] in self?.workspaceWindow.refreshMeetings() }
        meetingControlsPanel.onWriteNotes = { [weak self] in self?.meetingNotes.openCurrentTypedNotes() }
        meetingControlsPanel.onSnapScreenshot = { [weak self] in self?.snapScreenshotToActiveMeeting() }
        meetingControlsPanel.onOpenUnsavedNotes = { [weak self] in self?.openTypedNotes($0) }
        meetingControlsPanel.onReportProblem = { [weak self] in self?.showProblemReport(from: .recordingInterrupted) }
        meetingControlsPanel.hasOtherMicrophone = { [settings, microphones] in
            let devices = microphones.inputDevices()
            return devices.hasAlternative(to: MicrophoneChoice(selected: settings.microphone, devices: devices).device)
        }
        meetingControlsPanel.microphoneMenuItems = { [settings, microphones] target, action in
            MicrophoneOption.menuItems(selected: settings.microphone, devices: microphones.inputDevices(),
                                       target: target, action: action)
        }
        meetingControlsPanel.onSelectMicrophone = { [weak self] in self?.chooseMicrophone($0) }
        meetingControlsPanel.statusIconFrame = { [weak self] in self?.statusItem?.buttonScreenFrame }
        meetingControlsPanel.bindRecorder()
        wordReviewWindow.bindController()
        screenShareObserver.reconcile()
    }

    private func chooseMicrophone(_ device: MicrophoneDevice?) {
        settings.microphone = device
        microphoneChoiceChanged()
    }

    /// Call after every change of the setting.
    private func microphoneChoiceChanged() {
        settingsWindow.refresh()
        meetingRecorder.microphoneMayHaveChanged()
    }

    /// Only call from a user action: a click on a notification, a button, or a menu item.
    private func viewMeeting(_ meeting: MeetingFolder, pane: MeetingViewerPane = .transcript) {
        workspaceWindow.showMeeting(meeting, pane: pane)
    }

    /// Only call from a user action.
    private func showMeetings() {
        workspaceWindow.showMeetingsLibrary()
    }

    private func makeWorkspaceWindow() -> WorkspaceWindowController {
        let controller = WorkspaceWindowController(services: MeetingViewerServices(
            meetingsFolder: { [settings] in settings.meetingsFolder },
            recordingMeeting: { [weak self] in self?.meetingRecorder.activeMeeting },
            hasJob: { [weak self] in self?.meetingNotes.hasJob(for: $0) ?? false },
            wordsToCheck: { [knownWords] in WordReview.openQuestionCount(of: $0, knownWords: knownWords.read()) },
            knownWords: { [knownWords] in knownWords.read() },
            checkWords: { [weak self] in self?.wordReviewWindow.show($0) },
            canUpdateSummary: { [weak self] in self?.meetingNotes.canUpdateSummary($0) ?? false },
            updateSummary: { [weak self] meeting, style in self?.meetingNotes.updateSummary(meeting, style: style) },
            updateNotes: { [weak self] in self?.meetingNotes.updateNotes($0) },
            canRetry: { [weak self] in self?.meetingNotes.canRetry($0) ?? false },
            retry: { [weak self] in self?.meetingNotes.retry($0) },
            notesView: { [weak self] in try self?.notesHosting.notesView(for: $0) },
            leftNotes: { [weak self] in self?.notesHosting.viewerLeft($0) },
            canMoveToTrash: { [weak self] in self?.meetingNotes.canMoveToTrash($0) ?? false },
            moveToTrash: { [weak self] meeting throws(MeetingTrashError) in try self?.meetingNotes.moveToTrash(meeting) },
            jobStatus: { [weak self] in self?.meetingNotes.jobStatus(for: $0) },
            canRecord: { [settings] in settings.meetingsEnabled },
            startRecording: { [weak self] in Task { await self?.meetingRecorder.startManually(from: .home) } },
            showMeetingControls: { [weak self] in self?.meetingRecorder.showControls() },
            actionItemsEnabled: { [settings] in settings.actionItemsViewEnabled },
            summaryEngines: { [weak self] in await self?.makeSummaryEngines() ?? [] },
            summaryTool: { [settings] in settings.summaryTool },
            askKnowledgeBases: { [settings] in settings.askKnowledgeBases },
            enabledKnowledgeBases: { [settings] in settings.enabledKnowledgeBases },
            defaultKnowledgeBase: { [settings] in settings.defaultKnowledgeBase },
            addKnownWord: { [knownWords] in try knownWords.add($0) },
            asker: meetingAsker,
            knowledgeBaseFiler: knowledgeBaseFiler))
        controller.onSettingsShown = { [weak self] in
            Task { await self?.calendarReminders?.refresh() }
        }
        controller.onOpenSettings = { [weak self] page in
            self?.settingsWindow.show(page)
            Task { await self?.calendarReminders?.refresh() }
        }
        return controller
    }

    private func openTypedNotes(_ meeting: MeetingFolder) {
        do {
            try notesHosting.open(meeting)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not open meeting notes"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            NSApp.activate()
            alert.runModal()
        }
    }

    private func openEditor(result: CaptureResult, from sourceFrame: NSRect? = nil) {
        let editor = EditorWindow(
            image: result.image,
            fileURL: result.fileURL,
            store: imageStore,
            liveText: VisionKitLiveText(),
            canAttachToMeeting: meetingRecorder.phase.isCapturing,
            onAttachToMeeting: screenshotFlights.attach
        )
        editorWindows.append(editor)

        // Release the image when this editor closes without disturbing other open editors.
        // Capture `editor` weakly to avoid a cycle through its stored closure.
        editor.onClose = { [weak self, weak editor] in
            if let editor {
                self?.editorWindows.removeAll { $0 === editor }
            }
            MemoryReclaim.schedule()
        }

        editor.present(from: sourceFrame)
    }

    private func snapScreenshotToActiveMeeting() {
        guard meetingRecorder.phase.isCapturing else { return }
        startCapture(.interactive) { [weak self] result in
            _ = self?.attachScreenshotToActiveMeeting(result.image, from: nil)
        }
    }

    private func attachScreenshotToActiveMeeting(_ image: NSImage, from sourceFrame: NSRect?) -> Bool {
        do {
            return try screenshotFlights.attach(image, from: sourceFrame)
        } catch {
            Log.meeting.error("Could not attach screenshot to meeting: \(ErrorTag(error), privacy: .public)")
            let alert = NSAlert()
            alert.messageText = "Could Not Attach Screenshot"
            alert.informativeText = MeetingTypedNotesSession.imageProblemMessage(error)
            alert.addButton(withTitle: "OK")
            CaptureFlow.runModalAlert(alert)
            return false
        }
    }

    private var shortcutIssues: [HotkeyRegistrationIssue] {
        hotkeyManager.issues + dictationKeys.registrationIssues(enabled: settings.dictationEnabled)
            .filter { !hotkeyManager.issues.contains($0) }
    }

    private func updateStatus() {
        let health = permissionHandlingEnabled
            ? HotkeyHealth(accessibilityMissing: settings.requiredPermissions.permissions.contains(.accessibility)
                           && !permissions.accessibility,
                           issues: shortcutIssues)
            : .healthy
        statusMenu.updateHotkeyHealth(health)
        statusMenu.showMissingPermissions(
            permissionHandlingEnabled ? settings.requiredPermissions.missing(in: permissions.snapshot) : [])
        settingsWindow.showScreenshotConflicts(
            hotkeyManager.issues.filter { $0.shortcut.isScreenshot && $0.isDefaultSystemConflict }.map(\.shortcut))
        settingsWindow.showLauncherConflicts(
            hotkeyManager.issues.filter(\.isDefaultSpotlightConflict).map(\.shortcut))
        let warning = StatusWarning(
            health: health,
            screenRecordingMissing: permissionHandlingEnabled
                && settings.requiredPermissions.permissions.contains(.screenRecording) && !permissions.screenRecording)
        let phase = meetingRecorder.phase
        statusItem.button?.image = statusMenu.icon(
            keepAwakeActive: keepAwake.isActive,
            recording: phase.recordingMark,
            warning: warning,
            dictationListening: dictation.isListening
        )
        let description = StatusItemDescription(appName: appName, phase: phase, dictationListening: dictation.isListening,
                                                warning: warning, keepAwakeActive: keepAwake.isActive)
        statusItem.button?.setAccessibilityLabel(description.accessibilityLabel)
        statusItem.button?.toolTip = description.toolTip
        scheduleScreenshotSetup()
    }

    private func makeSummaryEngines() async -> [SummaryEngine] {
        if settings.summaryTool.provider != nil {
            await apiKeys.retryUnreadable()
        }
        return settings.summaryEngines
    }

    private func copyLastDictation(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        clipboardHistory.adoptOwnWrite(pasteboard.changeCount)
    }

    private func showProblemReport(from entryPoint: ProblemReportEntryPoint) {
        if permissionHandlingEnabled { permissions.refresh() }
        problemReportWindow.show(entryPoint: entryPoint, context: .current(
            launchDate: launchDate, settings: settings, apiKeys: apiKeys,
            permissions: permissionHandlingEnabled ? permissions.snapshot : nil, shortcutIssues: shortcutIssues,
            recorder: meetingRecorder, meetingJobsBusy: meetingNotes.isBusy, speechModels: speechModels.state))
    }
}
