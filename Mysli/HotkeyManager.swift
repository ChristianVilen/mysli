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

@MainActor
final class HotkeyManager {
    private let registrar: CarbonHotkeyRegistrar
    private let combinations: () -> [HotkeyShortcut: KeyCombination]
    private let pollInterval: TimeInterval
    private let workspaceNotifications: NotificationCenter
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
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
         pollInterval: TimeInterval = 5,
         workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.registrar = registrar
        self.combinations = combinations
        self.pollInterval = pollInterval
        self.workspaceNotifications = workspaceNotifications
    }

    isolated deinit {
        timer?.invalidate()
        for observer in observers { workspaceNotifications.removeObserver(observer) }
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
        setIssues(registrar.reconcile(desired: desired))
        onDictationAvailabilityChange?()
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
