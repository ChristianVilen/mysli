import Cocoa

final class KeepAwakeController: NSObject {
    /// Selectable keep-awake durations, in chip order.
    static let presets: [(chip: String, duration: WakeDuration)] = [
        ("30m", .timed(30 * 60)),
        ("1h", .timed(60 * 60)),
        ("2h", .timed(120 * 60)),
        ("4h", .timed(240 * 60)),
        ("∞", .indefinite),
    ]

    private let wakeManager: WakeManager
    private let now: () -> Date
    private let notifier: Notifying
    private let rekku: RekkuAwakeObserving?
    private let appName: String
    private let workspaceNotificationCenter: NotificationCenter
    private var observingWake = false

    let panelView: KeepAwakePanelView
    private let headerItem: NSMenuItem
    private let turnOffItem: NSMenuItem
    private let displayAwakeItem: NSMenuItem
    private let rekkuStatusItem: NSMenuItem
    private let cancelRekkuTimerItem: NSMenuItem
    private var lastReportedActive = false

    /// Fired whenever the active/inactive state changes, so the owner can
    /// refresh anything outside this section (e.g. the status-bar icon).
    var onStateChange: (() -> Void)?
    var onDisplayAwakeChanged: ((Bool) -> Void)?

    var isActive: Bool {
        wakeManager.isActive || (rekku?.state.isActive(now: now()) ?? false)
    }

    /// Label for Mysli's own active keep-awake session, or `nil` when Mysli has no active session
    /// (including when only Rekku is keeping the Mac awake).
    var activeSessionLabel: String? {
        sessionLabel(at: now())
    }

    init(wakeManager: WakeManager = WakeManager(),
         now: @escaping () -> Date = { Date() },
         keepDisplayAwake: Bool,
         notifier: Notifying = SystemNotifier.shared,
         rekku: RekkuAwakeObserving? = nil,
         appName: String = Bundle.main.appName,
         workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        self.wakeManager = wakeManager
        self.now = now
        self.notifier = notifier
        self.rekku = rekku
        self.appName = appName
        self.workspaceNotificationCenter = workspaceNotificationCenter
        panelView = KeepAwakePanelView(presets: Self.presets)
        headerItem = .toolHeader(.keepAwake)
        turnOffItem = NSMenuItem(title: "Turn Off", action: #selector(turnOff(_:)), keyEquivalent: "")
        displayAwakeItem = NSMenuItem(title: "Keep screen on", action: #selector(toggleDisplayAwake), keyEquivalent: "")
        rekkuStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        cancelRekkuTimerItem = NSMenuItem(title: "Cancel Rekku Timer", action: #selector(cancelRekkuTimer(_:)), keyEquivalent: "")
        super.init()
        turnOffItem.target = self
        displayAwakeItem.target = self
        cancelRekkuTimerItem.target = self
        turnOffItem.isHidden = true
        rekkuStatusItem.isEnabled = false
        rekkuStatusItem.isHidden = true
        cancelRekkuTimerItem.isHidden = true
        panelView.onSelectDuration = { [weak self] duration in self?.select(duration) }
        wakeManager.keepDisplayAwake = keepDisplayAwake
        wakeManager.onStateChange = { [weak self] in self?.handleStateChange() }
        wakeManager.onExpire = { [weak self] in self?.notifyEnded() }
        rekku?.onStateChange = { [weak self] in self?.handleStateChange() }
        lastReportedActive = isActive
    }

    deinit {
        if observingWake {
            workspaceNotificationCenter.removeObserver(self, name: NSWorkspace.didWakeNotification, object: nil)
        }
    }

    func startObserving() {
        rekku?.start()
        if !observingWake {
            workspaceNotificationCenter.addObserver(
                self,
                selector: #selector(systemDidWake(_:)),
                name: NSWorkspace.didWakeNotification,
                object: nil
            )
            observingWake = true
        }
    }

    func stopObserving() {
        if observingWake {
            workspaceNotificationCenter.removeObserver(self, name: NSWorkspace.didWakeNotification, object: nil)
            observingWake = false
        }
        rekku?.stop()
    }

    /// Releases the power assertion. Call on app termination.
    func deactivate() {
        if wakeManager.isActive { Log.keepAwake.info("Keep Awake ended") }
        wakeManager.deactivate()
    }

    /// Does not ask for notification permission; `select(_:)` does.
    func activate(_ duration: WakeDuration) {
        wakeManager.activate(duration)
        guard wakeManager.isActive else { return }
        switch duration {
        case .indefinite: Log.keepAwake.info("Keep Awake started: no time limit")
        case .timed(let seconds): Log.keepAwake.info("Keep Awake started: \(Int(seconds / 60)) min")
        }
    }

    func buildMenuSection(into menu: NSMenu) {
        menu.addItem(headerItem)
        let panelItem = NSMenuItem()
        panelItem.view = panelView
        menu.addItem(panelItem)
        menu.addItem(displayAwakeItem)
        menu.addItem(turnOffItem)
        menu.addItem(rekkuStatusItem)
        menu.addItem(cancelRekkuTimerItem)

        let hint = NSMenuItem(title: "Closing the lid still sleeps your Mac", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        hint.indentationLevel = 1
        menu.addItem(hint)

        menu.addItem(.separator())

        updateMenu()
    }

    func menuWillOpen() {
        refreshExternalAndMenu()
    }

    func menuTick() {
        refreshExternalAndMenu()
    }

    @objc private func systemDidWake(_ notification: Notification) {
        _ = wakeManager.checkExpiry(rescheduleIfRemaining: true)
        refreshExternalAndMenu()
    }

    private func refreshExternalAndMenu() {
        _ = wakeManager.checkExpiry()
        rekku?.refresh()
        updateMenu()
        let active = isActive
        if active != lastReportedActive {
            lastReportedActive = active
            onStateChange?()
        }
    }

    /// User-initiated duration selection (menu chip or Launcher). Requests notification permission
    /// for timed sessions because only timed sessions post an expiry notification.
    func select(_ duration: WakeDuration) {
        if case .timed = duration {
            notifier.requestPermission()
        }
        activate(duration)
    }

    func setDisplayAwake(_ isOn: Bool) {
        wakeManager.keepDisplayAwake = isOn
        updateMenu()
    }

    @objc private func toggleDisplayAwake() {
        let enabled = !wakeManager.keepDisplayAwake
        setDisplayAwake(enabled)
        onDisplayAwakeChanged?(enabled)
    }

    @objc private func turnOff(_ sender: NSMenuItem) {
        deactivate()
    }

    @objc private func cancelRekkuTimer(_ sender: NSMenuItem) {
        rekku?.cancelManualTimer()
    }

    private func handleStateChange() {
        lastReportedActive = isActive
        updateMenu()
        onStateChange?()
    }

    private func updateMenu() {
        let currentTime = now()
        displayAwakeItem.state = wakeManager.keepDisplayAwake ? .on : .off
        let session = wakeManager.session
        turnOffItem.isHidden = session == nil

        if let label = sessionLabel(at: currentTime) {
            headerItem.title = "Awake · \(label)"
        } else {
            headerItem.title = "Keep Awake"
        }

        if let rekkuState = rekku?.state, let statusText = Self.formatRekkuStatus(rekkuState, now: currentTime) {
            rekkuStatusItem.title = statusText
            rekkuStatusItem.isHidden = false
            cancelRekkuTimerItem.isHidden = !rekkuState.hasFutureManualTimer(now: currentTime)
        } else {
            rekkuStatusItem.isHidden = true
            cancelRekkuTimerItem.isHidden = true
        }

        panelView.showSelection(session?.duration)
    }

    private func sessionLabel(at time: Date) -> String? {
        guard let session = wakeManager.session else { return nil }
        if let remaining = session.remaining(now: time) {
            return Self.formatRemaining(remaining)
        }
        return "On"
    }

    private func notifyEnded() {
        Log.keepAwake.info("Keep Awake expired")
        // The notification center silently drops this if permission was denied or not asked.
        notifier.post(title: appName, body: "Keep-awake ended — your Mac can sleep again.", onClick: nil)
    }

    static func formatRekkuStatus(_ state: RekkuAwakeState, now: Date) -> String? {
        var parts: [String] = []
        if state.activeAgents > 0 {
            let noun = state.activeAgents == 1 ? "agent" : "agents"
            parts.append("\(state.activeAgents) \(noun) active")
        }
        if let manualUntil = state.manualUntil, manualUntil > now {
            parts.append(formatRemaining(manualUntil.timeIntervalSince(now)))
        }
        guard !parts.isEmpty else { return nil }
        return "Rekku · " + parts.joined(separator: " · ")
    }

    static func formatRemaining(_ interval: TimeInterval) -> String {
        let totalMinutes = Int(ceil(interval / 60))
        if totalMinutes <= 0 { return "less than a minute left" }
        if totalMinutes < 60 { return "\(totalMinutes) min left" }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return minutes == 0 ? "\(hours)h left" : "\(hours)h \(minutes)m left"
    }
}

// In an extension: on the class declaration, the conformance would make the
// whole class @MainActor, and the nonisolated KeepAwakeControllerTests could
// no longer create or drive it.
extension KeepAwakeController: MenuSection {}
