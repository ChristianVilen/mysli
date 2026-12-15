import Cocoa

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
    let launcherEnabled = NSSwitch()
    let clearLauncherHistory = NSButton(title: "Clear Launcher History", target: nil, action: nil)
    let dictationNearbyText = NSSwitch()
    let dictationKey = DictationKeyPopUp()
    let dictationLanguage: DictationLanguagePopUp
    let dictationMicrophone = NSPopUpButton()
    let dictationKeyboard = NSButton(title: "Open Keyboard Settings…", target: nil, action: nil)
    let keepScreenOn = NSSwitch()
    let calendarReminders = NSSwitch()
    let teamsSpeakerNames = NSSwitch()
    let actionItemsView = NSSwitch()
    let calendarReminderTime = CalendarReminderTimePopUp()
    let calendarReminderEvents = NSPopUpButton()
    let summaryStyle = NSPopUpButton()
    let summaryLanguage = NSPopUpButton()
    let thumbnailDuration = NSPopUpButton()
    let meetingLanguage: MeetingLanguagePopUp
    let chooseMeetingsFolder = NSButton(title: "Choose…", target: nil, action: nil)
    let chooseBackground = NSButton(title: "Choose…", target: nil, action: nil)
    let clearBackground = NSButton(title: "Clear", target: nil, action: nil)
    let restartSetup = NSButton(title: "Show Setup Again", target: nil, action: nil)
    let changeSummaryTool = NSButton(title: "Open AI Page", target: nil, action: nil)
    let changePolishTool = NSButton(title: "Open AI Page", target: nil, action: nil)
    let loginError = NSTextField(wrappingLabelWithString: "")
    let calendarStatus = NSTextField(wrappingLabelWithString: "")
    private let summaryToolMissing = SettingsNote()
    private let dictationToolMissing = SettingsNote()
    private let summaryToolInWords = NSTextField(labelWithString: "")
    private let polishToolInWords = NSTextField(labelWithString: "")
    private let folderPath = NSTextField(labelWithString: "")
    private let backgroundPath = NSTextField(labelWithString: "")
    private let settings: Settings
    let sidebar = SettingsSidebarController()
    private let onboarding: Onboarding?
    private let permissionActions: PermissionActions
    private let microphones: any DictationMicrophoneListing
    private let meetingLanguages: any MeetingLanguageListing
    private let speechModels: any SpeechModelDownloading
    private let openURL: (URL) -> Void
    private let repeatingCheck: OnboardingView.RepeatingCheck
    private lazy var screenshotConflictSection = SettingsLazy { [unowned self] in
        ScreenshotShortcutSection(openKeyboardSettings: permissionActions.keyboardSettings)
    }
    var screenshotSection: ScreenshotShortcutSection { screenshotConflictSection.value }
    private lazy var launcherConflictSection = SettingsLazy { [unowned self] in
        LauncherShortcutSection(openKeyboardSettings: permissionActions.keyboardSettings)
    }
    var launcherSection: LauncherShortcutSection { launcherConflictSection.value }
    /// Read when the Dictation page is shown. A refresh uses this copy and does not read CoreAudio again.
    private var microphoneDevices = DictationInputDevices(all: [], systemDefault: nil)
    private let content = NSViewController()
    private let settingsContent = NSSplitViewController()
    private let pageContainer = SettingsBackground()
    private(set) var onboardingView: OnboardingView?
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
    /// For a Permissions page that is made after the last render.
    private var permissionSnapshot: PermissionSnapshot?
    private lazy var permissions = SettingsLazy { [unowned self] in
        let page = SettingsPermissionsView(actions: permissionActions)
        page.showRequired(settings.requiredPermissions)
        if let permissionSnapshot { page.permissionList.render(permissionSnapshot) }
        return page
    }
    private lazy var ai = SettingsLazy { [unowned self] in
        let page = AISettingsView(settings: settings, apiKeys: apiKeys, shellPaths: shellPaths, place: .settings, openURL: openURL)
        page.onChange = { [weak self] in self?.showAIChoices() }
        page.onPolishToolChanged = { [weak self] in self?.onDictationPolishToolChanged?() }
        return page
    }
    private lazy var speech = SettingsLazy { [unowned self] in
        let row = SpeechModelRow(models: speechModels, place: .settings)
        row.onChange = { [weak self] in if self?.selectedPage == .ai { self?.updateKeyViewLoop() } }
        return row
    }
    private lazy var help = SettingsLazy { [unowned self] in SettingsHelpView(openURL: openURL) }
    var permissionsPage: SettingsPermissionsView { permissions.value }
    var aiPage: AISettingsView { ai.value }
    var speechModelRow: SpeechModelRow { speech.value }
    var helpPage: SettingsHelpView { help.value }
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private var displayObserver: NSObjectProtocol?
    var onToolChanged: ((MysliTool, Bool) -> Void)?
    var onKeepScreenOnChanged: ((Bool) -> Void)?
    var onPermissionsVisibilityChanged: ((Bool) -> Void)?
    var onMeetingsFolderChanged: ((URL) -> Void)?
    var onActionItemsViewChanged: (() -> Void)?
    var onMeetingLanguageChanged: (() -> Void)?
    var onCalendarRemindersChanged: ((Bool) -> Void)?
    var onCalendarReminderRulesChanged: (() -> Void)?
    var onDictationKeyChanged: (() -> Void)?
    var onDictationPolishToolChanged: (() -> Void)?
    var onDictationKeyboardSettings: (() -> Void)?
    var onShortcutsChanged: (() -> Void)?
    var onShortcutRecordingChanged: ((Bool) -> Void)?
    var onClearLauncherHistory: (() -> Void)?
    private weak var recordingShortcutRow: ShortcutRecorderRow?

    init(settings: Settings,
         apiKeys: APIKeys,
         shellPaths: ShellToolPaths = .inert,
         onboarding: Onboarding? = nil,
         permissionActions: PermissionActions = .inert,
         microphones: any DictationMicrophoneListing = FixedMicrophones(),
         meetingLanguages: any MeetingLanguageListing = FixedMeetingLanguages(),
         speechModels: any SpeechModelDownloading = FixedSpeechModels(),
         updates: AppUpdating = UpdatesOff(),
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
        self.openURL = openURL
        self.repeatingCheck = repeatingCheck
        updatesSection = SettingsUpdatesView(updates: updates)
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        meetingLanguage = MeetingLanguagePopUp(settings: settings, languages: meetingLanguages)
        dictationLanguage = DictationLanguagePopUp(settings: settings)
        self.chooseFolder = chooseFolder
        self.chooseContext = chooseContext
        self.present = present
        self.activation = activation
        self.isWindowVisible = isWindowVisible
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 700),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.title = "Mysli"
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 640, height: 420)
        super.init(window: window)
        window.delegate = self
        content.view = NSView(frame: window.contentLayoutRect)
        window.contentViewController = content
        buildForm()
        if let onboarding, !onboarding.isFinished {
            makeOnboardingView(onboarding)
        } else {
            installCurrentContent()
        }
        refreshPermissionRequirements()
        // Once the AI page exists, its own key and shell path observers run `showAIChoices`.
        apiKeys.addObserver { [weak self] in
            guard let self, ai.made == nil else { return }
            showAIChoices()
        }
        shellPaths.addObserver { [weak self] in
            guard let self, ai.made == nil else { return }
            showAIChoices()
        }
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyDisplayOptions(.current) }
        }
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            visibilityObservers.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPermissionsVisibility() }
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

    func show(_ page: SettingsPage = .general) {
        loginError.stringValue = ""
        loginError.isHidden = true
        refresh()
        Task { [apiKeys] in await apiKeys.retryUnreadable() }
        installCurrentContent()
        if let onboarding, !onboarding.isFinished {
            onboardingView?.render()
        } else {
            sidebar.clearSearch()
            selectPage(page)
        }
        guard let window else { return }
        activation.open(window)
        present(window)
        if onboarding?.isFinished == false { window.makeFirstResponder(onboardingView?.controls.first) }
        refreshPermissionsVisibility()
    }

    private func makeOnboardingView(_ onboarding: Onboarding) {
        let actions = OnboardingActions(chooseFolder: { [weak self] in self?.folderClicked() },
                                        setReminders: { [weak self] in self?.onCalendarRemindersChanged?($0) },
                                        setReminderTime: { [weak self] in self?.setCalendarReminderTime($0) },
                                        setDictationKey: { [weak self] in self?.setDictationKey($0) },
                                        meetingLanguageChanged: { [weak self] in self?.onMeetingLanguageChanged?() },
                                        dictationPolishToolChanged: { [weak self] in self?.onDictationPolishToolChanged?() })
        let view = OnboardingView(model: onboarding, settings: settings, actions: actions, permissionActions: permissionActions,
                                  apiKeys: apiKeys, shellPaths: shellPaths, meetingLanguages: meetingLanguages,
                                  speechModels: speechModels, openURL: openURL, repeatingCheck: repeatingCheck)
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
            refresh()
            selectPage(.general)
            applyDisplayOptions(.current)
        }
        refreshPermissionsVisibility()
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
        content.addChild(settingsContent)
        SettingsLayout.fill(settingsContent.view, in: content.view)
    }

    func windowWillClose(_ notification: Notification) {
        pages.cancelShortcutRecording()
        refreshPermissionsVisibility(windowOpen: false)
        if let window { activation.close(window) }
    }

    // Sparkle's own update window can change the automatic install choice.
    func windowDidBecomeKey(_ notification: Notification) { updatesSection.refreshUpdates() }

    func windowDidMiniaturize(_ notification: Notification) { refreshPermissionsVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { refreshPermissionsVisibility() }

    /// Also tells setup whether it is on screen, for the live rows of its screenshot step.
    private func refreshPermissionsVisibility(windowOpen: Bool = true) {
        let onScreen = windowOpen && window.map(isWindowVisible) == true
        let needsPolling = onboarding?.isFinished == false ? onboarding?.step == .permissions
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
        refreshScreenshotSection()
        refreshLauncherSection()
    }

    /// The Mysli screenshot shortcuts that macOS uses now, for the section on the Screenshots page.
    func showScreenshotConflicts(_ shortcuts: [HotkeyShortcut]) { refreshScreenshotSection(conflicts: Set(shortcuts)) }

    /// The Launcher shortcuts that macOS uses now, for the Spotlight section on the Launcher page.
    func showLauncherConflicts(_ shortcuts: [HotkeyShortcut]) { refreshLauncherSection(conflicts: Set(shortcuts)) }

    private func refreshScreenshotSection(conflicts: Set<HotkeyShortcut>? = nil) {
        if screenshotConflictSection.made == nil, conflicts?.isEmpty ?? true { return }
        guard screenshotSection.update(conflicts: conflicts, screenshotsOn: settings.screenshotShortcutsEnabled,
                                       pageSelected: selectedPage == .screenshots) else { return }
        sidebar.refreshSearchResultsIfAvailabilityChanged()
        if selectedPage == .screenshots { updateKeyViewLoop() }
    }

    private func refreshLauncherSection(conflicts: Set<HotkeyShortcut>? = nil) {
        if launcherConflictSection.made == nil, conflicts?.isEmpty ?? true { return }
        guard launcherSection.update(conflicts: conflicts, launcherOn: settings.launcherEnabled,
                                     pageSelected: selectedPage == .launcher) else { return }
        sidebar.refreshSearchResultsIfAvailabilityChanged()
        if selectedPage == .launcher { updateKeyViewLoop() }
    }

    @discardableResult
    func showScreenshotSetupIfNeeded(issues: [HotkeyRegistrationIssue]) -> Bool {
        let conflicts = issues.filter {
            $0.shortcut.isScreenshot && $0.combination == $0.shortcut.defaultCombination && $0.failure == .systemConflict
        }.map(\.shortcut)
        guard onboarding?.isFinished != false, !conflicts.isEmpty, !settings.didShowScreenshotShortcutSetup else { return false }
        showScreenshotConflicts(conflicts)
        show(.screenshots)
        // The guidance shows only once, so keep the flag unset while the app is hidden or the window is minimized.
        guard let window, isWindowVisible(window), !screenshotSection.isHidden else { return false }
        settingsContent.view.layoutSubtreeIfNeeded()
        screenshotSection.scrollToVisible(screenshotSection.bounds)
        settings.didShowScreenshotShortcutSetup = true
        return true
    }

    /// Shows the saved preferences, also after the menu changed one while the window is open.
    func refresh() {
        refreshPermissionRequirements()
        launchAtLogin.state = settings.launchAtLogin ? .on : .off
        screenshotShortcuts.state = settings.screenshotShortcutsEnabled ? .on : .off
        windowTiling.state = settings.windowTilingEnabled ? .on : .off
        clipboardHistory.state = settings.clipboardHistoryEnabled ? .on : .off
        keepAwakeEnabled.state = settings.keepAwakeEnabled ? .on : .off
        meetingsEnabled.state = settings.meetingsEnabled ? .on : .off
        dictationEnabled.state = settings.dictationEnabled ? .on : .off
        launcherEnabled.state = settings.launcherEnabled ? .on : .off
        dictationNearbyText.state = settings.dictationNearbyText ? .on : .off
        dictationKey.setCarbonTitle(settings.dictationCarbonTitle)
        dictationKey.mode = settings.dictationKeyMode
        dictationLanguage.selectCurrent()
        pages.refreshShortcuts()
        showMicrophones()
        calendarReminders.isEnabled = settings.meetingsEnabled
        keepScreenOn.state = settings.keepDisplayAwake ? .on : .off
        calendarReminders.state = settings.calendarRecordingRemindersEnabled ? .on : .off
        teamsSpeakerNames.state = settings.teamsSpeakerNamesEnabled ? .on : .off
        actionItemsView.state = settings.actionItemsViewEnabled ? .on : .off
        refreshCalendarReminderRules()
        let duration = settings.thumbnailDuration
        thumbnailDuration.removeAllItems()
        for choice in ThumbnailDurationChoice.choices(including: duration) {
            thumbnailDuration.addItem(withTitle: choice.title)
            thumbnailDuration.lastItem?.representedObject = choice.duration
        }
        thumbnailDuration.select(thumbnailDuration.itemArray.first { $0.representedObject as? Double == duration })
        meetingLanguage.selectCurrent()
        summaryStyle.select(summaryStyle.itemArray.first { $0.representedObject as? SummaryStyle == settings.summaryStyle })
        summaryLanguage.select(summaryLanguage.itemArray.first { $0.representedObject as? SummaryLanguage == settings.summaryLanguage })
        ai.made?.refresh()
        speech.made?.render()
        showAIChoices()
        folderPath.stringValue = settings.meetingsFolder.path
        backgroundPath.stringValue = settings.meetingContextFile?.path ?? "None"
        folderPath.toolTip = folderPath.stringValue
        backgroundPath.toolTip = backgroundPath.stringValue
        folderPath.setAccessibilityValue(folderPath.stringValue)
        backgroundPath.setAccessibilityValue(backgroundPath.stringValue)
        clearBackground.isEnabled = settings.meetingContextFile != nil
        onboardingView?.showSavedSettings()
    }

    /// Shows the choices of the AI page on the Meetings and Dictation pages. Runs after each change
    /// on the AI page and of the keys.
    private func showAIChoices() {
        let hasKey: (LLMProvider) -> Bool = apiKeys.saved.contains
        let keyRejected: (LLMProvider) -> Bool = { [apiKeys] in apiKeys.keyState(for: $0) == .rejected }
        summaryToolMissing.show(MissingToolNote.summary(for: settings.summaryTool, hasKey: hasKey))
        dictationToolMissing.show(MissingToolNote.dictation(for: settings.dictationPolishToolInEffect(keys: apiKeys),
                                                            hasKey: hasKey, keyRejected: keyRejected))
        for (label, text) in [(summaryToolInWords, AISettingsView.summaryToolInWords(settings)),
                              (polishToolInWords, AISettingsView.polishToolInWords(settings, keys: apiKeys))] {
            label.stringValue = text
            label.toolTip = text
            label.setAccessibilityValue(text)
        }
        sidebar.refreshSearchResultsIfAvailabilityChanged()
        updateKeyViewLoop()
    }

    private func buildForm() {
        for (control, action) in [
            (launchAtLogin, #selector(loginChanged)), (screenshotShortcuts, #selector(screenshotsChanged)),
            (windowTiling, #selector(tilingChanged)), (clipboardHistory, #selector(clipboardChanged)),
            (keepAwakeEnabled, #selector(keepAwakeChanged)), (meetingsEnabled, #selector(meetingsChanged)),
            (keepScreenOn, #selector(keepScreenOnChanged)), (calendarReminders, #selector(calendarChanged)),
            (teamsSpeakerNames, #selector(teamsChanged)), (actionItemsView, #selector(actionItemsViewChanged)),
            (calendarReminderEvents, #selector(calendarReminderEventsChanged)),
            (chooseMeetingsFolder, #selector(folderClicked)), (chooseBackground, #selector(contextClicked)),
            (clearBackground, #selector(clearClicked)), (summaryStyle, #selector(summaryStyleChanged)),
            (summaryLanguage, #selector(summaryLanguageChanged)),
            (thumbnailDuration, #selector(durationChanged)),
            (restartSetup, #selector(showSetupAgain)), (changeSummaryTool, #selector(openAIPage)),
            (changePolishTool, #selector(openAIPage)),
            (dictationEnabled, #selector(dictationChanged)), (dictationNearbyText, #selector(nearbyTextChanged)),
            (dictationKeyboard, #selector(openDictationKeyboard)),
            (dictationMicrophone, #selector(dictationMicrophoneChanged)),
            (launcherEnabled, #selector(launcherChanged)),
            (clearLauncherHistory, #selector(clearLauncherHistoryClicked))
        ] as [(NSControl, Selector)] {
            control.target = self
            control.action = action
        }
        thumbnailDuration.setAccessibilityLabel("Show thumbnail for")
        launchAtLogin.setAccessibilityLabel("Launch at login")
        screenshotShortcuts.setAccessibilityLabel("Use Mysli for screenshots")
        windowTiling.setAccessibilityLabel("Enable window tiling")
        clipboardHistory.setAccessibilityLabel("Record clipboard history")
        keepAwakeEnabled.setAccessibilityLabel("Enable Keep Awake")
        meetingsEnabled.setAccessibilityLabel("Enable Meetings")
        dictationEnabled.setAccessibilityLabel("Enable Dictation")
        launcherEnabled.setAccessibilityLabel("Enable Launcher")
        clearLauncherHistory.setAccessibilityLabel("Clear Launcher History")
        clearLauncherHistory.bezelStyle = .rounded
        dictationNearbyText.setAccessibilityLabel("Send text near the cursor")
        dictationKey.onChoose = { [weak self] in self?.setDictationKey($0) }
        dictationKeyboard.setAccessibilityLabel("Open Keyboard Settings for Fn")
        dictationMicrophone.setAccessibilityLabel("Dictation microphone")
        // An unplugged choice keeps the disabled state that DictationMicrophoneOption gives it.
        dictationMicrophone.autoenablesItems = false
        keepScreenOn.setAccessibilityLabel("Keep screen on")
        calendarReminders.setAccessibilityLabel("Calendar recording reminders")
        teamsSpeakerNames.setAccessibilityLabel("Teams speaker names")
        actionItemsView.setAccessibilityLabel("Action Items view")
        calendarReminderTime.onChoose = { [weak self] in self?.setCalendarReminderTime($0) }
        calendarReminderEvents.setAccessibilityLabel("Remind for")
        for (title, needsLink) in [("All events", false), ("Only events with a video meeting link", true)] {
            calendarReminderEvents.addItem(withTitle: title)
            calendarReminderEvents.lastItem?.representedObject = needsLink
        }
        summaryStyle.setAccessibilityLabel("Summary style")
        for style in SummaryStyle.allCases {
            summaryStyle.addItem(withTitle: style.title)
            summaryStyle.lastItem?.representedObject = style
        }
        summaryLanguage.setAccessibilityLabel("Summary language")
        let matchItem = NSMenuItem(title: SummaryLanguage.matchTranscript.displayName, action: nil, keyEquivalent: "")
        matchItem.representedObject = SummaryLanguage.matchTranscript
        summaryLanguage.menu?.addItem(matchItem)
        summaryLanguage.menu?.addItem(.separator())
        for choice in WhisperLanguages.choices {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = SummaryLanguage.code(choice.code)
            summaryLanguage.menu?.addItem(item)
        }
        chooseMeetingsFolder.setAccessibilityLabel("Choose meetings folder")
        chooseBackground.setAccessibilityLabel("Choose background file")
        clearBackground.setAccessibilityLabel("Clear background file")
        changeSummaryTool.setAccessibilityLabel("Open the AI page to change the summary tool")
        changePolishTool.setAccessibilityLabel("Open the AI page to change the polish tool")
        folderPath.setAccessibilityLabel("Meetings folder")
        backgroundPath.setAccessibilityLabel("Background file")
        summaryToolInWords.setAccessibilityLabel("Summary tool")
        polishToolInWords.setAccessibilityLabel("Polish tool")
        restartSetup.bezelStyle = .rounded
        func column(_ views: [NSView]) -> NSView {
            let column = SettingsLayout.stack(spacing: 6)
            for view in views { SettingsLayout.add(view, to: column) }
            return column
        }
        var destinations: [SettingsSearchDestination] = []
        /// Search finds the row at once. Its page makes the view.
        func row(_ page: SettingsPage, _ title: String, detail: String? = nil, value: NSTextField? = nil,
                 control: NSView, focus: NSView? = nil, keywords: [String] = []) -> SettingsLazy<NSView> {
            let view = SettingsLazy { value.map { SettingsLayout.row(title, value: $0, control: control) }
                ?? SettingsLayout.row(title, detail: detail, control: control) }
            destinations.append(.init(item: .init(page: page, title: title, detail: detail ?? "", keywords: keywords)) {
                .init(view: view.value, control: focus ?? control)
            })
            return view
        }
        func pathRow(_ page: SettingsPage, _ title: String, path: NSTextField, buttons: [NSButton], keywords: [String]) -> SettingsLazy<NSView> {
            row(page, title, value: path, control: NSStackView(views: buttons), focus: buttons.first, keywords: keywords)
        }
        loginError.textColor = .systemRed
        loginError.isHidden = true
        calendarStatus.isHidden = true
        destinations.append(.init(
            item: .init(page: .screenshots, title: "macOS shortcuts",
                        detail: "Turn off the macOS screenshot shortcuts that Mysli uses.",
                        keywords: ["screenshot shortcuts keyboard conflict system settings"]),
            isAvailable: { [weak self] in self?.screenshotConflictSection.made?.isHidden == false },
            target: { [unowned self] in .init(view: screenshotSection, control: screenshotSection.guide.keyboardSettings) }
        ))
        destinations.append(.init(
            item: .init(page: .launcher, title: "macOS Spotlight shortcut",
                        detail: "Turn off macOS's Spotlight shortcut so Launcher can use Command + Space.",
                        keywords: ["spotlight command space shortcut conflict keyboard settings"]),
            isAvailable: { [weak self] in self?.launcherConflictSection.made?.isHidden == false },
            target: { [unowned self] in .init(view: launcherSection, control: launcherSection.guide.keyboardSettings) }
        ))
        let dictationKeyboardHelp = "For Fn, set ‘Press 🌐 key to’ to ‘Do Nothing’ in Keyboard Settings. Mysli never changes this setting."
        destinations.append(.init(item: .init(page: .dictation, title: dictationKeyboard.title,
                                              detail: dictationKeyboardHelp),
                                  view: dictationKeyboard, control: dictationKeyboard))
        let launch = row(.general, "Launch at login", control: launchAtLogin, keywords: ["startup start automatically boot"])
        let setup = row(.general, "Setup guide", detail: "Go through the first-launch setup again. Your settings stay as they are until you change them.",
                        control: restartSetup, keywords: [restartSetup.title, "onboarding welcome"])
        func registerToolPage(_ page: SettingsPage, views: @escaping () -> [NSView]) -> [SettingsSearchDestination] {
            pages.registerToolPage(page,
                                   settings: settings,
                                   onShortcutChanged: { [weak self] in self?.shortcutChanged() },
                                   onShortcutRecordingChanged: { [weak self] row, recording in
                                       self?.shortcutRecordingChanged(row, recording: recording)
                                   },
                                   views: views)
        }
        destinations += registerToolPage(.general) { [unowned self] in
            [SettingsLayout.group([column([launch.value, loginError]), setup.value]), updatesSection]
        }
        let screenshots = row(.screenshots, "Use Mysli for screenshots", detail: "When off, Shift + Command + 3 and 4 go back to macOS.",
                              control: screenshotShortcuts, keywords: ["screen capture hotkey"])
        let thumbnail = row(.screenshots, "Show thumbnail for", control: thumbnailDuration, keywords: ["preview duration timeout seconds forever"])
        destinations += registerToolPage(.screenshots) { [unowned self] in
            [SettingsLayout.group([screenshots.value, thumbnail.value]), screenshotSection]
        }
        let clipboard = row(.clipboard, "Clipboard history", detail: "Keep recent copies until you quit Mysli.", control: clipboardHistory,
                            keywords: ["copy paste"])
        destinations += registerToolPage(.clipboard) { [SettingsLayout.group([clipboard.value])] }
        let tiling = row(.windows, "Window tiling", detail: "Move windows with Control + Option.", control: windowTiling,
                         keywords: ["arrange resize snap maximize center"])
        destinations += registerToolPage(.windows) { [SettingsLayout.group([tiling.value])] }
        let keepAwake = row(.keepAwake, "Keep Awake", control: keepAwakeEnabled, keywords: ["sleep prevent caffeine caffeinate"])
        let keepScreen = row(.keepAwake, "Keep screen on", detail: "The display stays awake too while a session runs.",
                             control: keepScreenOn, keywords: ["display sleep"])
        destinations += registerToolPage(.keepAwake) {
            [SettingsLayout.group([keepAwake.value, keepScreen.value]), SettingsNote("Start a session from the Mysli menu.")]
        }
        let meetings = row(.meetings, "Meetings", control: meetingsEnabled, keywords: ["recording call audio transcript"])
        let folder = pathRow(.meetings, "Meetings folder", path: folderPath, buttons: [chooseMeetingsFolder], keywords: ["save location path directory"])
        let language = row(.meetings, "Language",
                           detail: "The language spoken in your meetings, or Automatic to detect it. A change applies to the next transcript.",
                           control: meetingLanguage, keywords: ["meeting locale transcription speech whisper english automatic detect"])
        let teams = row(.meetings, "Teams speaker names", detail: "Final remote lines can show Teams names during recording and in the saved transcript. Applies from the next recording.",
                        control: teamsSpeakerNames, keywords: ["people participants identify recognition"])
        let reminders = row(.meetings, "Calendar reminders", detail: "Calendar events offer recording reminders. Mysli never starts or stops recording automatically.",
                            control: calendarReminders, keywords: ["schedule notifications alerts"])
        let remindMe = row(.meetings, "Remind me", control: calendarReminderTime, keywords: ["calendar reminder time minutes before start"])
        let remindFor = row(.meetings, "Remind for", detail: "A video meeting link is a Teams, Google Meet, or Zoom link in the event notes, location, or URL.",
                            control: calendarReminderEvents, keywords: ["calendar reminders filter events teams zoom google meet video link"])
        let style = row(.meetings, "Summary style",
                        detail: "Adapts sections to the call, or choose a fixed template. Applies to the next summary.",
                        control: summaryStyle,
                        keywords: ["template format automatic adaptive standard brief slack 1:1 talk notes"])
        let sumLang = row(.meetings, "Summary language",
                          detail: "Match the transcript, or always write notes in one language (marking translated parts).",
                          control: summaryLanguage,
                          keywords: ["summary notes language translate english finnish swedish multilingual"])
        let background = pathRow(.meetings, "Background file", path: backgroundPath, buttons: [chooseBackground, clearBackground],
                                 keywords: ["context summary information"])
        let actionItems = row(.meetings, "Action Items view",
                              detail: "Experimental. Show an Action Items view in the meeting viewer sidebar across recent summaries.",
                              control: actionItemsView,
                              keywords: ["tasks", "follow-ups", "checklist", "todo", "experimental"])
        destinations += pages.registerToolPage(.meetings) { [unowned self] in [
            SettingsLayout.sectionTitle("Recording"),
            SettingsLayout.group([meetings.value, folder.value, column([language.value, meetingLanguage.noteLabel]), teams.value]),
            SettingsLayout.sectionTitle("Calendar reminders"),
            SettingsLayout.group([column([reminders.value, calendarStatus]), remindMe.value, remindFor.value]),
            SettingsLayout.sectionTitle("Summary"),
            SettingsLayout.group([
                style.value,
                sumLang.value,
                background.value,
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
        let dictationLang = row(.dictation, "Language",
                                detail: "Automatic detects the language. Spoken formatting such as “comma” and “new line” applies only to English.",
                                control: dictationLanguage,
                                keywords: ["dictation language locale speech whisper english automatic multilingual"])
        let microphone = row(.dictation, "Microphone", control: dictationMicrophone, keywords: ["input device headset usb audio"])
        let nearbyText = row(.dictation, "Send text near the cursor", detail: "Share up to 500 characters before the cursor with the polish tool. Secure fields are excluded.",
                             control: dictationNearbyText, keywords: ["preceding nearby context privacy"])
        destinations += registerToolPage(.dictation) { [unowned self] in [
            SettingsLayout.group([
                dictation.value,
                // Not a search result: search leads to the pop-up on the AI page.
                SettingsLayout.row("Polish tool", value: polishToolInWords, control: changePolishTool),
                holdKey.value, dictationLang.value, microphone.value, nearbyText.value
            ]),
            dictationToolMissing,
            SettingsNote("Fn needs Input Monitoring. Both options need Microphone and Accessibility. Grant them on the Permissions page."),
            SettingsNote(dictationKeyboardHelp),
            SettingsLayout.trailing(dictationKeyboard)
        ] }
        let launcher = row(.launcher, "Launcher",
                           detail: "Search apps, System Settings, Mysli actions, and offline calculations from the keyboard.",
                           control: launcherEnabled,
                           keywords: ["spotlight app launch search calculator convert quick open"])
        let launcherHistory = row(.launcher, "Launcher history",
                                  detail: "Clear learned app rankings and short-prefix history stored on this Mac.",
                                  control: clearLauncherHistory,
                                  keywords: ["frecency clear reset history usage"])
        destinations += registerToolPage(.launcher) { [unowned self] in [
            SettingsLayout.group([launcher.value, launcherHistory.value]),
            launcherSection,
            SettingsNote("Everything runs offline on this Mac and needs no special permissions.")
        ] }
        destinations += pages.registerToolPage(.ai) { [unowned self] in [aiPage, speechModelRow] }
        pages.register(.permissions) { [unowned self] in
            let content = SettingsLayout.stack(spacing: 14)
            SettingsLayout.add(permissionsPage, to: content)
            return content
        }
        pages.register(.help) { [unowned self] in helpPage }
        destinations += pages.pageAndGuideDestinations(besides: destinations)
        // The first search makes the views of the AI, Permissions, and Help pages, for their own results.
        sidebar.makeCatalog = { [unowned self, destinations] in
            destinations + aiPage.searchDestinations + speechModelRow.searchDestinations
                + updatesSection.searchDestinations + permissionsPage.searchDestinations + helpPage.searchDestinations
        }
        sidebar.onSearchChanged = { [weak self] in self?.updateKeyViewLoop() }
        meetingLanguage.onChoose = { [weak self] in
            guard let self else { return }
            self.onMeetingLanguageChanged?()
        }
        let detail = NSViewController()
        detail.view = pageContainer
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.canCollapse = false
        sidebarItem.minimumThickness = 210
        sidebarItem.maximumThickness = 260
        sidebarItem.holdingPriority = .defaultHigh
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 400
        settingsContent.splitView.isVertical = true
        settingsContent.splitView.dividerStyle = .thin
        settingsContent.addSplitViewItem(sidebarItem)
        settingsContent.addSplitViewItem(detailItem)
        sidebar.onSelect = { [weak self] row in
            guard let self else { return }
            switch row {
            case .page(let page):
                if selectedPage != page { selectPage(page) }
            case .result(let destination):
                revealSearchResult(destination)
            case .header:
                break
            }
        }
        window?.initialFirstResponder = launchAtLogin
        if onboarding?.isFinished != false {
            selectPage(.general)
        }
    }

    private func selectPage(_ page: SettingsPage, focusSidebar: Bool = true) {
        let changed = selectedPage != page
        if changed { pages.cancelShortcutRecording() }
        selectedPage = page
        refreshScreenshotSection()
        refreshLauncherSection()
        for (candidate, scroll) in pages.built where candidate != page {
            scroll.isHidden = true
            scroll.removeFromSuperview()
        }
        let scroll = pages.scrollView(for: page)
        scroll.isHidden = false
        if scroll.superview !== pageContainer { SettingsLayout.fill(scroll, in: pageContainer) }
        if page == .meetings {
            meetingLanguage.refresh()
        }
        if page == .dictation {
            dictationLanguage.prepareAndSelect()
            microphoneDevices = microphones.inputDevices()
            showMicrophones()
        }
        if page == .ai {
            speechModelRow.check()
            aiPage.lookForTools()
        }
        if changed { applyDisplayOptions(.current) }
        sidebar.select(page)
        updateKeyViewLoop()
        if focusSidebar { sidebar.tableView.window?.makeFirstResponder(sidebar.tableView) }
        refreshPermissionsVisibility()
    }

    private func revealSearchResult(_ destination: SettingsSearchDestination) {
        selectPage(destination.item.page, focusSidebar: false)
        let target = destination.target()
        target.reveal?()
        settingsContent.view.layoutSubtreeIfNeeded()
        if !target.view.isHiddenOrHasHiddenAncestor {
            target.view.scrollToVisible(target.view.bounds.insetBy(dx: 0, dy: -16))
        }
        let window = sidebar.tableView.window
        let focus = [target.control, target.otherControl].compactMap { $0 }
            .first { !$0.isHiddenOrHasHiddenAncestor && $0.acceptsFirstResponder }
        if let focus {
            window?.makeFirstResponder(focus)
        } else {
            window?.makeFirstResponder(sidebar.tableView)
        }
    }

    @objc func showFind(_ sender: Any?) {
        guard let window = sidebar.searchField.window else { return }
        window.makeFirstResponder(sidebar.searchField)
        sidebar.searchField.selectText(nil)
    }

    override func cancelOperation(_ sender: Any?) {
        guard sidebar.isSearching else { return super.cancelOperation(sender) }
        sidebar.clearSearch()
        showFind(sender)
    }

    private func updateKeyViewLoop() {
        let controls: [NSView] = switch selectedPage {
        case .general: [launchAtLogin, restartSetup] + updatesSection.controls
        case .screenshots: [screenshotShortcuts, thumbnailDuration] + (screenshotConflictSection.made?.controls ?? [])
        case .clipboard: [clipboardHistory]
        case .windows: [windowTiling]
        case .keepAwake: [keepAwakeEnabled, keepScreenOn]
        case .meetings: [meetingsEnabled, chooseMeetingsFolder, meetingLanguage, teamsSpeakerNames, calendarReminders,
                         calendarReminderTime, calendarReminderEvents, summaryStyle, summaryLanguage, chooseBackground, clearBackground, changeSummaryTool]
        case .dictation: [dictationEnabled, changePolishTool, dictationKey, dictationLanguage, dictationMicrophone, dictationNearbyText, dictationKeyboard]
        case .launcher: [launcherEnabled, clearLauncherHistory] + (launcherConflictSection.made?.controls ?? [])
        case .ai: aiPage.controls + speechModelRow.controls
        case .permissions: permissionsPage.controls
        case .help: helpPage.controls
        }
        let navigation: [NSView] = [sidebar.searchField] + (sidebar.tableView.numberOfRows > 0 ? [sidebar.tableView] : [])
        let keyViews = navigation + controls + pages.shortcutControls(for: selectedPage) + (pages.guides(for: selectedPage)?.buttons ?? [])
        for (control, next) in zip(keyViews, keyViews.dropFirst() + [sidebar.searchField]) { control.nextKeyView = next }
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
        func apply(in view: NSView) {
            (view as? SettingsBackground)?.apply(options)
            (view as? SettingsGlass)?.apply(options)
            for child in view.subviews { apply(in: child) }
        }
        apply(in: settingsContent.view)
        if let onboardingView {
            apply(in: onboardingView)
            onboardingView.updateDisplayOptions()
        }
    }

    @objc private func loginChanged() {
        let failure = settings.setLaunchAtLogin(launchAtLogin.state == .on)
        loginError.stringValue = failure.map { "Could not change launch at login. \($0)" } ?? ""
        loginError.isHidden = failure == nil
        launchAtLogin.state = settings.launchAtLogin ? .on : .off
    }

    @objc private func screenshotsChanged() {
        onToolChanged?(.screenshots, screenshotShortcuts.state == .on)
    }

    @objc private func keepScreenOnChanged() {
        settings.keepDisplayAwake = keepScreenOn.state == .on
        onKeepScreenOnChanged?(settings.keepDisplayAwake)
    }

    @objc private func keepAwakeChanged() {
        onToolChanged?(.keepAwake, keepAwakeEnabled.state == .on)
    }

    @objc private func meetingsChanged() {
        onToolChanged?(.meetings, meetingsEnabled.state == .on)
    }

    @objc private func dictationChanged() {
        onToolChanged?(.dictation, dictationEnabled.state == .on)
    }

    @objc private func launcherChanged() {
        onToolChanged?(.launcher, launcherEnabled.state == .on)
    }

    @objc private func clearLauncherHistoryClicked() {
        onClearLauncherHistory?()
    }

    @objc private func nearbyTextChanged() {
        settings.dictationNearbyText = dictationNearbyText.state == .on
    }

    /// The Dictation page and onboarding both choose the key here.
    private func setDictationKey(_ mode: DictationKeyMode) {
        settings.dictationKeyMode = mode
        dictationKey.mode = mode
        refreshPermissionRequirements()
        onDictationKeyChanged?()
    }

    @objc private func openDictationKeyboard() { onDictationKeyboardSettings?() }

    @objc private func dictationMicrophoneChanged() {
        guard let option = dictationMicrophone.selectedItem.flatMap(DictationMicrophoneOption.init(menuItem:)) else { return }
        settings.dictationMicrophone = option.device
        showMicrophones()
    }

    private func showMicrophones() {
        let items = DictationMicrophoneOption.menuItems(selected: settings.dictationMicrophone, devices: microphoneDevices)
        // Find the choice first. Adding the first item makes the pop-up select it and check it.
        let current = items.first { $0.state == .on }
        dictationMicrophone.removeAllItems()
        items.forEach { dictationMicrophone.menu?.addItem($0) }
        dictationMicrophone.select(current)
    }

    @objc private func tilingChanged() {
        onToolChanged?(.windows, windowTiling.state == .on)
    }

    @objc private func clipboardChanged() {
        onToolChanged?(.clipboard, clipboardHistory.state == .on)
    }

    @objc private func calendarChanged() {
        onCalendarRemindersChanged?(calendarReminders.state == .on)
    }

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

    /// Selects the item that holds `value`. A saved value that no item holds gets its own item.
    private static func select<Value: Equatable>(_ value: Value, in menu: NSPopUpButton, customTitle: String) {
        if !menu.itemArray.contains(where: { $0.representedObject as? Value == value }) {
            menu.addItem(withTitle: customTitle)
            menu.lastItem?.representedObject = value
        }
        menu.select(menu.itemArray.first { $0.representedObject as? Value == value })
    }

    private func refreshCalendarReminderRules() {
        calendarReminderTime.minutes = settings.calendarReminderLeadMinutes
        Self.select(settings.calendarRemindersNeedVideoLink, in: calendarReminderEvents, customTitle: "")
        for control in [calendarReminderTime, calendarReminderEvents] {
            control.isEnabled = settings.meetingsEnabled && settings.calendarRecordingRemindersEnabled
        }
    }

    func showCalendarStatus(_ status: CalendarReminderController.Status) {
        refreshPermissionRequirements()
        calendarReminders.state = settings.calendarRecordingRemindersEnabled ? .on : .off
        refreshCalendarReminderRules()
        onboardingView?.showSavedSettings()
        let text = switch status {
        case .off, .ready: ""
        case .requestingAccess: "Asking for Calendar access…"
        case .calendarAccessRequired: "Allow Calendar access for Mysli in System Settings > Privacy & Security > Calendars."
        case .notificationsRequired: "Allow notifications for Mysli in System Settings > Notifications."
        case .readFailed: "Mysli could not read your calendars. It tries again every minute."
        case .notificationFailed: "Mysli could not show a calendar reminder. It tries again every minute."
        }
        calendarStatus.stringValue = text
        calendarStatus.isHidden = text.isEmpty
        calendarStatus.textColor = status == .requestingAccess ? .secondaryLabelColor : .systemRed
    }

    @objc private func teamsChanged() {
        settings.teamsSpeakerNamesEnabled = teamsSpeakerNames.state == .on
    }

    @objc private func actionItemsViewChanged() {
        settings.actionItemsViewEnabled = actionItemsView.state == .on
        onActionItemsViewChanged?()
    }

    @objc private func summaryStyleChanged() {
        guard let style = summaryStyle.selectedItem?.representedObject as? SummaryStyle else { return }
        settings.summaryStyle = style
    }

    @objc private func summaryLanguageChanged() {
        guard let language = summaryLanguage.selectedItem?.representedObject as? SummaryLanguage else { return }
        settings.summaryLanguage = language
    }

    @objc private func durationChanged() {
        guard let duration = thumbnailDuration.selectedItem?.representedObject as? Double else { return }
        settings.thumbnailDuration = duration
    }

    @objc private func openAIPage() { selectPage(.ai) }

    @objc private func folderClicked() {
        guard let window else { return }
        chooseFolder(window, settings.meetingsFolder) { [weak self] url in
            guard let self, let url else { return }
            settings.meetingsFolder = url
            refresh()
            onMeetingsFolderChanged?(url)
        }
    }

    @objc private func contextClicked() {
        guard let window else { return }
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
