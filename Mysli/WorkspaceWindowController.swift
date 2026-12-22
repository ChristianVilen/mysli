import AppKit

/// Hosts Home, Meetings, Ask, and Settings (plus Onboarding) in one unified window.
@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate, WindowFinding, NSMenuItemValidation, SettingsWindowHosting {
    static let defaultContentSize = NSSize(width: 1200, height: 780)
    static let primarySidebarWidth: CGFloat = 216
    static let primarySidebarMinWidth: CGFloat = 200
    static let primarySidebarMaxWidth: CGFloat = 260
    private static let initialSidebarWidth: CGFloat = 232

    var homeView: HomeView { ensureHomeView() }
    private(set) var selectedTab: WorkspaceTab = .home
    private(set) var previousWorkspaceTab: WorkspaceTab = .home
    var isAppSidebarCollapsed: Bool { workspaceSidebarItem.isCollapsed }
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
    var onMeetingFiled: ((MeetingFolder, KnowledgeBaseProfile) -> Void)?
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
    private let showTrashQuestion: MeetingTrashAlert.Ask
    private let presentProblem: MeetingViewerSplitController.ProblemPresenter
    private let isWindowVisible: (NSWindow) -> Bool
    private let root = NSViewController()
    private let rootContainer = SpotlightHostContainerView()
    private let windowBackground = SettingsBackground()
    private let workspaceSplit = NSSplitViewController()
    private let detailHostController = NSViewController()
    private let detailHost = NSView()
    private let contentHost = NSView()
    private var workspaceSidebarItem: NSSplitViewItem!
    private lazy var spotlightPresenter = FeatureSpotlightPresenter(container: rootContainer)
    private var homeViewStorage: HomeView?
    private var homeScroll: NSScrollView?
    private var displayOptions = SettingsDisplayOptions.current
    private var displayObserver: NSObjectProtocol?
    private var visibilityObservers: [NSObjectProtocol] = []
    private var homeVisible = false
    private var settingsVisible = false
    private var wasShown = false
    private var isPresenting = false
    private var isAskingToMoveToTrash = false
    private var didPositionWorkspaceSidebar = false
    private var didPositionMeetingsSidebar = false
    private var didPositionSettingsSidebar = false
    private var syncedPrimarySidebarWidth: CGFloat = WorkspaceWindowController.primarySidebarWidth

    let sidebarController = WorkspaceSidebarController()
    private(set) lazy var workspaceToolbar: NSToolbar = {
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("MysliWorkspaceToolbar"))
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        toolbar.showsBaselineSeparator = false
        return toolbar
    }()

    private lazy var showInFinderItem = makeMenuItem("Show in Finder", #selector(showInFinderClicked))
    private lazy var openInDefaultAppItem = makeMenuItem("Open in Default App", #selector(openInDefaultAppClicked))
    private(set) lazy var sendToKBMenuItem = makeMenuItem("Send to Knowledge Base…", #selector(sendToKBClicked))
    private lazy var updateSummaryItem = makeMenuItem("Update Summary", #selector(updateSummaryClicked))
    private lazy var updateSummaryAsItem = makeUpdateSummaryAsItem()
    private lazy var updateNotesItem = makeMenuItem("Update Notes", #selector(updateNotesClicked))
    private lazy var meetingSettingsItem = makeMenuItem("Meeting Settings…", #selector(meetingSettingsClicked))
    private(set) lazy var moveToTrashItem = makeMenuItem(MeetingTrashAlert.menuItemTitle, #selector(moveToTrashClicked))
    private(set) lazy var moreMenu = makeMoreMenu()

    init(services: MeetingViewerServices,
         now: @escaping () -> Date = Date.init,
         activation: OrdinaryWindowActivation = .shared,
         present: @escaping @MainActor (NSWindow) -> Void = WorkspaceWindowController.presentWindow,
         presentSheet: @escaping @MainActor (NSWindow, NSWindow) -> Void = { $0.beginSheet($1) },
         showTrashQuestion: @escaping MeetingTrashAlert.Ask = MeetingTrashAlert.show,
         presentProblem: @escaping MeetingViewerSplitController.ProblemPresenter = MeetingViewerSplitController.presentAlert,
         isWindowVisible: @escaping (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized && !NSApp.isHidden }) {
        self.services = services
        self.now = now
        self.activation = activation
        self.present = present
        self.presentSheet = presentSheet
        self.showTrashQuestion = showTrashQuestion
        self.presentProblem = presentProblem
        self.isWindowVisible = isWindowVisible

        let window = WorkspaceWindow(contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = Bundle.main.appName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        super.init(window: window)

        rootContainer.frame = NSRect(origin: .zero, size: Self.defaultContentSize)
        root.view = rootContainer
        setupRootLayout()
        window.contentViewController = root
        window.toolbar = workspaceToolbar
        window.contentMinSize = NSSize(width: 640, height: 460)
        window.delegate = self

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
        SettingsLayout.fill(contentHost, in: rootContainer)

        detailHostController.view = detailHost
        sidebarController.onSelect = { [weak self] item in self?.sidebarItemSelected(item) }

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebarItem.canCollapse = true
        sidebarItem.minimumThickness = Self.primarySidebarMinWidth
        sidebarItem.maximumThickness = Self.primarySidebarMaxWidth
        sidebarItem.holdingPriority = .defaultHigh

        let detailItem = NSSplitViewItem(viewController: detailHostController)
        detailItem.minimumThickness = 360

        workspaceSidebarItem = sidebarItem

        // No autosave name: sidebar width and collapsed state stay in memory without writing preferences.
        workspaceSplit.splitView.isVertical = true
        workspaceSplit.splitView.dividerStyle = .thin
        workspaceSplit.addSplitViewItem(sidebarItem)
        workspaceSplit.addSplitViewItem(detailItem)
        root.addChild(workspaceSplit)

        contentHost.frame = rootContainer.bounds
        workspaceSplit.view.frame = contentHost.bounds
        SettingsLayout.fill(workspaceSplit.view, in: contentHost)
    }

    private func positionSidebarIfNeeded(in splitView: NSSplitView,
                                         positioned: inout Bool,
                                         initialWidth: CGFloat,
                                         minSidebar: CGFloat,
                                         minDetail: CGFloat) {
        guard !positioned else { return }
        let available = splitView.bounds.width
        guard available > 0 else { return }
        positioned = true
        let targetWidth = min(initialWidth, max(minSidebar, available - minDetail))
        splitView.setPosition(targetWidth, ofDividerAt: 0)
    }

    private func capturePrimarySidebarWidth(from splitView: NSSplitView, isCollapsed: Bool) {
        guard !isCollapsed, let sidebarPane = splitView.arrangedSubviews.first else { return }
        let width = sidebarPane.frame.width
        guard width >= Self.primarySidebarMinWidth else { return }
        syncedPrimarySidebarWidth = min(Self.primarySidebarMaxWidth, width)
    }

    private func syncPrimarySidebarWidth(in splitView: NSSplitView,
                                         isCollapsed: Bool,
                                         positioned: inout Bool) {
        guard !isCollapsed else { return }
        let available = splitView.bounds.width
        guard available > 0 else { return }
        let maxAllowed = max(Self.primarySidebarMinWidth, available - 360)
        let targetWidth = min(syncedPrimarySidebarWidth, maxAllowed)
        let currentWidth = splitView.arrangedSubviews.first?.frame.width ?? 0
        if !positioned || abs(currentWidth - targetWidth) > 0.5 {
            positioned = true
            splitView.setPosition(targetWidth, ofDividerAt: 0)
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        nil
    }

    static func presentWindow(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func attachSettings(_ controller: SettingsWindowController) {
        guard settingsController !== controller else { return }
        settingsController = controller
        controller.attachHost(self, onBack: { [weak self] in self?.leaveSettings() })
        controller.applyDisplayOptions(displayOptions)
    }

    func leaveSettings() {
        guard selectedTab == .settings, settingsController?.isOnboardingActive != true else { return }
        let target: WorkspaceTab = previousWorkspaceTab == .settings ? .home : previousWorkspaceTab
        selectTab(target)
    }

    func show(_ tab: WorkspaceTab = .home, spotlight: FeatureSpotlightTrigger = .automatic) {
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

    func presentHostedSettings(isOnboarding: Bool) {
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
    func selectTab(_ tab: WorkspaceTab) {
        let wasSettings = selectedTab == .settings
        let visible = window.map(isWindowVisible) == true
        applyTabSelection(tab, triggerReload: visible, finalize: true)
        let crossedSettingsBoundary = wasSettings != (tab == .settings)
        let droppedToWindow = window != nil && (window?.firstResponder === window || (window?.firstResponder as? NSView)?.window !== window)
        if crossedSettingsBoundary || droppedToWindow {
            restoreFirstResponder(for: tab)
        }
    }

    private func restoreFirstResponder(for tab: WorkspaceTab) {
        guard let window else { return }
        let target: NSResponder? = switch tab {
        case .home:
            homeView.controls.first ?? sidebarController.tableView
        case .meetings:
            meetingsSplit?.sidebar.tableView
        case .ask:
            askController?.view.questionField
        case .settings:
            if settingsController?.isOnboardingActive == true {
                settingsController?.onboardingView?.controls.first
            } else {
                settingsController?.sidebar.tableView
            }
        }
        if let target {
            window.makeFirstResponder(target)
        }
    }

    private func applyTabSelection(_ tab: WorkspaceTab,
                                   triggerReload: Bool,
                                   finalize: Bool,
                                   prepareSettings: Bool = true) {
        if tab != selectedTab {
            if selectedTab != .settings {
                previousWorkspaceTab = selectedTab
            }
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
        sidebarController.setSelected(tab)
        updateToolbarChrome()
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
            updateActiveKeyViewLoop()
            if triggerReload {
                split.reload()
            }
        case .ask:
            let ask = ensureAskController()
            window?.initialFirstResponder = ask.view.questionField
            updateActiveKeyViewLoop()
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
                if let question = sheetWindow.attachedSheet { sheetWindow.endSheet(question) }
                window?.endSheet(sheetWindow)
            }
            self.filingSheet = nil
        }
        if isAskingToMoveToTrash, let question = window?.attachedSheet { window?.endSheet(question) }
        settingsController?.dismissActiveSheets()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        windowBackground.apply(options)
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

    func windowWillClose(_ notification: Notification) {
        dismissSpotlight(animated: false, restoreFocus: false)
        dismissActiveSheets()
        meetingsSplit?.leave()
        askController?.cancel()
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

    private func installTabView(_ tab: WorkspaceTab) {
        let hostBounds = contentHost.bounds.width > 0 ? contentHost.bounds : rootContainer.bounds
        if tab == .settings {
            if workspaceSplit.view.superview === contentHost {
                capturePrimarySidebarWidth(
                    from: workspaceSplit.splitView,
                    isCollapsed: workspaceSidebarItem.isCollapsed
                )
            }
            let settingsView: NSView?
            if let settingsController {
                if settingsController.embeddedViewController.parent !== root {
                    root.addChild(settingsController.embeddedViewController)
                }
                settingsView = settingsController.embeddedViewController.view
            } else {
                settingsView = nil
            }
            for subview in contentHost.subviews where subview !== settingsView {
                subview.isHidden = true
                subview.removeFromSuperview()
            }
            guard let settingsView else { return }
            settingsView.isHidden = false
            if settingsView.superview !== contentHost {
                settingsView.frame = hostBounds
                SettingsLayout.fill(settingsView, in: contentHost)
            }
            if let settingsController, !settingsController.isOnboardingActive {
                let splitView = settingsController.settingsSplitView
                if splitView.bounds.width <= 0 {
                    splitView.frame = NSRect(origin: .zero, size: hostBounds.size)
                }
                syncPrimarySidebarWidth(
                    in: splitView,
                    isCollapsed: settingsController.isSidebarCollapsed,
                    positioned: &didPositionSettingsSidebar
                )
            }
            return
        }

        if let settingsController,
           !settingsController.isOnboardingActive,
           settingsController.embeddedViewController.view.superview === contentHost {
            capturePrimarySidebarWidth(
                from: settingsController.settingsSplitView,
                isCollapsed: settingsController.isSidebarCollapsed
            )
        }

        for subview in contentHost.subviews where subview !== workspaceSplit.view {
            subview.isHidden = true
            subview.removeFromSuperview()
        }
        workspaceSplit.view.isHidden = false
        if workspaceSplit.view.superview !== contentHost {
            workspaceSplit.view.frame = hostBounds
            SettingsLayout.fill(workspaceSplit.view, in: contentHost)
        }
        syncPrimarySidebarWidth(
            in: workspaceSplit.splitView,
            isCollapsed: workspaceSidebarItem.isCollapsed,
            positioned: &didPositionWorkspaceSidebar
        )

        let detailView: NSView
        switch tab {
        case .home:
            detailView = ensureHomeContainer()
        case .meetings:
            detailView = ensureMeetingsSplit().view
        case .ask:
            detailView = ensureAskContainer()
        case .settings:
            return
        }
        for subview in detailHost.subviews where subview !== detailView {
            subview.isHidden = true
            subview.removeFromSuperview()
        }
        detailView.isHidden = false
        let detailBounds = detailHost.bounds.width > 0
            ? detailHost.bounds
            : NSRect(x: 0, y: 0, width: max(360, hostBounds.width - syncedPrimarySidebarWidth), height: hostBounds.height)
        if detailView.superview !== detailHost {
            detailView.frame = detailBounds
            SettingsLayout.fill(detailView, in: detailHost)
            if tab == .meetings, let split = meetingsSplit {
                positionSidebarIfNeeded(
                    in: split.splitView,
                    positioned: &didPositionMeetingsSidebar,
                    initialWidth: Self.initialSidebarWidth,
                    minSidebar: 180,
                    minDetail: 270
                )
            }
        }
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
        homeScroll = scroll
        return scroll
    }

    @discardableResult
    private func ensureMeetingsSplit() -> MeetingViewerSplitController {
        if let meetingsSplit { return meetingsSplit }
        let split = MeetingViewerSplitController(services: services, now: now)
        split.interceptsWindowSidebarToggle = false
        split.detail.onChange = { [weak self] in self?.updateWindow() }
        split.onFiledStatusChange = { [weak self] in self?.updateWindow() }
        split.onOpenSettings = { [weak self] page in self?.openSettings(page) }
        split.sidebar.canMoveToTrash = services.canMoveToTrash
        split.sidebar.onMoveToTrash = { [weak self] in self?.askToMoveToTrash($0) }
        split.detail.onKeyViewsChanged = { [weak self] in
            if self?.selectedTab == .meetings { self?.updateActiveKeyViewLoop() }
        }
        split.detail.configureHeader(actions: MeetingDetailHeaderActions(
            onRetry: { [weak self] in self?.retryClicked() },
            onCheckWords: { [weak self] in self?.checkWordsClicked() },
            onSendToKB: { [weak self] in self?.sendToKBClicked() },
            onCopySummary: { [weak self] in self?.copySummaryClicked() },
            moreMenu: moreMenu
        ))
        split.applyDisplayOptions(displayOptions)
        detailHostController.addChild(split)
        meetingsSplit = split
        return split
    }

    @discardableResult
    private func ensureAskController() -> MeetingAskController {
        if let askController { return askController }
        let controller = MeetingAskController(
            services: services,
            now: now,
            onOpenMeeting: { [weak self] meeting in self?.showMeeting(meeting) }
        )
        controller.onOpenAISettings = { [weak self] in self?.openSettings(.ai) }
        controller.view.onKeyViewsChanged = { [weak self] in
            if self?.selectedTab == .ask { self?.updateActiveKeyViewLoop() }
        }
        askController = controller
        return controller
    }

    private func ensureAskContainer() -> NSView {
        let controller = ensureAskController()
        controller.view.applyDisplayOptions(displayOptions)
        return controller.view
    }

    private func updateActiveKeyViewLoop() {
        switch selectedTab {
        case .home:
            updateHomeKeyViewLoop()
        case .settings:
            settingsController?.updateKeyViewLoop()
        case .meetings:
            guard let meetingsSplit else { return }
            linkKeyViews(navigationKeyViews + meetingsSplit.sidebar.keyViews + meetingsSplit.detail.keyViews)
        case .ask:
            guard let askController else { return }
            linkKeyViews(navigationKeyViews + askController.view.keyViews)
        }
    }

    private var navigationKeyViews: [NSView] { [sidebarController.tableView, sidebarController.settingsButton] }

    private func linkKeyViews(_ views: [NSView]) {
        for (view, next) in zip(views, views.dropFirst() + views.prefix(1)) {
            view.nextKeyView = next
        }
    }

    private func updateHomeKeyViewLoop() {
        if let overlay = spotlightOverlay {
            window?.initialFirstResponder = overlay.primaryButton
            linkKeyViews(overlay.controls)
            return
        }
        window?.initialFirstResponder = homeView.controls.first ?? sidebarController.tableView
        linkKeyViews(navigationKeyViews + homeView.controls)
    }

    private func updateToolbarChrome() {
        guard let window else { return }
        let isOnboarding = selectedTab == .settings && settingsController?.isOnboardingActive == true
        let expected: NSToolbar? = isOnboarding ? nil : workspaceToolbar
        if window.toolbar !== expected {
            window.toolbar = expected
        }
    }

    private func updateWindow() {
        guard let window else { return }
        let isOnboarding = selectedTab == .settings && settingsController?.isOnboardingActive == true
        updateToolbarChrome()

        guard selectedTab == .meetings else {
            switch selectedTab {
            case .home:
                window.title = Bundle.main.appName
            case .ask:
                window.title = WorkspaceTab.ask.title
            case .settings:
                window.title = isOnboarding ? Bundle.main.appName : WorkspaceTab.settings.title
            case .meetings:
                break
            }
            window.subtitle = ""
            return
        }

        meetingSettingsItem.isEnabled = true

        let enabledKBs = services.enabledKnowledgeBases()
        guard let split = meetingsSplit, let meeting = split.detail.meeting else {
            window.title = WorkspaceTab.meetings.title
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
                     updateSummaryItem, updateSummaryAsItem, updateNotesItem, .separator(), meetingSettingsItem,
                     .separator(), moveToTrashItem] {
            menu.addItem(item)
        }
        menu.delegate = self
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

    private func sidebarItemSelected(_ item: WorkspaceTab) {
        guard item != selectedTab else { return }
        selectTab(item)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        switch selectedTab {
        case .home, .meetings, .ask:
            workspaceSplit.toggleSidebar(sender)
        case .settings:
            guard settingsController?.isOnboardingActive != true else { return }
            settingsController?.toggleSidebar(sender)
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

    /// Switches to the Ask tab and submits a user-entered question from Home.
    @discardableResult
    func askFromHome(_ question: String) -> Task<Void, Never>? {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        show(.ask, spotlight: .suppress)
        return ensureAskController().submit(trimmed)
    }

    @discardableResult
    func openFilingSheet() -> KnowledgeBaseFilingSheetController? {
        guard selectedTab == .meetings,
              let split = meetingsSplit,
              let meeting = split.detail.meeting,
              !split.detail.isRecording,
              split.detail.files?.folderExists == true,
              split.detail.files?.stage == .done else {
            return nil
        }
        let title = split.detail.files?.title ?? split.sidebar.title(of: meeting) ?? meeting.title
        return openFilingSheet(for: meeting, title: title)
    }

    @discardableResult
    func openFilingSheet(for meeting: MeetingFolder, title: String? = nil) -> KnowledgeBaseFilingSheetController? {
        guard (selectedTab == .meetings || selectedTab == .home),
              spotlightOverlay == nil,
              let window,
              !hasActiveSheet,
              services.recordingMeeting() != meeting,
              !services.hasJob(meeting),
              meeting.stage() == .done else {
            return nil
        }
        let enabled = services.enabledKnowledgeBases()
        guard !enabled.isEmpty else { return nil }
        let resolvedTitle = title ?? meeting.title
        let controller = KnowledgeBaseFilingSheetController(
            meeting: meeting,
            meetingTitle: resolvedTitle,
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
                    self?.onMeetingFiled?(meeting, profile)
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

    @objc private func meetingSettingsClicked() { openSettings(.meetings) }

    @objc private func moveToTrashClicked() {
        if let meeting = detail?.meeting { askToMoveToTrash(meeting) }
    }

    /// Only `moreMenu`. Its other items follow `updateWindow`, but typed notes can fail to save without a call to it.
    func menuNeedsUpdate(_ menu: NSMenu) {
        moveToTrashItem.isEnabled = detail?.meeting.map(services.canMoveToTrash) ?? false
    }

    private func askToMoveToTrash(_ meeting: MeetingFolder) {
        guard let window, let split = meetingsSplit, !hasActiveSheet else { return }
        let shownTitle = split.detail.meeting == meeting ? split.detail.files?.title : nil
        isAskingToMoveToTrash = true
        showTrashQuestion(window, shownTitle ?? split.sidebar.title(of: meeting) ?? meeting.title) { [weak self] confirmed in
            self?.isAskingToMoveToTrash = false
            if confirmed { self?.moveToTrash(meeting) }
        }
    }

    private func moveToTrash(_ meeting: MeetingFolder) {
        do {
            try services.moveToTrash(meeting)
        } catch {
            presentProblem(window, MeetingTrashError.problemTitle, error.problemDetail)
            return
        }
        meetingsSplit?.remove(meeting)
        askController?.view.removeSources(of: meeting)
    }

    private func openSettings(_ page: SettingsPage) {
        if let onOpenSettings {
            onOpenSettings(page)
        } else {
            settingsController?.show(page)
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
    func makePreview(retaining retained: AnyObject? = nil, tab: WorkspaceTab = .home) -> NSViewController {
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
