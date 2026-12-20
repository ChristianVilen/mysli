import AppKit

/// Hosts Home, Meetings, and Ask in one toolbar window; Settings opens in its own window.
@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation, WindowFinding, NSMenuItemValidation {
    enum Tab: Int, CaseIterable {
        case home
        case meetings
        case ask

        var title: String {
            switch self {
            case .home: "Home"
            case .meetings: "Meetings"
            case .ask: "Ask"
            }
        }

        var symbolName: String {
            switch self {
            case .home: "house"
            case .meetings: "waveform"
            case .ask: "sparkles"
            }
        }
    }

    private static let tabsID = NSToolbarItem.Identifier("workspaceTabs")
    private static let retryID = NSToolbarItem.Identifier("retry")
    private static let copySummaryID = NSToolbarItem.Identifier("copySummary")
    private static let sendToKBID = NSToolbarItem.Identifier("sendToKnowledgeBase")
    private static let checkWordsID = NSToolbarItem.Identifier("checkWords")
    private static let moreID = NSToolbarItem.Identifier("more")
    private static let settingsID = NSToolbarItem.Identifier("settings")

    let homeView = HomeView()
    private(set) var selectedTab: Tab = .home
    /// Built lazily on user action so opening Home never reads the meetings folder.
    private(set) var meetingsSplit: MeetingViewerSplitController?
    var detail: MeetingViewerDetailController? { meetingsSplit?.detail }
    private(set) var askController: MeetingAskController?
    var askView: MeetingAskView? { askController?.view }
    private(set) var prepSheet: MeetingPrepSheetController?
    private(set) var filingSheet: KnowledgeBaseFilingSheetController?

    var homeActions = HomeActions() {
        didSet { homeView.actions = homeActions }
    }
    var onHomeShown: (() -> Void)?
    var onHomeVisibilityChanged: ((Bool) -> Void)?
    var onHomeBecameKey: (() -> Void)?
    var onOpenSettings: ((SettingsPage) -> Void)?

    private let services: MeetingViewerServices
    private let now: () -> Date
    private let activation: OrdinaryWindowActivation
    private let present: @MainActor (NSWindow) -> Void
    private let presentSheet: @MainActor (NSWindow, NSWindow) -> Void
    private let isWindowVisible: (NSWindow) -> Bool
    private let root = NSViewController()
    private let homeBackground = SettingsBackground()
    private var askBackground: SettingsBackground?
    private var displayOptions = SettingsDisplayOptions.current
    private var displayObserver: NSObjectProtocol?
    private var visibilityObservers: [NSObjectProtocol] = []
    private var homeVisible = false
    private var wasShown = false
    private var isPresenting = false

    private(set) lazy var tabControl: NSSegmentedControl = makeTabControl()
    private lazy var tabsItem: NSToolbarItem = {
        let item = NSToolbarItem(itemIdentifier: Self.tabsID)
        item.view = tabControl
        item.label = "Sections"
        return item
    }()
    private(set) lazy var retryItem = makeButton(Self.retryID, label: "Retry", symbol: "arrow.clockwise", toolTip: "Retry",
                                                 action: #selector(retryClicked))
    private(set) lazy var copySummaryItem = makeButton(Self.copySummaryID, label: "Copy Summary", symbol: "doc.on.doc",
                                                       toolTip: "Copy the text of summary.md",
                                                       action: #selector(copySummaryClicked))
    private(set) lazy var sendToKBItem = makeButton(Self.sendToKBID, label: "Send to Knowledge Base", symbol: "tray.and.arrow.up",
                                                    toolTip: "Send to Knowledge Base…",
                                                    action: #selector(sendToKBClicked))
    private(set) lazy var checkWordsItem = makeButton(Self.checkWordsID, label: "Check Words", symbol: "text.magnifyingglass",
                                                      toolTip: "Check Words", action: #selector(checkWordsClicked))
    private lazy var showInFinderItem = makeMenuItem("Show in Finder", #selector(showInFinderClicked))
    private lazy var openInDefaultAppItem = makeMenuItem("Open in Default App", #selector(openInDefaultAppClicked))
    private(set) lazy var sendToKBMenuItem = makeMenuItem("Send to Knowledge Base…", #selector(sendToKBClicked))
    private lazy var updateSummaryItem = makeMenuItem("Update Summary", #selector(updateSummaryClicked))
    private lazy var updateSummaryAsItem = makeUpdateSummaryAsItem()
    private lazy var updateNotesItem = makeMenuItem("Update Notes", #selector(updateNotesClicked))
    private lazy var meetingSettingsItem = makeMenuItem("Meeting Settings…", #selector(meetingSettingsClicked))
    private(set) lazy var moreItem = makeMoreItem()
    private(set) lazy var settingsItem = makeButton(Self.settingsID, label: "Settings", symbol: "gearshape",
                                                    toolTip: "Open Settings (⌘,)", action: #selector(settingsClicked))

    var toggleSidebarItem: NSToolbarItem? {
        window?.toolbar?.items.first { $0.itemIdentifier == .toggleSidebar }
    }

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
        window.title = Bundle.main.appName
        window.titleVisibility = .hidden
        super.init(window: window)

        root.view = NSView(frame: window.contentLayoutRect)
        window.contentViewController = root
        window.setContentSize(NSSize(width: 1060, height: 700))
        window.contentMinSize = NSSize(width: 760, height: 480)

        let homeScroll = SettingsLayout.scroll(homeView, maxWidth: SettingsLayout.pageMaxWidth)
        SettingsLayout.fill(homeScroll, in: homeBackground)
        homeView.onControlsChanged = { [weak self] in
            if self?.selectedTab == .home { self?.updateHomeKeyViewLoop() }
        }

        let toolbar = NSToolbar(identifier: "MysliWorkspace")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [Self.tabsID]
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.delegate = self

        installTabView(.home)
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

    static func presentWindow(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func show(_ tab: Tab = .home) {
        applyTabSelection(tab, triggerReload: true, finalize: false)
        updateWindow()
        bringToFront()
        if tab == .ask {
            askController?.focus()
        }
        refreshVisibility()
    }

    /// Switches tabs in place without opening a closed window or reloading while hidden.
    func selectTab(_ tab: Tab) {
        let visible = window.map(isWindowVisible) == true
        applyTabSelection(tab, triggerReload: visible, finalize: true)
    }

    private func applyTabSelection(_ tab: Tab, triggerReload: Bool, finalize: Bool) {
        if tab != selectedTab {
            dismissActiveSheets()
            if selectedTab == .meetings {
                meetingsSplit?.detail.hideFindBars()
            }
        }
        selectedTab = tab
        if tabControl.selectedSegment != tab.rawValue {
            tabControl.selectedSegment = tab.rawValue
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
              parent.attachedSheet == nil,
              prepSheet == nil,
              filingSheet == nil,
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
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        homeBackground.apply(options)
        homeView.applyDisplayOptions(options)
        prepSheet?.applyDisplayOptions(options)
        askBackground?.apply(options)
        askController?.view.applyDisplayOptions(options)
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
        }
    }

    func windowDidMiniaturize(_ notification: Notification) { refreshVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { refreshVisibility() }

    func windowWillClose(_ notification: Notification) {
        dismissActiveSheets()
        meetingsSplit?.leave()
        askController?.reset()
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
        guard nextHomeVisible != homeVisible else { return }
        homeVisible = nextHomeVisible
        onHomeVisibilityChanged?(nextHomeVisible)
    }

    private func installTabView(_ tab: Tab) {
        let target: NSView
        switch tab {
        case .home:
            target = homeBackground
        case .meetings:
            target = ensureMeetingsSplit().view
        case .ask:
            target = ensureAskContainer()
        }
        for subview in root.view.subviews where subview !== target {
            subview.isHidden = true
            subview.removeFromSuperview()
        }
        target.isHidden = false
        if target.superview !== root.view {
            SettingsLayout.fill(target, in: root.view)
        }
    }

    @discardableResult
    private func ensureMeetingsSplit() -> MeetingViewerSplitController {
        if let meetingsSplit { return meetingsSplit }
        let split = MeetingViewerSplitController(services: services, now: now)
        split.detail.onChange = { [weak self] in self?.updateWindow() }
        split.onFiledStatusChange = { [weak self] in self?.updateWindow() }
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

    private func ensureAskContainer() -> SettingsBackground {
        if let askBackground { return askBackground }
        let controller = ensureAskController()
        let background = SettingsBackground()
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
        SettingsLayout.fill(scroll, in: background)
        background.apply(displayOptions)
        controller.view.applyDisplayOptions(displayOptions)
        askBackground = background
        return background
    }

    private func updateHomeKeyViewLoop() {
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

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .flexibleSpace, Self.tabsID, .flexibleSpace,
         Self.retryID, Self.copySummaryID, Self.sendToKBID, Self.checkWordsID, Self.moreID, Self.settingsID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.tabsID: return tabsItem
        case Self.retryID: return retryItem
        case Self.copySummaryID: return copySummaryItem
        case Self.sendToKBID: return sendToKBItem
        case Self.checkWordsID: return checkWordsItem
        case Self.moreID: return moreItem
        case Self.settingsID: return settingsItem
        default: return nil
        }
    }

    private func updateWindow() {
        guard let window else { return }
        let isMeetings = selectedTab == .meetings
        toggleSidebarItem?.isHidden = !isMeetings
        toggleSidebarItem?.isEnabled = isMeetings
        settingsItem.isHidden = false

        guard isMeetings else {
            window.title = selectedTab == .home ? Bundle.main.appName : Tab.ask.title
            window.subtitle = ""
            for item in [retryItem, copySummaryItem, sendToKBItem, checkWordsItem, moreItem] {
                item.isHidden = true
            }
            return
        }

        copySummaryItem.isHidden = false
        moreItem.isHidden = false
        meetingSettingsItem.isEnabled = true

        let enabledKBs = services.enabledKnowledgeBases()
        guard let split = meetingsSplit, let meeting = split.detail.meeting else {
            window.title = Tab.meetings.title
            window.subtitle = ""
            copySummaryItem.isEnabled = false
            sendToKBItem.isHidden = true
            sendToKBItem.isEnabled = false
            sendToKBMenuItem.isHidden = enabledKBs.isEmpty
            sendToKBMenuItem.isEnabled = false
            for item in [openInDefaultAppItem, showInFinderItem, updateSummaryItem, updateSummaryAsItem, updateNotesItem] {
                item.isEnabled = false
            }
            updateSummaryAsItem.submenu?.items.forEach { $0.isEnabled = false }
            checkWordsItem.isHidden = true
            retryItem.isHidden = true
            return
        }

        let files = split.detail.files
        let title = files?.title ?? split.sidebar.title(of: meeting) ?? meeting.title
        window.title = title
        let canAct = !split.detail.isRecording && files?.folderExists == true
        let hasJob = services.hasJob(meeting)
        let isDone = canAct && files?.stage == .done
        let canSendToKB = isDone && !hasJob && !enabledKBs.isEmpty
        sendToKBItem.isHidden = !canSendToKB
        sendToKBItem.isEnabled = canSendToKB
        sendToKBMenuItem.isHidden = enabledKBs.isEmpty
        sendToKBMenuItem.isEnabled = canSendToKB
        if isDone {
            split.ensureFiledStatus(for: meeting, title: title)
        }
        window.subtitle = Self.subtitle(of: meeting,
                                        duration: files?.transcriptDuration,
                                        filedIn: isDone ? split.filedKnowledgeBaseNames(for: meeting) : [])
        let hasSummary = canAct && files?.summary.markdown != nil
        copySummaryItem.isEnabled = hasSummary
        openInDefaultAppItem.isEnabled = hasSummary
        showInFinderItem.isEnabled = files?.folderExists != false
        let canUpdate = canAct && services.canUpdateSummary(meeting)
        updateSummaryItem.isEnabled = canUpdate
        updateSummaryAsItem.isEnabled = canUpdate
        updateSummaryAsItem.submenu?.items.forEach { $0.isEnabled = canUpdate }
        updateNotesItem.isEnabled = isDone && !hasJob
        retryItem.isHidden = !(canAct && services.canRetry(meeting))
        let words = canAct ? services.wordsToCheck(meeting) : 0
        checkWordsItem.isHidden = words == 0
        checkWordsItem.label = "Check Words (\(words))"
        checkWordsItem.toolTip = checkWordsItem.label
        checkWordsItem.badge = words == 0 ? nil : .count(words)
    }

    private func makeTabControl() -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.segmentCount = Tab.allCases.count
        control.trackingMode = .selectOne
        control.segmentStyle = .automatic
        control.target = self
        control.action = #selector(tabSegmentChanged(_:))
        control.setAccessibilityLabel("Workspace sections")
        for tab in Tab.allCases {
            control.setLabel(tab.title, forSegment: tab.rawValue)
            if let image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title) {
                control.setImage(image, forSegment: tab.rawValue)
                control.setImageScaling(.scaleProportionallyDown, forSegment: tab.rawValue)
            }
        }
        control.selectedSegment = Tab.home.rawValue
        return control
    }

    private func makeButton(_ identifier: NSToolbarItem.Identifier, label: String, symbol: String, toolTip: String,
                            action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.toolTip = toolTip
        item.isBordered = true
        item.autovalidates = false
        item.target = self
        item.action = action
        return item
    }

    private func makeMoreItem() -> NSMenuToolbarItem {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in [showInFinderItem, openInDefaultAppItem, sendToKBMenuItem, .separator(),
                     updateSummaryItem, updateSummaryAsItem, updateNotesItem, .separator(), meetingSettingsItem] {
            menu.addItem(item)
        }
        updateNotesItem.toolTip = "Makes the transcript and the summary again with the known words. It replaces changes that you made to the transcript by hand."
        let item = NSMenuToolbarItem(itemIdentifier: Self.moreID)
        item.menu = menu
        item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")
        item.label = "More"
        item.toolTip = "More"
        item.showsIndicator = false
        return item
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
        guard selectedTab == .meetings else { return }
        meetingsSplit?.toggleSidebar(sender)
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

    @discardableResult
    func openFilingSheet() -> KnowledgeBaseFilingSheetController? {
        guard selectedTab == .meetings,
              let window,
              window.attachedSheet == nil,
              prepSheet == nil,
              filingSheet == nil,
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
        onOpenSettings?(.meetings)
    }

    @objc private func settingsClicked() {
        onOpenSettings?(.general)
    }

    @objc func showFind(_ sender: Any?) {
        guard selectedTab == .meetings else { return }
        detail?.showFind()
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == .toggleSidebar {
            return selectedTab == .meetings
        }
        return item.isEnabled
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(WindowFinding.showFind(_:)) {
            return selectedTab == .meetings && detail?.canShowFind == true
        }
        return true
    }

    /// "Tue 8 Dec 2026, 10:30 · 42 min · Filed in Team Docs": the start from the folder name,
    /// the transcript's duration, and any enabled knowledge bases that already contain this meeting.
    static func subtitle(of meeting: MeetingFolder, duration: String?, filedIn: [String] = []) -> String {
        var parts: [String] = []
        if let start = meeting.start(calendar: .current) {
            parts.append(start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year().hour().minute()))
        }
        if let seconds = duration.flatMap(TranscriptPage.seconds(from:)) {
            let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
            parts.append(Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated)))
        }
        if !filedIn.isEmpty {
            parts.append("Filed in \(filedIn.joined(separator: ", "))")
        }
        return parts.joined(separator: " · ")
    }
}

private final class WorkspaceWindow: NSWindow, NSToolbarItemValidation {
    @objc func toggleSidebar(_ sender: Any?) {
        (windowController as? WorkspaceWindowController)?.toggleSidebar(sender)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        (windowController as? WorkspaceWindowController)?.validateToolbarItem(item) ?? item.isEnabled
    }
}

private extension MeetingViewerFiles {
    var transcriptDuration: String? {
        guard case .page(let page, _) = transcript else { return nil }
        return page.duration
    }
}
