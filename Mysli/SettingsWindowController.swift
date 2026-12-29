import Cocoa

@MainActor
protocol SettingsWindowHosting: AnyObject {
    var hostWindow: NSWindow? { get }
    var isShowingHostedSettings: Bool { get }
    var hasHostedSpotlight: Bool { get }
    func presentHostedSettings(isOnboarding: Bool)
    func hostedOnboardingDidFinish()
    func presentHostedSpotlight(_ spotlight: FeatureSpotlight,
                                canRemindLater: Bool,
                                onPrimaryAction: @escaping () -> Void,
                                onRemindOrDismiss: @escaping () -> Void,
                                onDismissPermanently: @escaping () -> Void)
    func dismissHostedSpotlight(animated: Bool, restoreFocus: Bool)
    var hostedSpotlightOverlay: FeatureSpotlightOverlayView? { get }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate, WindowFinding {
    typealias Picker = @MainActor (NSWindow, URL?, @escaping (URL?) -> Void) -> Void
    let launchAtLogin = NSSwitch()
    let screenshotShortcuts = NSSwitch()
    let windowTiling = NSSwitch()
    let clipboardHistory = NSSwitch()
    let keepAwakeEnabled = NSSwitch()
    let meetingsEnabled = NSSwitch()
    let dictationEnabled = NSSwitch()
    let dictationNearbyText = NSSwitch()
    let dictationKey = DictationKeyPopUp()
    let dictationLanguage: DictationLanguagePopUp
    let microphone = NSPopUpButton()
    let dictationKeyboard = NSButton(title: "Open Keyboard Settings…", target: nil, action: nil)
    let keepScreenOn = NSSwitch()
    let calendarReminders = NSSwitch()
    let teamsSpeakerNames = NSSwitch()
    let allowTeamsNames = NSButton(title: "Allow…", target: nil, action: nil)
    let autoHidePillWhenSharing = NSSwitch()
    let actionItemsView = NSSwitch()
    let calendarReminderTime = CalendarReminderTimePopUp()
    let calendarReminderEvents = NSPopUpButton()
    let summaryStyle = NSPopUpButton()
    let summaryLanguage = NSPopUpButton()
    let liveTranslation = NSPopUpButton()
    let thumbnailDuration = NSPopUpButton()
    let meetingLanguage: MeetingLanguagePopUp
    let chooseMeetingsFolder = NSButton(title: "Choose…", target: nil, action: nil)
    let createBackground = NSButton(title: "Create…", target: nil, action: nil)
    let updateBackground = NSButton(title: "Update…", target: nil, action: nil)
    let editBackground = NSButton(title: "Edit…", target: nil, action: nil)
    let chooseBackground = NSButton(title: "Choose…", target: nil, action: nil)
    let clearBackground = NSButton(title: "Clear", target: nil, action: nil)
    let restartSetup = NSButton(title: "Show Setup Again", target: nil, action: nil)
    let showWhatsNew = NSButton(title: "Show Highlights", target: nil, action: nil)
    let changeSummaryTool = NSButton(title: "Open AI Page", target: nil, action: nil)
    let changePolishTool = NSButton(title: "Open AI Page", target: nil, action: nil)
    let openKnowledgeBases = NSButton(title: "Open Knowledge Bases", target: nil, action: nil)
    private lazy var teamsAccess: NSView = {
        let row = SettingsLayout.row(
            "⚠️ Needs \(MysliPermission.accessibility.title)",
            detail: "Until you allow it, \(Bundle.main.appName) records the meeting without Teams names.",
            control: allowTeamsNames)
        row.isHidden = true
        return row
    }()
    let loginError = NSTextField(wrappingLabelWithString: "")
    let calendarStatus = NSTextField(wrappingLabelWithString: "")
    private let summaryToolMissing = SettingsNote()
    private let dictationToolMissing = SettingsNote()
    private let summaryToolInWords = NSTextField(labelWithString: "")
    private let polishToolInWords = NSTextField(labelWithString: "")
    private let knowledgeBasesInWords = NSTextField(labelWithString: "")
    private let folderPath = NSTextField(labelWithString: "")
    private let backgroundPath = NSTextField(labelWithString: "")
    private let settings: Settings
    let sidebar = SettingsSidebarController()
    private let onboarding: Onboarding?
    private let permissionActions: PermissionActions
    private let microphones: any MicrophoneListing
    private let meetingLanguages: any MeetingLanguageListing
    private let speechModels: any SpeechModelDownloading
    private let meetingAudio: MeetingAudioServices
    private let openURL: (URL) -> Void
    private let repeatingCheck: OnboardingView.RepeatingCheck
    private lazy var toolSwitches: [MysliTool: NSSwitch] = [
        .screenshots: screenshotShortcuts, .windows: windowTiling, .clipboard: clipboardHistory,
        .keepAwake: keepAwakeEnabled, .meetings: meetingsEnabled, .dictation: dictationEnabled
    ]
    private lazy var screenshotConflictSection = SettingsLazy { [unowned self] in
        SystemShortcutConflictSection(spec: .screenshots, openKeyboardSettings: permissionActions.keyboardSettings)
    }
    var screenshotSection: SystemShortcutConflictSection { screenshotConflictSection.value }
    private lazy var launcher = SettingsLazy { [unowned self] in
        let page = LauncherSettingsView(settings: settings, openKeyboardSettings: permissionActions.keyboardSettings)
        page.onEnabledChanged = { [weak self] in self?.onToolChanged?(.launcher, $0) }
        page.onClearHistory = { [weak self] in self?.onClearLauncherHistory?() }
        return page
    }
    var launcherPage: LauncherSettingsView { launcher.value }
    var launcherSection: SystemShortcutConflictSection { launcherPage.conflictSection }
    /// Read when the General page is shown. A refresh uses this copy and does not read CoreAudio again.
    private var microphoneDevices = MicrophoneDevices(all: [], systemDefault: nil)
    private(set) weak var host: (any SettingsWindowHosting)?
    var embeddedViewController: NSViewController { content }
    var isSidebarCollapsed: Bool { sidebarSplitItem?.isCollapsed ?? false }
    var activeWindow: NSWindow? { host?.hostWindow ?? window }
    var isOnboardingActive: Bool { onboarding?.isFinished == false }
    var settingsSplitView: NSSplitView { settingsContent.splitView }
    var settingsSidebarItem: NSSplitViewItem? { settingsContent.splitViewItems.first }
    private let content = NSViewController()
    private let rootContainer = SpotlightHostContainerView()
    private lazy var spotlightPresenter = FeatureSpotlightPresenter(container: rootContainer)
    private let settingsContent = NSSplitViewController()
    private let pageContainer = SettingsBackground()
    private var sidebarSplitItem: NSSplitViewItem?
    private var detailSplitItem: NSSplitViewItem?
    private var appliedDisplayOptions: SettingsDisplayOptions?
    private(set) var onboardingView: OnboardingView?
    private(set) var backgroundSheet: MeetingBackgroundSheetController?
    var spotlightOverlay: FeatureSpotlightOverlayView? {
        host != nil ? host?.hostedSpotlightOverlay : spotlightPresenter.overlay
    }
    var hasActiveSheet: Bool { activeWindow?.attachedSheet != nil || backgroundSheet != nil }
    var isWindowShowingSettings: Bool {
        if let host {
            return !isOnboardingActive && host.isShowingHostedSettings
        }
        return !isOnboardingActive && window.map(isWindowVisible) == true
    }
    private let backgroundGenerator: any MeetingBackgroundGenerating
    private let knowledgeBaseDetector: any KnowledgeBaseSetupDetecting
    private let knownWordsFile: KnownWordsFile
    private let makeKnowledgeBaseStore: @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore
    private let chooseFolder: Picker
    private let chooseContext: Picker
    private let present: @MainActor (NSWindow) -> Void
    private let activation: OrdinaryWindowActivation
    private let isWindowVisible: (NSWindow) -> Bool
    private var permissionsVisible = false
    private var visibilityObservers: [NSObjectProtocol] = []
    private(set) var selectedPage: SettingsPage = .general
    let pages = SettingsPageRegistry()
    let updatesSection: SettingsUpdatesView
    var onOnboardingFinished: (() -> Void)?
    /// For a Permissions page that is made after the last render.
    private var permissionSnapshot: PermissionSnapshot?
    private lazy var permissions = SettingsLazy { [unowned self] in
        let page = SettingsPermissionsView(actions: permissionActions)
        page.showRequired(settings.requiredPermissions)
        if let permissionSnapshot { page.permissionList.render(permissionSnapshot) }
        return page
    }
    private lazy var ai = SettingsLazy { [unowned self] in
        let page = AISettingsView(settings: settings, apiKeys: apiKeys, shellPaths: shellPaths, ollamaModels: ollamaModels,
                                  onDeviceAvailable: onDeviceAvailable, openURL: openURL)
        page.onChange = { [weak self] in self?.showAIChoices() }
        page.onPolishToolChanged = { [weak self] in self?.onDictationPolishToolChanged?() }
        return page
    }
    private lazy var speech = SettingsLazy { [unowned self] in
        let row = SpeechModelRow(models: speechModels, place: .settings)
        row.onChange = { [weak self] in if self?.selectedPage == .ai { self?.updateKeyViewLoop() } }
        return row
    }
    private lazy var audio = SettingsLazy { [unowned self] in MeetingAudioRow(services: meetingAudio) }
    private lazy var knowledgeBases = SettingsLazy { [unowned self] in
        let page = KnowledgeBasesSettingsView(settings: settings, apiKeys: apiKeys, detector: knowledgeBaseDetector,
                                              knownWordsFile: knownWordsFile, makeStore: makeKnowledgeBaseStore,
                                              chooseFolder: chooseFolder)
        page.onChange = { [weak self] in self?.knowledgeBasesDidChange() }
        return page
    }
    private lazy var help = SettingsLazy { [unowned self] in
        SettingsHelpView(openURL: openURL, onReportProblem: { [weak self] in self?.onReportProblem?() })
    }
    var permissionsPage: SettingsPermissionsView { permissions.value }
    var aiPage: AISettingsView { ai.value }
    var knowledgeBasesPage: KnowledgeBasesSettingsView { knowledgeBases.value }
    var speechModelRow: SpeechModelRow { speech.value }
    var meetingAudioRow: MeetingAudioRow { audio.value }
    var helpPage: SettingsHelpView { help.value }
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let ollamaModels: OllamaModels
    private let onDeviceAvailable: @MainActor () -> Bool
    private var displayObserver: NSObjectProtocol?
    var onToolChanged: ((MysliTool, Bool) -> Void)?
    var onKeepScreenOnChanged: ((Bool) -> Void)?
    var onMicrophoneChanged: (() -> Void)?
    var onPermissionsVisibilityChanged: ((Bool) -> Void)?
    var onMeetingsFolderChanged: ((URL) -> Void)?
    var onAutoHidePillWhenSharingChanged: (() -> Void)?
    var onActionItemsViewChanged: (() -> Void)?
    var onLiveTranslationTargetChanged: ((Locale.Language?) -> Void)?
    var onMeetingLanguageChanged: (() -> Void)?
    var onCalendarRemindersChanged: ((Bool) -> Void)?
    var onCalendarReminderRulesChanged: (() -> Void)?
    var onDictationKeyChanged: (() -> Void)?
    var onDictationPolishToolChanged: (() -> Void)?
    var onDictationKeyboardSettings: (() -> Void)?
    var onShortcutsChanged: (() -> Void)?
    var onShortcutRecordingChanged: ((Bool) -> Void)?
    var onClearLauncherHistory: (() -> Void)?
    var onKnowledgeBasesChanged: (() -> Void)?
    var onShowWhatsNew: (() -> Void)?
    var onReportProblem: (() -> Void)?
    var onWindowOpened: ((SettingsPage) -> Void)?
    private weak var recordingShortcutRow: ShortcutRecorderRow?

    init(settings: Settings,
         apiKeys: APIKeys,
         shellPaths: ShellToolPaths = .inert,
         ollamaModels: OllamaModels = .inert,
         backgroundGenerator: any MeetingBackgroundGenerating = InertMeetingBackgroundGenerator(),
         knowledgeBaseDetector: any KnowledgeBaseSetupDetecting = InertKnowledgeBaseSetupDetector(),
         knownWordsFile: KnownWordsFile? = nil,
         makeKnowledgeBaseStore: @escaping @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore = { KnowledgeBaseStoreFactory.makeStore(for: $0) },
         onboarding: Onboarding? = nil,
         permissionActions: PermissionActions = .inert,
         microphones: any MicrophoneListing = FixedMicrophones(),
         meetingLanguages: any MeetingLanguageListing = FixedMeetingLanguages(),
         speechModels: any SpeechModelDownloading = FixedSpeechModels(),
         meetingAudio: MeetingAudioServices = .inert,
         onDeviceAvailable: @escaping @MainActor () -> Bool = { false },
         updates: AppUpdating = UpdatesOff(),
         moveToApplications: (() -> Void)? = nil,
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         repeatingCheck: @escaping OnboardingView.RepeatingCheck = OnboardingView.everySecond,
         chooseFolder: @escaping Picker = SettingsWindowController.folderPicker,
         chooseContext: @escaping Picker = SettingsWindowController.contextPicker,
         present: @escaping @MainActor (NSWindow) -> Void = SettingsWindowController.presentWindow,
         activation: OrdinaryWindowActivation = .shared,
         isWindowVisible: @escaping (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized && !NSApp.isHidden }) {
        self.settings = settings
        self.onboarding = onboarding
        self.permissionActions = permissionActions
        self.microphones = microphones
        self.meetingLanguages = meetingLanguages
        self.speechModels = speechModels
        self.meetingAudio = meetingAudio
        self.openURL = openURL
        self.repeatingCheck = repeatingCheck
        updatesSection = SettingsUpdatesView(updates: updates, moveToApplications: moveToApplications)
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.ollamaModels = ollamaModels
        self.onDeviceAvailable = onDeviceAvailable
        self.backgroundGenerator = backgroundGenerator
        self.knowledgeBaseDetector = knowledgeBaseDetector
        self.knownWordsFile = knownWordsFile ?? KnownWordsFile(url: { settings.knownWordsFile })
        self.makeKnowledgeBaseStore = makeKnowledgeBaseStore
        meetingLanguage = MeetingLanguagePopUp(settings: settings, languages: meetingLanguages)
        dictationLanguage = DictationLanguagePopUp(settings: settings)
        self.chooseFolder = chooseFolder
        self.chooseContext = chooseContext
        self.present = present
        self.activation = activation
        self.isWindowVisible = isWindowVisible
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 700),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.title = Bundle.main.appName
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 640, height: 420)
        super.init(window: window)
        window.delegate = self
        rootContainer.frame = window.contentLayoutRect
        content.view = rootContainer
        window.contentViewController = content
        buildForm()
        if let onboarding, !onboarding.isFinished {
            makeOnboardingView(onboarding)
        } else {
            installCurrentContent()
        }
        refreshPermissionRequirements()
        // Once the AI page exists, its own key and shell path observers run `showAIChoices`.
        let refreshAI: @MainActor () -> Void = { [weak self] in
            guard let self, ai.made == nil else { return }
            showAIChoices()
        }
        apiKeys.addObserver(refreshAI)
        shellPaths.addObserver(refreshAI)
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyDisplayOptions(.current) }
        }
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            visibilityObservers.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVisibility() }
            })
        }
    }

    isolated deinit {
        if let displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayObserver) }
        for observer in visibilityObservers { NotificationCenter.default.removeObserver(observer) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    static func presentWindow(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    func attachHost(_ host: any SettingsWindowHosting, onBack: (() -> Void)? = nil) {
        self.host = host
        sidebar.setHostedBackAction(onBack)
        sidebarSplitItem?.canCollapse = true
        detailSplitItem?.minimumThickness = 360
        window?.contentViewController = nil
        updateKeyViewLoop()
    }

    func prepareForHostedSelection() {
        loginError.stringValue = ""
        loginError.isHidden = true
        refresh()
        Task { [apiKeys] in await apiKeys.retryUnreadable() }
        installCurrentContent()
        if isOnboardingActive {
            onboardingView?.render()
        } else {
            selectPage(selectedPage, focusSidebar: false)
        }
        let currentOptions = SettingsDisplayOptions.current
        if appliedDisplayOptions != currentOptions {
            applyDisplayOptions(currentOptions)
        }
        refreshVisibility()
    }

    @objc func toggleSidebar(_ sender: Any?) {
        guard !isOnboardingActive else { return }
        settingsContent.toggleSidebar(sender)
    }

    func dismissActiveSheets() {
        if let backgroundSheet {
            backgroundSheet.dismiss()
            if self.backgroundSheet === backgroundSheet {
                if let sheetWindow = backgroundSheet.window {
                    activeWindow?.endSheet(sheetWindow)
                }
                self.backgroundSheet = nil
            }
        }
        audio.made?.endQuestion()
    }

    func hostedDidBecomeKey() {
        // Sparkle's own update window can change the automatic install choice.
        updatesSection.refreshUpdates()
        refreshLogin()
        refreshVisibility()
        if selectedPage == .meetings { audio.made?.refresh() }
    }

    func refreshUpdates() {
        updatesSection.refreshUpdates()
    }

    /// The user can approve Mysli in System Settings, or remove it there, while this window stays open.
    private func refreshLogin() {
        let state: NSControl.StateValue = settings.launchAtLogin ? .on : .off
        guard launchAtLogin.state != state else { return }
        launchAtLogin.state = state
        loginError.stringValue = ""
        loginError.isHidden = true
    }

    func hostedVisibilityDidChange(visible: Bool) {
        if !visible {
            pages.cancelShortcutRecording()
        }
        refreshVisibility(windowOpen: visible)
    }

    func handleHostedCancel(_ sender: Any?) -> Bool {
        guard sidebar.isSearching else { return false }
        sidebar.clearSearch()
        showFind(sender)
        return true
    }

    func show(_ page: SettingsPage = .general, spotlight: FeatureSpotlightTrigger = .automatic) {
        loginError.stringValue = ""
        loginError.isHidden = true
        refresh()
        Task { [apiKeys] in await apiKeys.retryUnreadable() }
        installCurrentContent()
        if spotlightOverlay != nil {
            dismissSpotlight(animated: false, restoreFocus: false)
        }
        if isOnboardingActive {
            onboardingView?.render()
        } else {
            sidebar.clearSearch()
            selectPage(page)
        }
        if let host {
            host.presentHostedSettings(isOnboarding: isOnboardingActive)
            if isOnboardingActive {
                activeWindow?.makeFirstResponder(onboardingView?.controls.first)
            } else if spotlight == .automatic, !hasActiveSheet, spotlightOverlay == nil {
                onWindowOpened?(page)
            }
            refreshVisibility()
            return
        }
        guard let window else { return }
        activation.open(window)
        present(window)
        if isOnboardingActive {
            window.makeFirstResponder(onboardingView?.controls.first)
        } else if spotlight == .automatic, !hasActiveSheet, spotlightOverlay == nil {
            onWindowOpened?(page)
        }
        refreshVisibility()
    }

    func setWhatsNewHighlightsEnabled(_ enabled: Bool) {
        showWhatsNew.isEnabled = enabled
    }

    func presentSpotlight(_ spotlight: FeatureSpotlight,
                          canRemindLater: Bool,
                          onPrimaryAction: @escaping () -> Void,
                          onRemindOrDismiss: @escaping () -> Void,
                          onDismissPermanently: @escaping () -> Void) {
        guard !isOnboardingActive, !hasActiveSheet else { return }
        if let host {
            host.presentHostedSpotlight(
                spotlight,
                canRemindLater: canRemindLater,
                onPrimaryAction: onPrimaryAction,
                onRemindOrDismiss: onRemindOrDismiss,
                onDismissPermanently: onDismissPermanently
            )
            return
        }
        spotlightPresenter.present(
            spotlight,
            canRemindLater: canRemindLater,
            in: window,
            onPrimaryAction: onPrimaryAction,
            onRemindOrDismiss: onRemindOrDismiss,
            onDismissPermanently: onDismissPermanently,
            updateKeyViewLoop: { [weak self] in self?.updateKeyViewLoop() }
        )
    }

    func dismissSpotlight(animated: Bool = true, restoreFocus: Bool = true) {
        if let host {
            host.dismissHostedSpotlight(animated: animated, restoreFocus: restoreFocus)
            return
        }
        spotlightPresenter.dismiss(
            animated: animated,
            restoreFocus: restoreFocus,
            in: window,
            fallbackResponder: sidebar.tableView,
            updateKeyViewLoop: { [weak self] in self?.updateKeyViewLoop() }
        )
    }

    private func makeOnboardingView(_ onboarding: Onboarding) {
        let actions = OnboardingActions(chooseFolder: { [weak self] in self?.folderClicked() },
                                        setReminders: { [weak self] in self?.onCalendarRemindersChanged?($0) },
                                        setReminderTime: { [weak self] in self?.setCalendarReminderTime($0) },
                                        setDictationKey: { [weak self] in self?.setDictationKey($0) },
                                        meetingLanguageChanged: { [weak self] in self?.onMeetingLanguageChanged?() },
                                        dictationPolishToolChanged: { [weak self] in self?.onDictationPolishToolChanged?() })
        let view = OnboardingView(
            model: onboarding, settings: settings, actions: actions, permissionActions: permissionActions,
            apiKeys: apiKeys, shellPaths: shellPaths, meetingLanguages: meetingLanguages,
            speechModels: speechModels, onDeviceAvailable: onDeviceAvailable,
            makeKnowledgeBaseStep: { [unowned self] in
                let step = OnboardingKnowledgeBaseStep(
                    settings: settings, apiKeys: apiKeys, detector: knowledgeBaseDetector,
                    knownWordsFile: knownWordsFile, makeStore: makeKnowledgeBaseStore, chooseFolder: chooseFolder
                )
                step.onChange = { [weak self] in self?.knowledgeBasesDidChange() }
                return step
            },
            openURL: openURL, repeatingCheck: repeatingCheck
        )
        view.onChange = { [weak self] in self?.onboardingChanged() }
        onboardingView = view
    }

    @objc private func showSetupAgain() {
        guard let onboarding else { return }
        onboarding.restart()
        if onboardingView == nil { makeOnboardingView(onboarding) }
        show()
    }

    private func onboardingChanged() {
        // The user sees the guide on its own step, so the one-time reveal after setup does not show it again.
        if onboarding?.step == .screenshots { settings.didShowScreenshotShortcutSetup = true }
        if onboarding?.isFinished == true {
            installCurrentContent()
            if let host {
                host.hostedOnboardingDidFinish()
                onOnboardingFinished?()
                return
            }
            refresh()
            selectPage(.general)
            applyDisplayOptions(.current)
            if let onOnboardingFinished {
                onOnboardingFinished()
                refreshVisibility(windowOpen: false)
                close()
                return
            }
        }
        refreshVisibility()
    }

    private func installCurrentContent() {
        if let onboardingView, !onboardingView.model.isFinished {
            if settingsContent.parent != nil {
                settingsContent.view.removeFromSuperview()
                settingsContent.removeFromParent()
            }
            if onboardingView.superview == nil { SettingsLayout.fill(onboardingView, in: content.view) }
            return
        }
        guard settingsContent.parent == nil else { return }
        onboardingView?.removeFromSuperview()
        // Releases the mesh background of setup. Show Setup Again makes a new view.
        onboardingView = nil
        content.addChild(settingsContent)
        SettingsLayout.fill(settingsContent.view, in: content.view)
    }

    func windowWillClose(_ notification: Notification) {
        dismissSpotlight(animated: false, restoreFocus: false)
        pages.cancelShortcutRecording()
        refreshVisibility(windowOpen: false)
        if let window { activation.close(window) }
    }

    func windowDidBecomeKey(_ notification: Notification) { hostedDidBecomeKey() }

    func windowDidMiniaturize(_ notification: Notification) { refreshVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { refreshVisibility() }

    /// Also tells setup whether it is on screen, for the live rows of its screenshot step.
    private func refreshVisibility(windowOpen: Bool = true) {
        let onScreen: Bool
        if let host {
            onScreen = windowOpen && host.isShowingHostedSettings
        } else {
            onScreen = windowOpen && window.map(isWindowVisible) == true
        }
        let isOnboarding = isOnboardingActive
        let needsPolling = isOnboarding ? onboarding?.step == .permissions
            : selectedPage == .permissions || selectedPage == .dictation
        setPermissionsVisible(needsPolling && onScreen)
        onboardingView?.isOnScreen = onScreen
    }

    private func setPermissionsVisible(_ visible: Bool) {
        guard visible != permissionsVisible else { return }
        permissionsVisible = visible
        onPermissionsVisibilityChanged?(visible)
    }

    func renderPermissions(_ snapshot: PermissionSnapshot) {
        permissionSnapshot = snapshot
        refreshPermissionRequirements()
        permissions.made?.permissionList.render(snapshot)
        onboardingView?.renderPermissions(snapshot)
    }

    private func refreshPermissionRequirements() {
        if let permissionsPage = permissions.made {
            let previous = permissionsPage.controls
            permissionsPage.showRequired(settings.requiredPermissions)
            if sidebar.isSearching, !previous.elementsEqual(permissionsPage.controls, by: { $0 === $1 }) {
                sidebar.refreshSearchResults()
            }
            if selectedPage == .permissions { updateKeyViewLoop() }
        }
        refreshTeamsAccess()
        refreshConflictSections()
    }

    /// The Mysli screenshot shortcuts that macOS uses now, for the section on the Screenshots page.
    func showScreenshotConflicts(_ shortcuts: [HotkeyShortcut]) {
        refreshConflictSection({ screenshotSection }, isMade: screenshotConflictSection.made != nil,
                               conflicts: Set(shortcuts), toolOn: settings.screenshotShortcutsEnabled, page: .screenshots)
    }

    /// The Launcher shortcuts that macOS uses now, for the Spotlight section on the Launcher page.
    func showLauncherConflicts(_ shortcuts: [HotkeyShortcut]) {
        refreshConflictSection({ launcherSection }, isMade: launcher.made != nil,
                               conflicts: Set(shortcuts), toolOn: settings.launcherEnabled, page: .launcher)
    }

    private func refreshConflictSections() {
        refreshConflictSection({ screenshotSection }, isMade: screenshotConflictSection.made != nil,
                               conflicts: nil, toolOn: settings.screenshotShortcutsEnabled, page: .screenshots)
        refreshConflictSection({ launcherSection }, isMade: launcher.made != nil,
                               conflicts: nil, toolOn: settings.launcherEnabled, page: .launcher)
    }

    private func refreshConflictSection(_ section: () -> SystemShortcutConflictSection, isMade: Bool,
                                        conflicts: Set<HotkeyShortcut>?, toolOn: Bool, page: SettingsPage) {
        if !isMade, conflicts?.isEmpty ?? true { return }
        guard section().update(conflicts: conflicts, toolOn: toolOn, pageSelected: selectedPage == page) else { return }
        sidebar.refreshSearchResultsIfAvailabilityChanged()
        if selectedPage == page { updateKeyViewLoop() }
    }

    @discardableResult
    func showScreenshotSetupIfNeeded(issues: [HotkeyRegistrationIssue]) -> Bool {
        let conflicts = issues.filter { $0.shortcut.isScreenshot && $0.isDefaultSystemConflict }.map(\.shortcut)
        guard onboarding?.isFinished != false, !conflicts.isEmpty, !settings.didShowScreenshotShortcutSetup else { return false }
        showScreenshotConflicts(conflicts)
        show(.screenshots)
        // The guidance shows only once, so keep the flag unset while the app is hidden or the window is minimized.
        guard let window = activeWindow,
              (host?.isShowingHostedSettings ?? isWindowVisible(window)),
              !screenshotSection.isHidden else { return false }
        settingsContent.view.layoutSubtreeIfNeeded()
        screenshotSection.scrollToVisible(screenshotSection.bounds)
        settings.didShowScreenshotShortcutSetup = true
        return true
    }

    /// Shows the saved preferences, also after the menu changed one while the window is open.
    func refresh() {
        refreshPermissionRequirements()
        let enabledTools = settings.enabledTools
        sidebar.updateEnabledTools(enabledTools)
        for (tool, toggle) in toolSwitches { toggle.state = enabledTools.contains(tool) ? .on : .off }
        for (toggle, isOn) in [(launchAtLogin, settings.launchAtLogin), (dictationNearbyText, settings.dictationNearbyText),
                               (keepScreenOn, settings.keepDisplayAwake), (calendarReminders, settings.calendarRecordingRemindersEnabled),
                               (teamsSpeakerNames, settings.teamsSpeakerNamesEnabled),
                               (autoHidePillWhenSharing, settings.autoHidePillWhenSharing),
                               (actionItemsView, settings.actionItemsViewEnabled)] {
            toggle.state = isOn ? .on : .off
        }
        dictationKey.setCarbonTitle(settings.dictationCarbonTitle)
        dictationKey.mode = settings.dictationKeyMode
        dictationLanguage.selectCurrent()
        pages.refreshShortcuts()
        launcher.made?.refresh()
        showMicrophones()
        calendarReminders.isEnabled = settings.meetingsEnabled
        refreshCalendarReminderRules()
        let duration = settings.thumbnailDuration
        thumbnailDuration.removeAllItems()
        thumbnailDuration.addItems(ThumbnailDurationChoice.choices(including: duration).map { ($0.title, $0.duration) })
        thumbnailDuration.select(representedObject: duration)
        meetingLanguage.selectCurrent()
        summaryStyle.select(representedObject: settings.summaryStyle)
        summaryLanguage.select(representedObject: settings.summaryLanguage)
        liveTranslation.select(representedObject: settings.liveTranslationTarget?.minimalIdentifier ?? "",
                               customTitle: settings.liveTranslationTarget.map(Self.liveTranslationTitle))
        ai.made?.refresh()
        knowledgeBases.made?.refresh()
        speech.made?.render()
        showAIChoices()
        SettingsLayout.setValue(KnowledgeBasesSettingsView.meetingsSummaryText(for: settings), on: knowledgeBasesInWords)
        SettingsLayout.setValue(settings.meetingsFolder.path, on: folderPath)
        SettingsLayout.setValue(settings.meetingContextFile?.path ?? "None", on: backgroundPath)
        let hasBackground = settings.meetingContextFile != nil
        createBackground.isHidden = hasBackground
        updateBackground.isHidden = !hasBackground
        editBackground.isHidden = !hasBackground
        clearBackground.isEnabled = hasBackground
        if selectedPage == .meetings { updateKeyViewLoop() }
        onboardingView?.showSavedSettings()
    }

    /// Shows the choices of the AI page on the Meetings and Dictation pages. Runs after each change
    /// on the AI page and of the keys.
    private func showAIChoices() {
        let hasKey: (LLMProvider) -> Bool = apiKeys.saved.contains
        let keyRejected: (LLMProvider) -> Bool = { [apiKeys] in apiKeys.keyState(for: $0) == .rejected }
        summaryToolMissing.show(MissingToolNote.summary(for: settings.summaryTool, hasKey: hasKey,
                                                        ollamaModel: settings.ollamaModel, shellPaths: shellPaths,
                                                        onDeviceAvailable: onDeviceAvailable()))
        dictationToolMissing.show(MissingToolNote.dictation(for: settings.dictationPolishToolInEffect(keys: apiKeys),
                                                            hasKey: hasKey, keyRejected: keyRejected, shellPaths: shellPaths,
                                                            onDeviceAvailable: onDeviceAvailable()))
        SettingsLayout.setValue(AISettingsView.summaryToolInWords(settings), on: summaryToolInWords)
        SettingsLayout.setValue(AISettingsView.polishToolInWords(settings, keys: apiKeys), on: polishToolInWords)
        sidebar.refreshSearchResultsIfAvailabilityChanged()
        updateKeyViewLoop()
    }

    private func buildForm() {
        for toggle in toolSwitches.values {
            toggle.target = self
            toggle.action = #selector(toolSwitchChanged(_:))
        }
        for (control, action) in [
            (launchAtLogin, #selector(loginChanged)), (keepScreenOn, #selector(keepScreenOnChanged)),
            (calendarReminders, #selector(calendarChanged)), (teamsSpeakerNames, #selector(teamsChanged)),
            (allowTeamsNames, #selector(allowTeamsNamesClicked)),
            (autoHidePillWhenSharing, #selector(autoHidePillChanged)),
            (actionItemsView, #selector(actionItemsViewChanged)),
            (calendarReminderEvents, #selector(calendarReminderEventsChanged)),
            (chooseMeetingsFolder, #selector(folderClicked)),
            (createBackground, #selector(createBackgroundClicked)),
            (updateBackground, #selector(updateBackgroundClicked)),
            (editBackground, #selector(editBackgroundClicked)),
            (chooseBackground, #selector(contextClicked)),
            (clearBackground, #selector(clearClicked)), (summaryStyle, #selector(summaryStyleChanged)),
            (summaryLanguage, #selector(summaryLanguageChanged)), (thumbnailDuration, #selector(durationChanged)),
            (liveTranslation, #selector(liveTranslationChanged)),
            (restartSetup, #selector(showSetupAgain)), (showWhatsNew, #selector(showWhatsNewClicked)),
            (changeSummaryTool, #selector(openAIPage)),
            (changePolishTool, #selector(openAIPage)), (openKnowledgeBases, #selector(openKnowledgeBasesPage)),
            (dictationNearbyText, #selector(nearbyTextChanged)),
            (dictationKeyboard, #selector(openDictationKeyboard)), (microphone, #selector(microphoneChanged))
        ] as [(NSControl, Selector)] {
            control.target = self
            control.action = action
        }
        for (view, label) in [
            (thumbnailDuration, "Show thumbnail for"), (launchAtLogin, "Launch at login"),
            (screenshotShortcuts, "Use \(Bundle.main.appName) for screenshots"), (windowTiling, "Enable window tiling"),
            (clipboardHistory, "Record clipboard history"), (keepAwakeEnabled, "Enable Keep Awake"),
            (meetingsEnabled, "Enable Meetings"), (dictationEnabled, "Enable Dictation"),
            (dictationNearbyText, "Send text near the cursor"), (dictationKeyboard, "Open Keyboard Settings for Fn"),
            (microphone, "Microphone"), (keepScreenOn, "Keep screen on"),
            (calendarReminders, "Calendar recording reminders"), (teamsSpeakerNames, "Teams speaker names"),
            (allowTeamsNames, "Allow \(MysliPermission.accessibility.title) for Teams speaker names"),
            (autoHidePillWhenSharing, "Hide controls while sharing screen"),
            (actionItemsView, "Action Items view"), (calendarReminderEvents, "Remind for"),
            (summaryStyle, "Summary style"), (summaryLanguage, "Summary language"), (liveTranslation, "Live translation"),
            (chooseMeetingsFolder, "Choose meetings folder"),
            (createBackground, "Create background file"),
            (updateBackground, "Update background file"),
            (editBackground, "Edit background file"),
            (chooseBackground, "Choose background file"),
            (clearBackground, "Clear background file"), (changeSummaryTool, "Open the AI page to change the summary tool"),
            (changePolishTool, "Open the AI page to change the polish tool"),
            (openKnowledgeBases, "Open the Knowledge Bases page"), (folderPath, "Meetings folder"),
            (backgroundPath, "Background file"), (summaryToolInWords, "Summary tool"),
            (polishToolInWords, "Polish tool"), (knowledgeBasesInWords, "Knowledge bases")
        ] as [(NSView, String)] {
            view.setAccessibilityLabel(label)
        }
        dictationKey.onChoose = { [weak self] in self?.setDictationKey($0) }
        // An unplugged choice keeps the disabled state that MicrophoneOption gives it.
        microphone.autoenablesItems = false
        // The names are long, and a small control does not make its font small by itself.
        microphone.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        calendarReminderTime.onChoose = { [weak self] in self?.setCalendarReminderTime($0) }
        calendarReminderEvents.addItems([("All events", false), ("Only events with a video meeting link", true)])
        summaryStyle.addItems(SummaryStyle.allCases.map { ($0.title, $0) })
        summaryLanguage.addItems([(SummaryLanguage.matchTranscript.displayName, SummaryLanguage.matchTranscript)])
        summaryLanguage.menu?.addItem(.separator())
        summaryLanguage.addItems(WhisperLanguages.choices.map { ($0.title, SummaryLanguage.code($0.code)) })
        liveTranslation.addItems([("Off", "")])
        liveTranslation.menu?.addItem(.separator())
        liveTranslation.addItems(Self.liveTranslationTargets.map { (Self.liveTranslationTitle($0), $0.minimalIdentifier) })
        restartSetup.bezelStyle = .rounded
        showWhatsNew.bezelStyle = .rounded
        showWhatsNew.keyEquivalent = ""
        showWhatsNew.setAccessibilityLabel("Show What’s New highlights")
        var destinations: [SettingsSearchDestination] = []
        /// Search finds the row at once. Its page makes the view.
        func row(_ page: SettingsPage, _ title: String, detail: String? = nil, value: NSTextField? = nil,
                 control: NSView, popUpWidth: CGFloat = SettingsLayout.popUpWidth, focus: NSView? = nil,
                 keywords: [String] = []) -> SettingsLazy<NSView> {
            let view = SettingsLazy { value.map { SettingsLayout.row(title, value: $0, control: control) }
                ?? SettingsLayout.row(title, detail: detail, control: control, popUpWidth: popUpWidth) }
            destinations.append(.init(item: .init(page: page, title: title, detail: detail ?? "", keywords: keywords)) {
                .init(view: view.value, control: focus ?? control)
            })
            return view
        }
        func pathRow(_ page: SettingsPage, _ title: String, path: NSTextField, buttons: [NSButton], keywords: [String]) -> SettingsLazy<NSView> {
            let stack = NSStackView(views: buttons)
            stack.spacing = 6
            stack.detachesHiddenViews = true
            let view = SettingsLazy { SettingsLayout.row(title, value: path, control: stack) }
            destinations.append(.init(item: .init(page: page, title: title, detail: "", keywords: keywords)) {
                .init(view: view.value, control: buttons.first { !$0.isHidden } ?? buttons.first ?? stack)
            })
            return view
        }
        loginError.textColor = .systemRed
        loginError.isHidden = true
        calendarStatus.isHidden = true
        destinations.append(.init(
            item: SystemShortcutConflictSpec.screenshots.searchItem,
            isAvailable: { [weak self] in self?.screenshotConflictSection.made?.isHidden == false },
            target: { [unowned self] in .init(view: screenshotSection, control: screenshotSection.guide.keyboardSettings) }
        ))
        let dictationKeyboardHelp = "For Fn, set ‘Press 🌐 key to’ to ‘Do Nothing’ in Keyboard Settings. \(Bundle.main.appName) never changes this setting."
        destinations.append(.init(item: .init(page: .dictation, title: dictationKeyboard.title,
                                              detail: dictationKeyboardHelp),
                                  view: dictationKeyboard, control: dictationKeyboard))
        let launch = row(.general, "Launch at login", control: launchAtLogin, keywords: ["startup start automatically boot"])
        let microphoneRow = row(.general, "Microphone", detail: "For meetings and dictation.", control: microphone,
                                popUpWidth: SettingsLayout.microphonePopUpWidth, keywords: ["input device headset usb audio"])
        let setup = row(.general, "Setup guide", detail: "Go through the first-launch setup again. Your settings stay as they are until you change them.",
                        control: restartSetup, keywords: [restartSetup.title, "onboarding welcome"])
        let whatsNew = row(.general, "What’s new", detail: "See highlights of recent features and optional setup steps.",
                           control: showWhatsNew, keywords: [showWhatsNew.title, "whats new spotlight changelog features highlights"])
        func registerToolPage(_ page: SettingsPage,
                              shortcutsNote: String? = nil,
                              views: @escaping () -> [NSView]) -> [SettingsSearchDestination] {
            pages.registerToolPage(page,
                                   settings: settings,
                                   onShortcutChanged: { [weak self] in self?.shortcutChanged() },
                                   onShortcutRecordingChanged: { [weak self] row, recording in
                                       self?.shortcutRecordingChanged(row, recording: recording)
                                   },
                                   shortcutsNote: shortcutsNote,
                                   views: views)
        }
        destinations += registerToolPage(.general) { [unowned self] in
            [SettingsLayout.group([SettingsLayout.column([launch.value, loginError]), microphoneRow.value, setup.value, whatsNew.value]),
             updatesSection]
        }
        let screenshots = row(.screenshots, "Use \(Bundle.main.appName) for screenshots", detail: "When off, Shift + Command + 3 and 4 go back to macOS.",
                              control: screenshotShortcuts, keywords: ["screen capture hotkey"])
        let thumbnail = row(.screenshots, "Show thumbnail for", control: thumbnailDuration, keywords: ["preview duration timeout seconds forever"])
        destinations += registerToolPage(.screenshots) { [unowned self] in
            [SettingsLayout.group([screenshots.value, thumbnail.value]), screenshotSection]
        }
        let clipboard = row(.clipboard, "Clipboard history", detail: "Keep recent copies until you quit \(Bundle.main.appName).", control: clipboardHistory,
                            keywords: ["copy paste"])
        destinations += registerToolPage(.clipboard) { [SettingsLayout.group([clipboard.value])] }
        let tiling = row(.windows, "Window tiling", detail: "Move windows with Control + Option.", control: windowTiling,
                         keywords: ["arrange resize snap maximize center"])
        destinations += registerToolPage(.windows) { [SettingsLayout.group([tiling.value])] }
        let keepAwake = row(.keepAwake, "Keep Awake", control: keepAwakeEnabled, keywords: ["sleep prevent caffeine caffeinate"])
        let keepScreen = row(.keepAwake, "Keep screen on", detail: "The display stays awake too while a session runs.",
                             control: keepScreenOn, keywords: ["display sleep"])
        destinations += registerToolPage(.keepAwake) {
            [SettingsLayout.group([keepAwake.value, keepScreen.value]), SettingsNote("Start a session from the \(Bundle.main.appName) menu. Closing the lid still sleeps your Mac.")]
        }
        let meetings = row(.meetings, "Meetings", control: meetingsEnabled, keywords: ["recording call audio transcript"])
        let folder = pathRow(.meetings, "Meetings folder", path: folderPath, buttons: [chooseMeetingsFolder], keywords: ["save location path directory"])
        destinations.append(.init(item: .init(page: .meetings, title: "Meeting audio", detail: "",
                                              keywords: ["clean up delete remove trash recordings disk space storage size"])) { [unowned self] in
            .init(view: meetingAudioRow, control: meetingAudioRow.button, otherControl: chooseMeetingsFolder,
                  reveal: { [unowned self] in meetingAudioRow.takeFocusAfterCount(from: chooseMeetingsFolder) })
        })
        let language = row(.meetings, "Language", detail: "The language spoken in your meetings, or Automatic to detect it. A change applies to the next transcript.",
                           control: meetingLanguage, keywords: ["meeting locale transcription speech whisper english automatic detect"])
        let teams = row(.meetings, "Teams speaker names", detail: "Final remote lines can show Teams names during recording and in the saved transcript. Applies from the next recording.",
                        control: teamsSpeakerNames, keywords: ["people participants identify recognition"])
        let hideWhileSharing = row(.meetings, "Hide controls while sharing screen",
                                   detail: "Best-effort detection hides the floating controls while presenting and restores them when sharing stops.",
                                   control: autoHidePillWhenSharing,
                                   keywords: ["screen share presenting pill floating panel auto hide"])
        let reminders = row(.meetings, "Calendar reminders", detail: "Calendar events offer recording reminders. Reminders never start or stop recording by themselves; you can opt a specific meeting into Auto-record from Home.",
                            control: calendarReminders, keywords: ["schedule notifications alerts"])
        let remindMe = row(.meetings, "Remind me", control: calendarReminderTime, keywords: ["calendar reminder time minutes before start"])
        let remindFor = row(.meetings, "Remind for", detail: "A video meeting link is a Teams, Google Meet, or Zoom link in the event notes, location, or URL.",
                            control: calendarReminderEvents, keywords: ["calendar reminders filter events teams zoom google meet video link"])
        let style = row(.meetings, "Summary style", detail: "Adapts sections to the call, or choose a fixed template. Applies to the next summary.",
                        control: summaryStyle, keywords: ["template format automatic adaptive standard brief slack 1:1 one on one talk notes"])
        let sumLang = row(.meetings, "Summary language", detail: "Match the transcript, or always write notes in one language (marking translated parts).",
                          control: summaryLanguage, keywords: ["summary notes language translate english finnish swedish multilingual"])
        let background = pathRow(.meetings, "Background file", path: backgroundPath,
                                 buttons: [createBackground, updateBackground, editBackground, chooseBackground, clearBackground],
                                 keywords: ["context summary information create generate edit"])
        let actionItems = row(.meetings, "Action Items view", detail: "Experimental. Show an Action Items view in the meeting viewer sidebar across recent summaries.",
                              control: actionItemsView, keywords: ["tasks", "follow-ups", "checklist", "todo", "to do", "owners", "experimental"])
        let translation = row(.meetings, "Live translation", detail: "Translate remote lines in the live transcript drawer on this Mac. The Translate menu in the drawer changes it too.",
                              control: liveTranslation, keywords: ["translation", "live translation", "live translate", "subtitles", "drawer"])
        destinations += pages.registerToolPage(.meetings) { [unowned self] in [
            SettingsLayout.sectionTitle("Recording"),
            SettingsLayout.group([meetings.value, folder.value, meetingAudioRow, SettingsLayout.column([language.value, meetingLanguage.noteLabel]),
                                  SettingsLayout.column([teams.value, teamsAccess]),
                                  translation.value, hideWhileSharing.value]),
            SettingsLayout.sectionTitle("Calendar reminders"),
            SettingsLayout.group([SettingsLayout.column([reminders.value, calendarStatus]), remindMe.value, remindFor.value]),
            SettingsLayout.sectionTitle("Summary"),
            SettingsLayout.group([
                style.value, sumLang.value, background.value,
                // Not a search result: search leads to the Knowledge Bases page.
                SettingsLayout.row("Knowledge bases", value: knowledgeBasesInWords, control: openKnowledgeBases),
                // Not a search result: search leads to the pop-up on the AI page.
                SettingsLayout.row("Summary tool", value: summaryToolInWords, control: changeSummaryTool),
                actionItems.value
            ]),
            summaryToolMissing,
            SettingsNote("The complete background file goes with the transcript. Automatic may send it to both providers on fallback. Clear keeps the file.")
        ] }
        let dictation = row(.dictation, "Dictation", detail: "Transcribe speech on this Mac, optionally polish it, and paste it.",
                            control: dictationEnabled, keywords: ["voice speech microphone"])
        let holdKey = row(.dictation, "Hold to dictate", control: dictationKey, keywords: ["fn globe key keyboard shortcut hotkey"])
        let dictationLang = row(.dictation, "Language", detail: "Automatic detects the language. Spoken formatting such as “comma” and “new line” applies only to English.",
                                control: dictationLanguage, keywords: ["dictation language locale speech whisper english automatic multilingual"])
        let nearbyText = row(.dictation, "Send text near the cursor", detail: "Share up to 500 characters before the cursor with the polish tool. Secure fields are excluded.",
                             control: dictationNearbyText, keywords: ["preceding nearby context privacy"])
        destinations += registerToolPage(.dictation) { [unowned self] in [
            SettingsLayout.group([
                dictation.value,
                // Not a search result: search leads to the pop-up on the AI page.
                SettingsLayout.row("Polish tool", value: polishToolInWords, control: changePolishTool),
                holdKey.value, dictationLang.value, nearbyText.value
            ]),
            dictationToolMissing,
            SettingsNote("Fn needs Input Monitoring. Both options need Microphone and \(MysliPermission.accessibility.title). Allow them on the Permissions page."),
            SettingsNote(dictationKeyboardHelp),
            SettingsLayout.trailing(dictationKeyboard)
        ] }
        destinations += LauncherSettingsView.lazySearchDestinations(
            page: { [unowned self] in launcherPage },
            conflictAvailable: { [weak self] in self?.launcher.made?.conflictSection.isHidden == false }
        )
        destinations += registerToolPage(
            .launcher,
            shortcutsNote: "Control + Command + Space takes over macOS’s Edit ▸ Emoji & Symbols shortcut in every app. Apple’s built-in viewer stays available with Globe + E."
        ) { [unowned self] in [launcherPage] }
        destinations += pages.registerToolPage(.ai) { [unowned self] in [aiPage, speechModelRow] }
        destinations += pages.registerToolPage(.knowledgeBases) { [unowned self] in [knowledgeBasesPage] }
        pages.register(.permissions) { [unowned self] in
            let content = SettingsLayout.stack(spacing: 14)
            SettingsLayout.add(permissionsPage, to: content)
            return content
        }
        pages.register(.help) { [unowned self] in helpPage }
        destinations += pages.pageAndGuideDestinations(besides: destinations)
        // The first search makes the views of the AI, Permissions, and Help pages, for their own results;
        // Launcher supplies lazy destinations so unrelated searches do not build its view hierarchy.
        sidebar.makeCatalog = { [unowned self, destinations] in
            destinations + aiPage.searchDestinations + knowledgeBasesPage.searchDestinations
                + speechModelRow.searchDestinations + updatesSection.searchDestinations
                + permissionsPage.searchDestinations + helpPage.searchDestinations
        }
        sidebar.onSearchChanged = { [weak self] in self?.updateKeyViewLoop() }
        meetingLanguage.onChoose = { [weak self] in self?.onMeetingLanguageChanged?() }
        let detail = NSViewController()
        detail.view = pageContainer
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.canCollapse = false
        sidebarItem.minimumThickness = WorkspaceWindowController.primarySidebarMinWidth
        sidebarItem.maximumThickness = WorkspaceWindowController.primarySidebarMaxWidth
        sidebarItem.holdingPriority = .defaultHigh
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 400
        sidebarSplitItem = sidebarItem
        detailSplitItem = detailItem
        settingsContent.splitView.isVertical = true
        settingsContent.splitView.dividerStyle = .thin
        settingsContent.addSplitViewItem(sidebarItem)
        settingsContent.addSplitViewItem(detailItem)
        sidebar.updateEnabledTools(settings.enabledTools)
        sidebar.onSelect = { [weak self] row in
            guard let self else { return }
            switch row {
            case .page(let page): if selectedPage != page { selectPage(page) }
            case .result(let destination): revealSearchResult(destination)
            case .header, .drawerToggle: break
            }
        }
        activeWindow?.initialFirstResponder = sidebar.tableView
        // Mysli makes this window at launch. The user does not see the page yet, so CoreAudio is not read.
        if onboarding?.isFinished != false { selectPage(.general, readsMicrophones: false) }
    }

    private func selectPage(_ page: SettingsPage, focusSidebar: Bool = true, readsMicrophones: Bool = true) {
        let changed = selectedPage != page
        if changed {
            pages.cancelShortcutRecording()
        }
        selectedPage = page
        refreshConflictSections()
        for (candidate, scroll) in pages.built where candidate != page {
            scroll.isHidden = true
            scroll.removeFromSuperview()
        }
        let scroll = pages.scrollView(for: page)
        scroll.isHidden = false
        if scroll.superview !== pageContainer { SettingsLayout.fill(scroll, in: pageContainer) }
        switch page {
        case .general where readsMicrophones:
            microphoneDevices = microphones.inputDevices()
            showMicrophones()
        case .meetings:
            meetingLanguage.refresh()
            meetingAudioRow.pageOpened()
        case .dictation: dictationLanguage.prepareAndSelect()
        case .ai:
            speechModelRow.check()
            aiPage.lookForTools()
        default: break
        }
        if changed { applyDisplayOptions(.current) }
        sidebar.select(page)
        updateKeyViewLoop()
        if focusSidebar { sidebar.tableView.window?.makeFirstResponder(sidebar.tableView) }
        refreshVisibility()
    }

    private func revealSearchResult(_ destination: SettingsSearchDestination) {
        selectPage(destination.item.page, focusSidebar: false)
        let target = destination.target()
        target.reveal?()
        settingsContent.view.layoutSubtreeIfNeeded()
        if !target.view.isHiddenOrHasHiddenAncestor {
            target.view.scrollToVisible(target.view.bounds.insetBy(dx: 0, dy: -16))
        }
        let focus = [target.control, target.otherControl].compactMap { $0 }
            .first { !$0.isHiddenOrHasHiddenAncestor && $0.acceptsFirstResponder }
        sidebar.tableView.window?.makeFirstResponder(focus ?? sidebar.tableView)
    }

    @objc func showFind(_ sender: Any?) {
        guard spotlightOverlay == nil, !isOnboardingActive, let window = sidebar.searchField.window else { return }
        window.makeFirstResponder(sidebar.searchField)
        sidebar.searchField.selectText(nil)
    }

    override func cancelOperation(_ sender: Any?) {
        if host == nil, spotlightPresenter.handleCancel() { return }
        if handleHostedCancel(sender) { return }
        super.cancelOperation(sender)
    }

    var activeBackgroundButtons: [NSButton] {
        settings.meetingContextFile == nil
            ? [createBackground, chooseBackground, clearBackground]
            : [updateBackground, editBackground, chooseBackground, clearBackground]
    }

    func updateKeyViewLoop() {
        if let overlay = spotlightOverlay {
            let views = overlay.controls
            activeWindow?.initialFirstResponder = overlay.primaryButton
            for (control, next) in zip(views, views.dropFirst() + views.prefix(1)) { control.nextKeyView = next }
            return
        }
        let controls: [NSView] = switch selectedPage {
        case .general: [launchAtLogin, microphone, restartSetup, showWhatsNew] + updatesSection.controls
        case .screenshots: [screenshotShortcuts, thumbnailDuration] + (screenshotConflictSection.made?.controls ?? [])
        case .clipboard: [clipboardHistory]
        case .windows: [windowTiling]
        case .keepAwake: [keepAwakeEnabled, keepScreenOn]
        case .meetings: [meetingsEnabled, chooseMeetingsFolder, meetingAudioRow.button, meetingLanguage, teamsSpeakerNames]
                         + (teamsAccess.isHidden ? [] : [allowTeamsNames])
                         + [liveTranslation, autoHidePillWhenSharing, calendarReminders, calendarReminderTime, calendarReminderEvents,
                         summaryStyle, summaryLanguage] + activeBackgroundButtons + [openKnowledgeBases, changeSummaryTool, actionItemsView]
        case .dictation: [dictationEnabled, changePolishTool, dictationKey, dictationLanguage, dictationNearbyText, dictationKeyboard]
        case .launcher: launcherPage.controls
        case .ai: aiPage.controls + speechModelRow.controls
        case .knowledgeBases: knowledgeBasesPage.controls
        case .permissions: permissionsPage.controls
        case .help: helpPage.controls
        }
        let back: [NSView] = sidebar.backButton.isHidden ? [] : [sidebar.backButton]
        let navigation: [NSView] = back + [sidebar.searchField] + (sidebar.tableView.numberOfRows > 0 ? [sidebar.tableView] : [])
        let keyViews = navigation + controls + pages.shortcutControls(for: selectedPage) + (pages.guides(for: selectedPage)?.buttons ?? [])
        if let first = keyViews.first {
            for (control, next) in zip(keyViews, keyViews.dropFirst() + [first]) { control.nextKeyView = next }
        }
        if !isOnboardingActive {
            activeWindow?.initialFirstResponder = sidebar.tableView
        }
    }

    private func shortcutChanged() {
        dictationKey.setCarbonTitle(settings.dictationCarbonTitle)
        pages.refreshShortcuts()
        onShortcutsChanged?()
    }

    private func shortcutRecordingChanged(_ row: ShortcutRecorderRow, recording: Bool) {
        if recording {
            pages.cancelShortcutRecording(except: row)
            recordingShortcutRow = row
            onShortcutRecordingChanged?(true)
        } else if recordingShortcutRow === row {
            recordingShortcutRow = nil
            onShortcutRecordingChanged?(false)
        }
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        appliedDisplayOptions = options
        SettingsDisplayOptions.apply(options, to: settingsContent.view)
        spotlightPresenter.applyDisplayOptions(options)
        if let onboardingView {
            SettingsDisplayOptions.apply(options, to: onboardingView)
            onboardingView.updateDisplayOptions()
        }
    }

    @objc private func showWhatsNewClicked() {
        onShowWhatsNew?()
    }

    @objc private func loginChanged() {
        let failure = settings.setLaunchAtLogin(launchAtLogin.state == .on)
        loginError.stringValue = failure.map { "Could not change launch at login. \($0)" } ?? ""
        loginError.isHidden = failure == nil
        launchAtLogin.state = settings.launchAtLogin ? .on : .off
    }

    @objc private func toolSwitchChanged(_ sender: NSSwitch) {
        guard let tool = toolSwitches.first(where: { $0.value === sender })?.key else { return }
        onToolChanged?(tool, sender.state == .on)
    }

    @objc private func keepScreenOnChanged() {
        settings.keepDisplayAwake = keepScreenOn.state == .on
        onKeepScreenOnChanged?(settings.keepDisplayAwake)
    }

    @objc private func nearbyTextChanged() { settings.dictationNearbyText = dictationNearbyText.state == .on }

    /// The Dictation page and onboarding both choose the key here.
    private func setDictationKey(_ mode: DictationKeyMode) {
        settings.dictationKeyMode = mode
        dictationKey.mode = mode
        refreshPermissionRequirements()
        onDictationKeyChanged?()
    }

    @objc private func openDictationKeyboard() { onDictationKeyboardSettings?() }

    @objc private func microphoneChanged() {
        guard let option = microphone.selectedItem.flatMap(MicrophoneOption.init(menuItem:)) else { return }
        settings.microphone = option.device
        showMicrophones()
        onMicrophoneChanged?()
    }

    /// Call after an audio device is connected or removed. Another page reads the list when General is shown.
    func microphonesConnectedOrRemoved() {
        guard selectedPage == .general else { return }
        let devices = microphones.inputDevices()
        guard devices != microphoneDevices else { return }
        microphoneDevices = devices
        showMicrophones()
    }

    private func showMicrophones() {
        let items = MicrophoneOption.menuItems(selected: settings.microphone, devices: microphoneDevices)
        // Find the choice first. Adding the first item makes the pop-up select it and check it.
        let current = items.first { $0.state == .on }
        microphone.removeAllItems()
        items.forEach { microphone.menu?.addItem($0) }
        microphone.select(current)
    }

    @objc private func calendarChanged() { onCalendarRemindersChanged?(calendarReminders.state == .on) }

    /// The Meetings page and onboarding both choose the reminder time here.
    private func setCalendarReminderTime(_ minutes: Int) {
        settings.calendarReminderLeadMinutes = minutes
        onCalendarReminderRulesChanged?()
    }

    @objc private func calendarReminderEventsChanged() {
        guard let needsLink = calendarReminderEvents.selectedItem?.representedObject as? Bool else { return }
        settings.calendarRemindersNeedVideoLink = needsLink
        onCalendarReminderRulesChanged?()
    }

    private func refreshCalendarReminderRules() {
        calendarReminderTime.minutes = settings.calendarReminderLeadMinutes
        calendarReminderEvents.select(representedObject: settings.calendarRemindersNeedVideoLink, customTitle: "")
        for control in [calendarReminderTime, calendarReminderEvents] {
            control.isEnabled = settings.meetingsEnabled && settings.calendarRecordingRemindersEnabled
        }
    }

    func showCalendarStatus(_ status: CalendarReminderController.Status) {
        refreshPermissionRequirements()
        calendarReminders.state = settings.calendarRecordingRemindersEnabled ? .on : .off
        refreshCalendarReminderRules()
        onboardingView?.showSavedSettings()
        let text = MissingToolNote.calendarStatus(for: status)
        calendarStatus.stringValue = text
        calendarStatus.isHidden = text.isEmpty
        calendarStatus.textColor = status == .requestingAccess ? .secondaryLabelColor : .systemRed
    }

    @objc private func teamsChanged() {
        settings.teamsSpeakerNamesEnabled = teamsSpeakerNames.state == .on
        refreshTeamsAccess()
    }

    private func refreshTeamsAccess() {
        let hidden = !(settings.meetingsEnabled && settings.teamsSpeakerNamesEnabled && permissionSnapshot?.accessibility == false)
        guard teamsAccess.isHidden != hidden else { return }
        teamsAccess.isHidden = hidden
        if selectedPage == .meetings { updateKeyViewLoop() }
    }

    @objc private func allowTeamsNamesClicked() { permissionActions.accessibility() }

    @objc private func autoHidePillChanged() {
        settings.autoHidePillWhenSharing = autoHidePillWhenSharing.state == .on
        onAutoHidePillWhenSharingChanged?()
    }

    @objc private func actionItemsViewChanged() {
        settings.actionItemsViewEnabled = actionItemsView.state == .on
        onActionItemsViewChanged?()
    }

    @objc private func summaryStyleChanged() {
        if let style = summaryStyle.selectedItem?.representedObject as? SummaryStyle { settings.summaryStyle = style }
    }

    @objc private func summaryLanguageChanged() {
        if let language = summaryLanguage.selectedItem?.representedObject as? SummaryLanguage { settings.summaryLanguage = language }
    }

    /// The top-level targets of the Translate menu in the live transcript drawer, by name.
    static var liveTranslationTargets: [Locale.Language] {
        ["en", "fi", "sv", "de", "fr", "es", "ja", "ko"].map(Locale.Language.init(identifier:))
            .sorted { liveTranslationTitle($0).localizedStandardCompare(liveTranslationTitle($1)) == .orderedAscending }
    }

    private static func liveTranslationTitle(_ language: Locale.Language) -> String {
        LiveTranslationController.displayName(for: language)
    }

    @objc private func liveTranslationChanged() {
        guard let tag = liveTranslation.selectedItem?.representedObject as? String else { return }
        let target = tag.isEmpty ? nil : Locale.Language(identifier: tag)
        settings.liveTranslationTarget = target
        onLiveTranslationTargetChanged?(target)
    }

    @objc private func durationChanged() {
        if let duration = thumbnailDuration.selectedItem?.representedObject as? Double { settings.thumbnailDuration = duration }
    }

    @objc private func openAIPage() { selectPage(.ai) }

    @objc private func openKnowledgeBasesPage() { selectPage(.knowledgeBases) }

    private func knowledgeBasesDidChange() {
        SettingsLayout.setValue(KnowledgeBasesSettingsView.meetingsSummaryText(for: settings), on: knowledgeBasesInWords)
        if selectedPage == .knowledgeBases { updateKeyViewLoop() }
        onKnowledgeBasesChanged?()
    }

    @objc private func folderClicked() {
        guard let window = activeWindow else { return }
        chooseFolder(window, settings.meetingsFolder) { [weak self] url in
            guard let self, let url else { return }
            settings.meetingsFolder = url
            refresh()
            audio.made?.folderChanged()
            onMeetingsFolderChanged?(url)
        }
    }

    @objc private func contextClicked() {
        guard let window = activeWindow else { return }
        chooseContext(window, settings.meetingContextFile) { [weak self] url in
            guard let self, let url else { return }
            settings.meetingContextFile = url
            refresh()
        }
    }

    @objc private func clearClicked() {
        settings.meetingContextFile = nil
        refresh()
    }

    @objc private func createBackgroundClicked() {
        openBackgroundSheet(target: nil, focus: .instructions)
    }

    @objc private func updateBackgroundClicked() {
        openBackgroundSheet(target: settings.meetingContextFile, focus: .instructions)
    }

    @objc private func editBackgroundClicked() {
        openBackgroundSheet(target: settings.meetingContextFile, focus: .editor)
    }

    private func openBackgroundSheet(target: URL?, focus: MeetingBackgroundSheetController.InitialFocus) {
        guard let parent = activeWindow, parent.attachedSheet == nil, backgroundSheet == nil, spotlightOverlay == nil else { return }
        let controller = MeetingBackgroundSheetController(
            target: target,
            focus: focus,
            settings: settings,
            apiKeys: apiKeys,
            generator: backgroundGenerator,
            savePicker: Self.saveContextPicker,
            onSaved: { [weak self] in self?.refresh() },
            onDismiss: { [weak self, weak parent] sheetWindow in
                parent?.endSheet(sheetWindow)
                self?.backgroundSheet = nil
            }
        )
        backgroundSheet = controller
        if let sheetWindow = controller.window {
            parent.beginSheet(sheetWindow)
            controller.focusInitialResponder()
        }
    }
}

#if DEBUG
extension SettingsWindowController {
    func makePreview(retaining defaults: PreviewDefaults, page: SettingsPage = .general, query: String? = nil,
                     openFirstResult: Bool = false) -> NSViewController {
        let size = content.view.frame.size
        window?.contentViewController = nil
        let host = AppKitPreview.host(NSView(), size: size, retaining: [self, defaults] as NSArray)
        host.addChild(content)
        SettingsLayout.fill(content.view, in: host.view)
        installCurrentContent()
        if onboarding?.isFinished == false { return host }
        refresh()
        Task { [apiKeys] in await apiKeys.retryUnreadable() }
        selectPage(page, focusSidebar: false)
        if let query {
            sidebar.searchField.stringValue = query
            sidebar.refreshSearchResults()
            if openFirstResult, let action = sidebar.tableView.action {
                NSApp.sendAction(action, to: sidebar.tableView.target, from: sidebar.tableView)
            }
        }

        return host
    }

    func makeSidebarPreview(retaining defaults: PreviewDefaults) -> NSViewController {
        sidebar.onSelect = nil
        if let item = settingsContent.splitViewItem(for: sidebar) { settingsContent.removeSplitViewItem(item) }
        return AppKitPreview.host(sidebar.view, size: NSSize(width: 230, height: 460), retaining: [self, defaults] as NSArray)
    }
}
#endif
