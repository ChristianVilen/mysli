import AppKit

/// Hosts Home, Meetings, Ask, and Settings (plus Onboarding) in one unified window.
@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, WindowFinding, NSMenuItemValidation, SettingsWindowHosting {
    enum Tab: Int, CaseIterable {
        case home
        case meetings
        case ask
        case settings

        var title: String {
            switch self {
            case .home: "Home"
            case .meetings: "Meetings"
            case .ask: "Ask"
            case .settings: "Settings"
            }
        }

        var symbolName: String {
            switch self {
            case .home: "house"
            case .meetings: "waveform"
            case .ask: "sparkles"
            case .settings: "gearshape"
            }
        }
    }

    private static let initialSidebarWidth: CGFloat = 232
    private static let initialSettingsSidebarWidth: CGFloat = 220

    var homeView: HomeView { ensureHomeView() }
    private(set) var selectedTab: Tab = .home
    /// Built lazily on user action so opening Home never reads the meetings folder.
    private(set) var meetingsSplit: MeetingViewerSplitController?
    var detail: MeetingViewerDetailController? { meetingsSplit?.detail }
    private(set) var askController: MeetingAskController?
    var askView: MeetingAskView? { askController?.view }
    private(set) var settingsController: SettingsWindowController?
    private(set) var prepSheet: MeetingPrepSheetController?
    private(set) var filingSheet: KnowledgeBaseFilingSheetController?

    var homeActions = HomeActions() {
        didSet { homeViewStorage?.actions = homeActions }
    }
    var onHomeShown: (() -> Void)?
    var onHomeOpened: (() -> Void)?
    var onHomeVisibilityChanged: ((Bool) -> Void)?
    var onHomeBecameKey: (() -> Void)?
    var onSettingsShown: (() -> Void)?
    var onOpenSettings: ((SettingsPage) -> Void)?
    var spotlightOverlay: FeatureSpotlightOverlayView? { spotlightPresenter.overlay }
    var hasActiveSheet: Bool {
        window?.attachedSheet != nil
            || prepSheet != nil
            || filingSheet != nil
            || settingsController?.hasActiveSheet == true
    }
    var isWindowShowingHome: Bool { selectedTab == .home && window.map(isWindowVisible) == true }

    var hostWindow: NSWindow? { window }
    var isShowingHostedSettings: Bool { selectedTab == .settings && window.map(isWindowVisible) == true }
    var hasHostedSpotlight: Bool { spotlightOverlay != nil }
    var hostedSpotlightOverlay: FeatureSpotlightOverlayView? { spotlightOverlay }

    private let services: MeetingViewerServices
    private let now: () -> Date
    private let activation: OrdinaryWindowActivation
    private let present: @MainActor (NSWindow) -> Void
    private let presentSheet: @MainActor (NSWindow, NSWindow) -> Void
    private let isWindowVisible: (NSWindow) -> Bool
    private let root = NSViewController()
    private let rootContainer = SpotlightHostContainerView()
    private let windowBackground = SettingsBackground()
    private let contentHost = NSView()
    private var contentTopToTopBar: NSLayoutConstraint!
    private var contentTopToRoot: NSLayoutConstraint!
    private lazy var spotlightPresenter = FeatureSpotlightPresenter(container: rootContainer)
    private var homeViewStorage: HomeView?
    private var homeScroll: NSScrollView?
    private var askScroll: NSScrollView?
    private var displayOptions = SettingsDisplayOptions.current
    private var displayObserver: NSObjectProtocol?
    private var visibilityObservers: [NSObjectProtocol] = []
    private var homeVisible = false
    private var settingsVisible = false
    private var wasShown = false
    private var isPresenting = false
    private var didPositionMeetingsSidebar = false
    private var didPositionSettingsSidebar = false

    private(set) lazy var topBar: WorkspaceTopBar = WorkspaceTopBar(
        tabs: Tab.allCases.map { ($0.title, $0.symbolName) },
        onSelectTab: self,
        selectAction: #selector(tabSegmentChanged(_:)),
        onToggleSidebar: self,
        toggleSidebarAction: #selector(toggleSidebar(_:))
    )
    var tabControl: NSSegmentedControl { topBar.tabControl }
    var toggleSidebarButton: NSButton { topBar.toggleSidebarButton }

    private lazy var showInFinderItem = makeMenuItem("Show in Finder", #selector(showInFinderClicked))
    private lazy var openInDefaultAppItem = makeMenuItem("Open in Default App", #selector(openInDefaultAppClicked))
    private(set) lazy var sendToKBMenuItem = makeMenuItem("Send to Knowledge Base…", #selector(sendToKBClicked))
    private lazy var updateSummaryItem = makeMenuItem("Update Summary", #selector(updateSummaryClicked))
    private lazy var updateSummaryAsItem = makeUpdateSummaryAsItem()
    private lazy var updateNotesItem = makeMenuItem("Update Notes", #selector(updateNotesClicked))
    private lazy var meetingSettingsItem = makeMenuItem("Meeting Settings…", #selector(meetingSettingsClicked))
    private(set) lazy var moreMenu = makeMoreMenu()

    init(services: MeetingViewerServices,
         now: @escaping () -> Date = Date.init,
         activation: OrdinaryWindowActivation = .shared,
         present: @escaping @MainActor (NSWindow) -> Void = WorkspaceWindowController.presentWindow,
         presentSheet: @escaping @MainActor (NSWindow, NSWindow) -> Void = { $0.beginSheet($1) },
         isWindowVisible: @escaping (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized && !NSApp.isHidden }) {
        self.services = services
        self.now = now
        self.activation = activation
        self.present = present
        self.presentSheet = presentSheet
        self.isWindowVisible = isWindowVisible

        let window = WorkspaceWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = Bundle.main.appName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = nil
        super.init(window: window)

        rootContainer.frame = window.contentLayoutRect
        root.view = rootContainer
        window.contentViewController = root
        window.setContentSize(NSSize(width: 1060, height: 700))
        window.contentMinSize = NSSize(width: 640, height: 460)
        window.delegate = self

        setupRootLayout()
        updateWindow()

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

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func setupRootLayout() {
        windowBackground.apply(displayOptions)
        SettingsLayout.fill(windowBackground, in: rootContainer)

        topBar.translatesAutoresizingMaskIntoConstraints = false
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        rootContainer.addSubview(contentHost)
        rootContainer.addSubview(topBar)

        contentTopToTopBar = contentHost.topAnchor.constraint(equalTo: topBar.bottomAnchor)
        contentTopToRoot = contentHost.topAnchor.constraint(equalTo: rootContainer.topAnchor)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: rootContainer.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),

            contentTopToTopBar,
            contentHost.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor)
        ])

        let size = rootContainer.bounds.size
        let contentHeight = max(0, size.height - WorkspaceTopBar.height)
        contentHost.frame = NSRect(x: 0, y: 0, width: size.width, height: contentHeight)
        topBar.frame = NSRect(x: 0, y: contentHeight, width: size.width, height: WorkspaceTopBar.height)
        topBar.applyDisplayOptions(displayOptions)
    }

    static func presentWindow(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func attachSettings(_ controller: SettingsWindowController) {
        guard settingsController !== controller else { return }
        settingsController = controller
        controller.attachHost(self)
        controller.applyDisplayOptions(displayOptions)
    }

    func show(_ tab: Tab = .home, spotlight: FeatureSpotlightTrigger = .automatic) {
        if spotlightOverlay != nil {
            dismissSpotlight(animated: false, restoreFocus: false)
        }
        applyTabSelection(tab, triggerReload: true, finalize: false)
        updateWindow()
        bringToFront()
        if tab == .ask {
            askController?.focus()
        } else if tab == .settings, let settingsController {
            if settingsController.isOnboardingActive {
                window?.makeFirstResponder(settingsController.onboardingView?.controls.first)
            } else {
                window?.makeFirstResponder(settingsController.sidebar.tableView)
            }
        }
        if tab == .home, spotlight == .automatic, !hasActiveSheet, spotlightOverlay == nil {
            onHomeOpened?()
        }
        refreshVisibility()
    }

    func presentHostedSettings(isOnboarding: Bool, spotlight: FeatureSpotlightTrigger) {
        if spotlightOverlay != nil {
            dismissSpotlight(animated: false, restoreFocus: false)
        }
        applyTabSelection(.settings, triggerReload: true, finalize: false, prepareSettings: false)
        updateWindow()
        bringToFront()
        if !isOnboarding, let tableView = settingsController?.sidebar.tableView, tableView.window === window {
            window?.makeFirstResponder(tableView)
        }
        refreshVisibility()
    }

    func hostedOnboardingDidFinish() {
        applyTabSelection(.home, triggerReload: true, finalize: false)
        updateWindow()
        if window?.isVisible == true {
            window?.makeFirstResponder(homeView.controls.first)
        }
        refreshVisibility()
    }

    func presentHostedSpotlight(_ spotlight: FeatureSpotlight,
                                canRemindLater: Bool,
                                onPrimaryAction: @escaping () -> Void,
                                onRemindOrDismiss: @escaping () -> Void,
                                onDismissPermanently: @escaping () -> Void) {
        presentSpotlight(
            spotlight,
            canRemindLater: canRemindLater,
            onPrimaryAction: onPrimaryAction,
            onRemindOrDismiss: onRemindOrDismiss,
            onDismissPermanently: onDismissPermanently
        )
    }

    func dismissHostedSpotlight(animated: Bool, restoreFocus: Bool) {
        dismissSpotlight(animated: animated, restoreFocus: restoreFocus)
    }

    func presentSpotlight(_ spotlight: FeatureSpotlight,
                          canRemindLater: Bool,
                          onPrimaryAction: @escaping () -> Void,
                          onRemindOrDismiss: @escaping () -> Void,
                          onDismissPermanently: @escaping () -> Void) {
        let canShowOnTab = selectedTab == .home
            || (selectedTab == .settings && settingsController?.isOnboardingActive != true)
        guard canShowOnTab, !hasActiveSheet else { return }
        spotlightPresenter.present(
            spotlight,
            canRemindLater: canRemindLater,
            in: window,
            onPrimaryAction: onPrimaryAction,
            onRemindOrDismiss: onRemindOrDismiss,
            onDismissPermanently: onDismissPermanently,
            updateKeyViewLoop: { [weak self] in self?.updateActiveKeyViewLoop() }
        )
    }

    func dismissSpotlight(animated: Bool = true, restoreFocus: Bool = true) {
        let fallback: NSView? = switch selectedTab {
        case .home: homeView.controls.first
        case .settings: settingsController?.sidebar.tableView
        case .meetings, .ask: nil
        }
        spotlightPresenter.dismiss(
            animated: animated,
            restoreFocus: restoreFocus,
            in: window,
            fallbackResponder: fallback,
            updateKeyViewLoop: { [weak self] in self?.updateActiveKeyViewLoop() }
        )
    }

    /// Switches tabs in place without opening a closed window or reloading while hidden.
    func selectTab(_ tab: Tab) {
        let visible = window.map(isWindowVisible) == true
        applyTabSelection(tab, triggerReload: visible, finalize: true)
    }

    private func applyTabSelection(_ tab: Tab,
                                   triggerReload: Bool,
                                   finalize: Bool,
                                   prepareSettings: Bool = true) {
        if tab != selectedTab {
            if spotlightOverlay != nil {
                dismissSpotlight(animated: false, restoreFocus: false)
            }
            dismissActiveSheets()
            if selectedTab == .meetings {
                meetingsSplit?.detail.hideFindBars()
            } else if selectedTab == .settings {
                settingsController?.hostedVisibilityDidChange(visible: false)
            }
        }
        selectedTab = tab
        if tabControl.selectedSegment != tab.rawValue {
            tabControl.selectedSegment = tab.rawValue
        }
        if tab == .settings, prepareSettings, triggerReload {
            settingsController?.prepareForHostedSelection()
        }
        installTabView(tab)
        switch tab {
        case .home:
            updateHomeKeyViewLoop()
            if triggerReload {
                onHomeShown?()
            }
        case .meetings:
            let split = ensureMeetingsSplit()
            window?.initialFirstResponder = split.sidebar.tableView
            if triggerReload {
                split.reload()
            }
        case .ask:
            let ask = ensureAskController()
            window?.initialFirstResponder = ask.view.questionField
            if triggerReload {
                ask.refreshKnowledgeBases()
                ask.focus()
            }
        case .settings:
            if let settingsController {
                if settingsController.isOnboardingActive {
                    window?.initialFirstResponder = settingsController.onboardingView?.controls.first
                } else {
                    window?.initialFirstResponder = settingsController.sidebar.tableView
                    if !(prepareSettings && triggerReload) {
                        settingsController.updateKeyViewLoop()
                    }
                    if triggerReload {
                        onSettingsShown?()
                    }
                }
            }
        }
        if finalize {
            updateWindow()
            refreshVisibility()
        }
    }

    /// Only call from a user action: the window can show meeting text during screen sharing.
    func showMeeting(_ meeting: MeetingFolder, pane: MeetingViewerPane = .transcript) {
        dismissActiveSheets()
        applyTabSelection(.meetings, triggerReload: false, finalize: false)
        meetingsSplit?.show(meeting, pane: pane)
        updateWindow()
        bringToFront()
        if pane == .notes { meetingsSplit?.detail.focusNotes() }
        refreshVisibility()
    }

    /// Opens Meetings on the newest meeting if none is shown. Call only from a user action.
    func showMeetingsLibrary() {
        show(.meetings)
    }

    /// Updates Ask folder/KB state and reloads Meetings only when already visible on Meetings. Never opens the window or switches tabs.
    func refreshMeetings() {
        askController?.meetingsFolderChanged(to: services.meetingsFolder())
        askController?.refreshKnowledgeBases()
        guard let window, isWindowVisible(window), selectedTab == .meetings else { return }
        meetingsSplit?.reload()
    }

    func renderHome(_ snapshot: HomeSnapshot) {
        homeView.render(snapshot)
    }

    func presentPrepSheet(_ controller: MeetingPrepSheetController) {
        guard let parent = window,
              spotlightOverlay == nil,
              !hasActiveSheet,
              let sheetWindow = controller.window else { return }
        prepSheet = controller
        controller.applyDisplayOptions(displayOptions)
        presentSheet(parent, sheetWindow)
        controller.focusInitialResponder()
    }

    func endPrepSheet(_ sheetWindow: NSWindow) {
        window?.endSheet(sheetWindow)
        if prepSheet?.window === sheetWindow {
            prepSheet = nil
        }
    }

    private func dismissActiveSheets() {
        if let prepSheet {
            prepSheet.dismiss()
            if self.prepSheet === prepSheet {
                if let sheetWindow = prepSheet.window {
                    window?.endSheet(sheetWindow)
                }
                self.prepSheet = nil
            }
        }
        if let filingSheet {
            filingSheet.cancelTasks()
            if let sheetWindow = filingSheet.window {
                window?.endSheet(sheetWindow)
            }
            self.filingSheet = nil
        }
        settingsController?.dismissActiveSheets()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        windowBackground.apply(options)
        topBar.applyDisplayOptions(options)
        homeViewStorage?.applyDisplayOptions(options)
        prepSheet?.applyDisplayOptions(options)
        meetingsSplit?.applyDisplayOptions(options)
        askController?.view.applyDisplayOptions(options)
        settingsController?.applyDisplayOptions(options)
        spotlightPresenter.applyDisplayOptions(options)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard !isPresenting else { return }
        refreshVisibility()
        switch selectedTab {
        case .home:
            onHomeBecameKey?()
        case .meetings:
            // Another app can change the files while the window is in the background.
            meetingsSplit?.reload()
        case .ask:
            askController?.refreshKnowledgeBases()
        case .settings:
            settingsController?.hostedDidBecomeKey()
        }
    }

    func windowDidMiniaturize(_ notification: Notification) { refreshVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { refreshVisibility() }
    func windowWillEnterFullScreen(_ notification: Notification) { topBar.setFullScreen(true) }
    func windowDidExitFullScreen(_ notification: Notification) { topBar.setFullScreen(false) }

    func windowWillClose(_ notification: Notification) {
        dismissSpotlight(animated: false, restoreFocus: false)
        dismissActiveSheets()
        meetingsSplit?.leave()
        askController?.reset()
        settingsController?.hostedVisibilityDidChange(visible: false)
        refreshVisibility(windowOpen: false)
        updateWindow()
        if let window { activation.close(window) }
    }

    private func bringToFront() {
        guard let window else { return }
        // The frame stays in memory while Mysli runs. A frame autosave would write a preference.
        if !wasShown {
            window.center()
            wasShown = true
        }
        activation.open(window)
        isPresenting = true
        defer { isPresenting = false }
        present(window)
    }

    private func refreshVisibility(windowOpen: Bool = true) {
        let onScreen = windowOpen && window.map(isWindowVisible) == true
        let nextHomeVisible = selectedTab == .home && onScreen
        if nextHomeVisible != homeVisible {
            homeVisible = nextHomeVisible
            onHomeVisibilityChanged?(nextHomeVisible)
        }
        let nextSettingsVisible = selectedTab == .settings && onScreen
        if nextSettingsVisible != settingsVisible {
            settingsVisible = nextSettingsVisible
            settingsController?.hostedVisibilityDidChange(visible: nextSettingsVisible)
        }
    }

    private func installTabView(_ tab: Tab) {
        let target: NSView?
        switch tab {
        case .home:
            target = ensureHomeContainer()
        case .meetings:
            target = ensureMeetingsSplit().view
        case .ask:
            target = ensureAskContainer()
        case .settings:
            if let settingsController {
                if settingsController.embeddedViewController.parent !== root {
                    root.addChild(settingsController.embeddedViewController)
                }
                target = settingsController.embeddedViewController.view
            } else {
                target = nil
            }
        }
        for subview in contentHost.subviews where subview !== target {
            subview.isHidden = true
            subview.removeFromSuperview()
        }
        guard let target else { return }
        target.isHidden = false
        let hostBounds = currentContentHostBounds()
        if target.superview !== contentHost {
            target.frame = hostBounds
            SettingsLayout.fill(target, in: contentHost)
            if tab == .meetings, !didPositionMeetingsSidebar, let split = meetingsSplit {
                let available = split.splitView.bounds.width
                if available > 0 {
                    didPositionMeetingsSidebar = true
                    let targetWidth = min(Self.initialSidebarWidth, max(180, available - 360))
                    split.splitView.setPosition(targetWidth, ofDividerAt: 0)
                }
            }
        }
        if tab == .settings,
           !didPositionSettingsSidebar,
           let settingsController,
           !settingsController.isOnboardingActive {
            let splitView = settingsController.settingsSplitView
            if splitView.bounds.width <= 0 {
                splitView.frame = NSRect(origin: .zero, size: hostBounds.size)
            }
            let available = splitView.bounds.width
            if available > 0 {
                didPositionSettingsSidebar = true
                let targetWidth = min(Self.initialSettingsSidebarWidth, max(210, available - 360))
                splitView.setPosition(targetWidth, ofDividerAt: 0)
            }
        }
    }

    private func currentContentHostBounds() -> NSRect {
        if contentHost.bounds.width > 0 && contentHost.bounds.height > 0 {
            return contentHost.bounds
        }
        let size = rootContainer.bounds.size
        let isOnboarding = selectedTab == .settings && settingsController?.isOnboardingActive == true
        let topInset: CGFloat = isOnboarding ? 0 : WorkspaceTopBar.height
        return NSRect(x: 0, y: 0, width: size.width, height: max(0, size.height - topInset))
    }

    @discardableResult
    private func ensureHomeView() -> HomeView {
        if let homeViewStorage { return homeViewStorage }
        let view = HomeView()
        view.actions = homeActions
        view.onControlsChanged = { [weak self] in
            if self?.selectedTab == .home { self?.updateHomeKeyViewLoop() }
        }
        view.applyDisplayOptions(displayOptions)
        homeViewStorage = view
        return view
    }

    private func ensureHomeContainer() -> NSScrollView {
        if let homeScroll { return homeScroll }
        let scroll = SettingsLayout.scroll(ensureHomeView(), maxWidth: SettingsLayout.pageMaxWidth)
        scroll.automaticallyAdjustsContentInsets = false
        homeScroll = scroll
        return scroll
    }

    @discardableResult
    private func ensureMeetingsSplit() -> MeetingViewerSplitController {
        if let meetingsSplit { return meetingsSplit }
        let split = MeetingViewerSplitController(services: services, now: now)
        split.detail.onChange = { [weak self] in self?.updateWindow() }
        split.onFiledStatusChange = { [weak self] in self?.updateWindow() }
        split.detail.configureHeader(actions: MeetingDetailHeaderActions(
            onRetry: { [weak self] in self?.retryClicked() },
            onCheckWords: { [weak self] in self?.checkWordsClicked() },
            onSendToKB: { [weak self] in self?.sendToKBClicked() },
            onCopySummary: { [weak self] in self?.copySummaryClicked() },
            moreMenu: moreMenu
        ))
        split.applyDisplayOptions(displayOptions)
        root.addChild(split)
        meetingsSplit = split
        return split
    }

    @discardableResult
    private func ensureAskController() -> MeetingAskController {
        if let askController { return askController }
        let controller = MeetingAskController(
            services: services,
            style: .fullPage,
            now: now,
            onClose: {},
            onOpenMeeting: { [weak self] meeting in self?.showMeeting(meeting) }
        )
        askController = controller
        return controller
    }

    private func ensureAskContainer() -> NSScrollView {
        if let askScroll { return askScroll }
        let controller = ensureAskController()
        let page = SettingsLayout.page(
            title: "Ask",
            subtitle: "Search across your finished meeting summaries and connected Markdown knowledge bases."
        )
        page.spacing = 14
        if let subtitle = page.arrangedSubviews.last {
            page.setCustomSpacing(16, after: subtitle)
        }
        SettingsLayout.add(controller.view, to: page)
        let scroll = SettingsLayout.scroll(page, maxWidth: SettingsLayout.pageMaxWidth)
        scroll.automaticallyAdjustsContentInsets = false
        controller.view.applyDisplayOptions(displayOptions)
        askScroll = scroll
        return scroll
    }

    private func updateActiveKeyViewLoop() {
        switch selectedTab {
        case .home:
            updateHomeKeyViewLoop()
        case .settings:
            settingsController?.updateKeyViewLoop()
        case .meetings, .ask:
            break
        }
    }

    private func updateHomeKeyViewLoop() {
        if let overlay = spotlightOverlay {
            let controls = overlay.controls
            window?.initialFirstResponder = overlay.primaryButton
            for (control, next) in zip(controls, controls.dropFirst() + controls.prefix(1)) {
                control.nextKeyView = next
            }
            return
        }
        let controls = homeView.controls
        window?.initialFirstResponder = controls.first
        guard controls.count > 1 else {
            controls.first?.nextKeyView = controls.first
            return
        }
        for (control, next) in zip(controls, controls.dropFirst() + [controls[0]]) {
            control.nextKeyView = next
        }
    }

    private func updateTopBarChrome(isOnboarding: Bool) {
        topBar.isHidden = isOnboarding
        if isOnboarding {
            contentTopToTopBar.isActive = false
            contentTopToRoot.isActive = true
        } else {
            contentTopToRoot.isActive = false
            contentTopToTopBar.isActive = true
        }
    }

    private func updateWindow() {
        guard let window else { return }
        let isOnboarding = selectedTab == .settings && settingsController?.isOnboardingActive == true
        updateTopBarChrome(isOnboarding: isOnboarding)

        let showsSidebarToggle = selectedTab == .meetings || (selectedTab == .settings && !isOnboarding)
        topBar.setSidebarToggleVisible(showsSidebarToggle)

        guard selectedTab == .meetings else {
            switch selectedTab {
            case .home:
                window.title = Bundle.main.appName
            case .ask:
                window.title = Tab.ask.title
            case .settings:
                window.title = isOnboarding ? Bundle.main.appName : Tab.settings.title
            case .meetings:
                break
            }
            window.subtitle = ""
            return
        }

        meetingSettingsItem.isEnabled = true

        let enabledKBs = services.enabledKnowledgeBases()
        guard let split = meetingsSplit, let meeting = split.detail.meeting else {
            window.title = Tab.meetings.title
            window.subtitle = ""
            sendToKBMenuItem.isHidden = enabledKBs.isEmpty
            sendToKBMenuItem.isEnabled = false
            for item in [openInDefaultAppItem, showInFinderItem, updateSummaryItem, updateSummaryAsItem, updateNotesItem] {
                item.isEnabled = false
            }
            updateSummaryAsItem.submenu?.items.forEach { $0.isEnabled = false }
            meetingsSplit?.detail.updateHeader(MeetingDetailHeaderState())
            return
        }

        let files = split.detail.files
        let title = files?.title ?? split.sidebar.title(of: meeting) ?? meeting.title
        window.title = title
        let canAct = !split.detail.isRecording && files?.folderExists == true
        let hasJob = services.hasJob(meeting)
        let isDone = canAct && files?.stage == .done
        let canSendToKB = isDone && !hasJob && !enabledKBs.isEmpty
        sendToKBMenuItem.isHidden = enabledKBs.isEmpty
        sendToKBMenuItem.isEnabled = canSendToKB
        if isDone {
            split.ensureFiledStatus(for: meeting, title: title)
        }
        let filedIn = isDone ? split.filedKnowledgeBaseNames(for: meeting) : []
        window.subtitle = Self.subtitle(of: meeting,
                                        duration: files?.transcriptDuration,
                                        filedIn: filedIn)
        let hasSummary = canAct && files?.summary.markdown != nil
        openInDefaultAppItem.isEnabled = hasSummary
        showInFinderItem.isEnabled = files?.folderExists != false
        let canUpdate = canAct && services.canUpdateSummary(meeting)
        updateSummaryItem.isEnabled = canUpdate
        updateSummaryAsItem.isEnabled = canUpdate
        updateSummaryAsItem.submenu?.items.forEach { $0.isEnabled = canUpdate }
        updateNotesItem.isEnabled = isDone && !hasJob
        let canRetry = canAct && services.canRetry(meeting)
        let words = canAct ? services.wordsToCheck(meeting) : 0
        split.detail.updateHeader(MeetingDetailHeaderState(
            metadataText: Self.metadataText(of: meeting, duration: files?.transcriptDuration),
            filedInNames: filedIn,
            canRetry: canRetry,
            wordsToCheck: words,
            canSendToKB: canSendToKB,
            canCopySummary: hasSummary,
            hasMeeting: true
        ))
    }

    private func makeMoreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in [showInFinderItem, openInDefaultAppItem, sendToKBMenuItem, .separator(),
                     updateSummaryItem, updateSummaryAsItem, updateNotesItem, .separator(), meetingSettingsItem] {
            menu.addItem(item)
        }
        updateNotesItem.toolTip = "Makes the transcript and the summary again with the known words. It replaces changes that you made to the transcript by hand."
        return menu
    }

    private func makeMenuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func makeUpdateSummaryAsItem() -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for style in SummaryStyle.allCases {
            let item = makeMenuItem(style.title, #selector(updateSummaryWithStyleClicked(_:)))
            item.representedObject = style
            submenu.addItem(item)
        }
        let item = NSMenuItem(title: "Update Summary As", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func tabSegmentChanged(_ sender: NSSegmentedControl) {
        guard let tab = Tab(rawValue: sender.selectedSegment), tab != selectedTab else { return }
        selectTab(tab)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        switch selectedTab {
        case .meetings:
            meetingsSplit?.toggleSidebar(sender)
        case .settings:
            guard settingsController?.isOnboardingActive != true else { return }
            settingsController?.toggleSidebar(sender)
        case .home, .ask:
            break
        }
    }

    @objc private func retryClicked() {
        if let meeting = detail?.meeting { services.retry(meeting) }
    }

    @objc private func copySummaryClicked() {
        if let text = detail?.files?.summary.markdown { services.copy(text) }
    }

    @objc private func sendToKBClicked() {
        _ = openFilingSheet()
    }

    override func cancelOperation(_ sender: Any?) {
        if spotlightPresenter.handleCancel() { return }
        if selectedTab == .settings, settingsController?.handleHostedCancel(sender) == true { return }
        super.cancelOperation(sender)
    }

    @discardableResult
    func openFilingSheet() -> KnowledgeBaseFilingSheetController? {
        guard selectedTab == .meetings,
              spotlightOverlay == nil,
              let window,
              !hasActiveSheet,
              let split = meetingsSplit,
              let meeting = split.detail.meeting,
              !split.detail.isRecording,
              split.detail.files?.folderExists == true,
              split.detail.files?.stage == .done,
              !services.hasJob(meeting) else {
            return nil
        }
        let enabled = services.enabledKnowledgeBases()
        guard !enabled.isEmpty else { return nil }
        let title = split.detail.files?.title ?? split.sidebar.title(of: meeting) ?? meeting.title
        let controller = KnowledgeBaseFilingSheetController(
            meeting: meeting,
            meetingTitle: title,
            profiles: enabled,
            defaultProfile: services.defaultKnowledgeBase(),
            filer: services.knowledgeBaseFiler,
            callbacks: .init(
                summaryEngines: services.summaryEngines,
                summaryTool: services.summaryTool,
                knownWords: services.knownWords,
                addKnownWord: services.addKnownWord,
                makeStore: services.knowledgeBaseStore,
                checkWords: services.checkWords,
                openURL: services.openURL,
                showInFinder: services.showInFinder,
                copy: services.copy,
                onSaved: { [weak self] profile, _ in
                    self?.meetingsSplit?.markFiled(meeting: meeting, in: profile)
                },
                onDismiss: { [weak self, weak window] sheet in
                    window?.endSheet(sheet)
                    self?.filingSheet = nil
                }
            )
        )
        filingSheet = controller
        if let sheet = controller.window {
            presentSheet(window, sheet)
            controller.focusInitialResponder()
        }
        return controller
    }

    @objc private func checkWordsClicked() {
        if let meeting = detail?.meeting { services.checkWords(meeting) }
    }

    @objc private func showInFinderClicked() {
        if let meeting = detail?.meeting { services.showInFinder(meeting.url) }
    }

    @objc private func openInDefaultAppClicked() {
        if let meeting = detail?.meeting { services.openURL(meeting.url(for: .summary)) }
    }

    @objc private func updateSummaryClicked() {
        if let meeting = detail?.meeting { services.updateSummary(meeting, nil) }
    }

    @objc private func updateSummaryWithStyleClicked(_ sender: NSMenuItem) {
        guard let meeting = detail?.meeting, let style = sender.representedObject as? SummaryStyle else { return }
        services.updateSummary(meeting, style)
    }

    @objc private func updateNotesClicked() {
        if let meeting = detail?.meeting { services.updateNotes(meeting) }
    }

    @objc private func meetingSettingsClicked() {
        if let onOpenSettings {
            onOpenSettings(.meetings)
        } else {
            settingsController?.show(.meetings)
        }
    }

    @objc func showFind(_ sender: Any?) {
        guard spotlightOverlay == nil else { return }
        switch selectedTab {
        case .meetings:
            detail?.showFind()
        case .settings:
            guard settingsController?.isOnboardingActive != true else { return }
            settingsController?.showFind(sender)
        case .home, .ask:
            break
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(WindowFinding.showFind(_:)) {
            guard spotlightOverlay == nil else { return false }
            switch selectedTab {
            case .meetings:
                return detail?.canShowFind == true
            case .settings:
                return settingsController != nil && settingsController?.isOnboardingActive != true
            case .home, .ask:
                return false
            }
        }
        return true
    }

    /// "Tue 8 Dec 2026, 10:30 · 42 min": the start from the folder name and the transcript's duration.
    static func metadataText(of meeting: MeetingFolder, duration: String?) -> String {
        var parts: [String] = []
        if let start = meeting.start(calendar: .current) {
            parts.append(start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year().hour().minute()))
        }
        if let seconds = duration.flatMap(TranscriptPage.seconds(from:)) {
            let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
            parts.append(Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated)))
        }
        return parts.joined(separator: " · ")
    }

    /// "Tue 8 Dec 2026, 10:30 · 42 min · Filed in Team Docs": the start from the folder name,
    /// the transcript's duration, and any enabled knowledge bases that already contain this meeting.
    static func subtitle(of meeting: MeetingFolder, duration: String?, filedIn: [String] = []) -> String {
        var parts: [String] = []
        let metadata = metadataText(of: meeting, duration: duration)
        if !metadata.isEmpty {
            parts.append(metadata)
        }
        if !filedIn.isEmpty {
            parts.append("Filed in \(filedIn.joined(separator: ", "))")
        }
        return parts.joined(separator: " · ")
    }
}

private final class WorkspaceWindow: NSWindow {
    @objc func toggleSidebar(_ sender: Any?) {
        (windowController as? WorkspaceWindowController)?.toggleSidebar(sender)
    }
}

private extension MeetingViewerFiles {
    var transcriptDuration: String? {
        guard case .page(let page, _) = transcript else { return nil }
        return page.duration
    }
}

#if DEBUG
extension WorkspaceWindowController {
    func makePreview(retaining retained: AnyObject? = nil, tab: Tab = .home) -> NSViewController {
        let size = rootContainer.frame.size
        window?.contentViewController = nil
        let host = AppKitPreview.host(NSView(), size: size, retaining: [self, retained as Any] as NSArray)
        host.addChild(root)
        SettingsLayout.fill(rootContainer, in: host.view)
        applyTabSelection(tab, triggerReload: false, finalize: true)
        return host
    }
}
#endif
