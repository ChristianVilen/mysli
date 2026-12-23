import Cocoa

enum HotkeyAction: Equatable {
    case captureArea
    case captureFullScreen
    case tile(TilingAction)
    case showClipboardHistory
    case toggleLauncher
    case toggleEmojiPicker
    case toggleMenuSearch
    case toggleFileSearch
}

/// Key presses that reach Mysli itself. This is not an event tap: it never sees the keys of other apps.
struct LocalKeyMonitorAPI {
    /// The handler returns nil to stop an event.
    var install: (@escaping (NSEvent) -> NSEvent?) -> Any? = {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: $0)
    }
    var remove: (Any) -> Void = { NSEvent.removeMonitor($0) }
}

@MainActor
final class HotkeyManager {
    private let registrar: CarbonHotkeyRegistrar
    private let combinations: () -> [HotkeyShortcut: KeyCombination]
    private let keyMonitor: LocalKeyMonitorAPI
    private let pollInterval: TimeInterval
    private let workspaceNotifications: NotificationCenter
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// The shortcuts of the menu rows that the open status menu keeps out of Carbon. macOS does not deliver a registered
    /// hotkey while the app's own NSMenu is open, but the press of an unregistered key reaches a local monitor at
    /// once (seen on macOS 27.3, 2026-12-22).
    private var menuShortcuts: [HotkeyShortcut: KeyCombination] = [:] { didSet { updateMenuKeyMonitor() } }
    private var menuKeyMonitor: Any?
    private(set) var isRunning = false
    private(set) var issues: [HotkeyRegistrationIssue] = []
    var onChange: (() -> Void)?
    /// Temporarily releases registered hotkeys while the user records a new shortcut in Settings.
    var isSuspended = false {
        didSet {
            guard isSuspended != oldValue else { return }
            if isSuspended { Log.hotkeys.notice("Shortcuts suspended while the user records a shortcut") }
            else { Log.hotkeys.notice("Shortcuts resumed") }
            refresh()
        }
    }
    var screenshotsEnabled = true { didSet { refresh() } }
    var tilingEnabled = true { didSet { refresh() } }
    var clipboardHistoryEnabled = false { didSet { refresh() } }
    var dictationEnabled = false { didSet { refresh() } }
    var dictationCancellable = false { didSet { refresh() } }
    var launcherEnabled = false { didSet { refresh() } }
    var isStatusMenuOpen = false { didSet { refresh() } }
    var onDictationAvailabilityChange: (() -> Void)?
    var onDictation: ((DictationKeyEvent) -> Void)? {
        get { registrar.onDictation }
        set { registrar.onDictation = newValue }
    }
    var onAction: ((HotkeyAction) -> Void)? {
        get { registrar.onAction }
        set { registrar.onAction = newValue }
    }

    init(registrar: CarbonHotkeyRegistrar = CarbonHotkeyRegistrar(),
         combinations: @escaping () -> [HotkeyShortcut: KeyCombination] = { HotkeyShortcut.defaultCombinations },
         keyMonitor: LocalKeyMonitorAPI = LocalKeyMonitorAPI(),
         pollInterval: TimeInterval = 5,
         workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.registrar = registrar
        self.combinations = combinations
        self.keyMonitor = keyMonitor
        self.pollInterval = pollInterval
        self.workspaceNotifications = workspaceNotifications
    }

    isolated deinit {
        timer?.invalidate()
        for observer in observers { workspaceNotifications.removeObserver(observer) }
        menuKeyMonitor.map(keyMonitor.remove)
        registrar.stop()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        refresh()
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(workspaceNotifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.renewRegistrations() }
            })
        }
    }

    func hasBinding(for shortcut: HotkeyShortcut) -> Bool {
        combinations()[shortcut] != nil
    }

    func isRegistered(_ shortcut: HotkeyShortcut) -> Bool { registrar.isRegistered(shortcut) }

    func refresh() {
        guard isRunning else { return }
        if isSuspended {
            menuShortcuts = [:]
            _ = registrar.reconcile(desired: [:])
            onDictationAvailabilityChange?()
            return
        }
        let current = combinations()
        var desired: [HotkeyShortcut: KeyCombination] = [:]
        for shortcut in HotkeyShortcut.allCases {
            let enabled: Bool = switch shortcut {
            case .dictation: dictationEnabled
            case .dictationEscape: dictationEnabled && dictationCancellable
            case .tileLeft, .tileRight, .tileTop, .tileBottom, .maximize, .center: tilingEnabled
            case .captureFullScreen, .captureArea: screenshotsEnabled
            case .openLauncher, .openEmojiPicker, .openMenuSearch, .openFileSearch: launcherEnabled
            case .clipboardHistory: clipboardHistoryEnabled
            }
            if enabled, let combination = current[shortcut] {
                desired[shortcut] = combination
            }
        }
        setIssues(reconcile(desired))
        onDictationAvailabilityChange?()
    }

    private func reconcile(_ desired: [HotkeyShortcut: KeyCombination]) -> [HotkeyRegistrationIssue] {
        menuShortcuts = isStatusMenuOpen ? menuShortcuts.filter { desired[$0.key] == $0.value } : [:]
        let issues = registrar.reconcile(desired: desired.filter { menuShortcuts[$0.key] == nil })
        guard isStatusMenuOpen else { return issues }
        // Release only a shortcut without a problem. One that macOS cannot check now could not be registered again.
        let released = desired.filter { shortcut, _ in
            shortcut.showsInStatusMenu && registrar.isRegistered(shortcut) && !issues.contains { $0.shortcut == shortcut }
        }
        guard !released.isEmpty else { return issues }
        menuShortcuts.merge(released) { $1 }
        return registrar.reconcile(desired: desired.filter { menuShortcuts[$0.key] == nil })
    }

    private func updateMenuKeyMonitor() {
        if menuShortcuts.isEmpty {
            menuKeyMonitor.map(keyMonitor.remove)
            menuKeyMonitor = nil
        } else if menuKeyMonitor == nil {
            menuKeyMonitor = keyMonitor.install { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.handleMenuKey(event) ?? false }
                return consumed ? nil : event
            }
        }
    }

    /// Returns true for every event of a released shortcut. A menu row has the same key equivalent, so an event that
    /// goes on to the menu, also the repeat of a held key, would start the action a second time.
    private func handleMenuKey(_ event: NSEvent) -> Bool {
        guard let combination = KeyCombination.from(event: event),
              let shortcut = menuShortcuts.first(where: { $0.value == combination })?.key else { return false }
        if !event.isARepeat { registrar.deliver(shortcut, pressed: true) }
        return true
    }

    /// Asks macOS now, also for shortcuts that a tool switched off does not register.
    func systemConflicts(among shortcuts: Set<HotkeyShortcut>) -> Set<HotkeyShortcut> {
        let current = combinations()
        let desired = Dictionary(uniqueKeysWithValues: shortcuts.compactMap { shortcut in
            current[shortcut].map { (shortcut, $0) }
        })
        return registrar.systemConflicts(for: desired)
    }

    func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
        for observer in observers { workspaceNotifications.removeObserver(observer) }
        observers = []
        menuShortcuts = [:]
        setIssues(registrar.stop())
        onDictationAvailabilityChange?()
    }

    private func renewRegistrations() {
        guard isRunning else { return }
        registrar.stop()
        refresh()
    }

    private func setIssues(_ newIssues: [HotkeyRegistrationIssue]) {
        guard issues != newIssues else { return }
        for issue in newIssues where !issues.contains(issue) {
            Log.hotkeys.error("Shortcut unavailable: \(issue.label, privacy: .public), \(String(describing: issue.failure), privacy: .public)")
        }
        for issue in issues where !newIssues.contains(where: { $0.shortcut == issue.shortcut }) {
            Log.hotkeys.notice("Shortcut problem cleared: \(issue.label, privacy: .public)")
        }
        issues = newIssues
        onChange?()
    }
}
