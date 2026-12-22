import Cocoa

/// Shows the permission guide beside System Settings after Mysli opens a pane there for a permission.
/// The guide closes when every permission it shows is allowed, when System Settings closes, or when
/// the user closes it. While the System Settings window is minimized or on another Space, the panel
/// hides. It writes no preference.
@MainActor
final class PermissionGuideController {
    /// Calls `tick` once for each display frame until the returned closure runs.
    typealias FrameTicks = @MainActor (_ tick: @escaping @MainActor () -> Void) -> () -> Void
    /// Runs the work once after the delay in seconds. The returned closure cancels it.
    typealias Schedule = (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    private static let closeDelay: TimeInterval = 1.5
    /// How long a new guide waits for the System Settings window before it shows in the screen corner.
    private static let settingsWaitLimit: TimeInterval = 2

    /// The state of one open guide. A close drops it with one assignment.
    private struct Session {
        var cancelClose: (() -> Void)?
        var cancelWaitLimit: (() -> Void)?
        var stopFollowing: (() -> Void)?
        var stopWakeObserver: (() -> Void)?
        var isPanelVisible = false
        /// The System Settings frame that the panel was last placed beside, or nil for the screen corner.
        var placedBeside: CGRect?
        /// The frame last given to the panel. AppKit rounds a window frame to whole points, so the frame of
        /// the panel can differ from it, and a compare with the panel frame would set the size again on each move.
        var placedFrame: CGRect?
        /// Measured only when the content changes, because a measure is a layout pass and the panel follows
        /// System Settings on each display frame.
        var panelSize = NSSize.zero
        var move = PermissionGuideMove()
        /// The Mysli window that was in front when the guide opened. It comes to the front again when the guide closes.
        weak var startingWindow: NSWindow?

        func cancelAll() {
            cancelClose?()
            cancelWaitLimit?()
            stopFollowing?()
            stopWakeObserver?()
        }
    }

    private let permissions: PermissionsManager
    private let actions: PermissionActions
    private let required: @MainActor () -> RequiredPermissions
    private let systemSettings: @MainActor () -> SystemSettingsWindow.State
    private let isSettingsFocused: @MainActor () -> Bool
    private let screens: any Screens
    private let schedule: Schedule
    private let frameTicks: FrameTicks
    private let observeWake: @MainActor (@escaping @MainActor () -> Void) -> () -> Void
    private var guide: PermissionGuide
    private var session = Session()
    lazy var panel: PermissionGuidePanel = {
        let panel = PermissionGuidePanel(actions: actions, onClose: { [weak self] in self?.close() })
        panel.guideView.onBegan = { [weak self] in self?.session.move.began() }
        panel.guideView.onMoved = { [weak self] in self?.moved(by: $0) }
        panel.guideView.onEnded = { [weak self] in self?.moveEnded() }
        return panel
    }()

    var isOpen: Bool { guide.isOpen }
    var isPanelVisible: Bool { session.isPanelVisible }
    var placedBeside: CGRect? { session.placedBeside }
    var placedFrame: CGRect? { session.placedFrame }

    init(guide: PermissionGuide = PermissionGuide(), permissions: PermissionsManager, actions: PermissionActions,
         required: @escaping @MainActor () -> RequiredPermissions,
         systemSettings: @escaping @MainActor () -> SystemSettingsWindow.State,
         isSettingsFocused: @escaping @MainActor () -> Bool = PermissionGuideController.systemSettingsIsFocused,
         screens: any Screens,
         schedule: @escaping Schedule, frameTicks: @escaping FrameTicks,
         observeWake: @escaping @MainActor (@escaping @MainActor () -> Void) -> () -> Void = PermissionGuideController.observeWorkspaceWake) {
        self.guide = guide
        self.permissions = permissions
        self.actions = actions
        self.required = required
        self.systemSettings = systemSettings
        self.isSettingsFocused = isSettingsFocused
        self.screens = screens
        self.schedule = schedule
        self.frameTicks = frameTicks
        self.observeWake = observeWake
    }

    isolated deinit {
        session.cancelAll()
        permissions.stopPolling(for: .guide)
    }

    static func observeWorkspaceWake(_ onWake: @escaping @MainActor () -> Void) -> () -> Void {
        let center = NSWorkspace.shared.notificationCenter
        let appToken = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { onWake() }
        }
        let spaceToken = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { onWake() }
        }
        return {
            center.removeObserver(appToken)
            center.removeObserver(spaceToken)
        }
    }

    /// True while System Settings is frontmost, or while Mysli is frontmost without an ordinary key window
    /// (for example while clicking or dragging inside the floating guide panel).
    static func systemSettingsIsFocused() -> Bool {
        guard let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        if frontmost == SystemSettingsWindow.bundleIdentifier { return true }
        guard frontmost == Bundle.main.bundleIdentifier else { return false }
        guard let keyWindow = NSApp.keyWindow else { return true }
        return keyWindow is FloatingPanel
    }

    /// An Allow click in the panel opens its pane through the same actions, so it comes back here.
    func paneOpened(_ permission: MysliPermission) {
        cancelPendingClose()
        session.move = PermissionGuideMove()
        if !guide.isOpen {
            let front = NSApp.keyWindow ?? NSApp.mainWindow
            session.startingWindow = front is FloatingPanel ? nil : front
        }
        guide.paneOpened(for: permission, required: required())
        permissions.startPolling(for: .guide)
        let snapshot = permissions.snapshot
        let settings = systemSettings()
        guard update(snapshot: snapshot, settings: settings) else { return }
        panel.guideView.render(guide, in: snapshot)
        session.panelSize = panel.guideView.measuredSize()
        if session.stopWakeObserver == nil {
            session.stopWakeObserver = observeWake { [weak self] in self?.workspaceDidWake() }
        }
        startFollowingIfNeeded()
        if session.isPanelVisible, settings != .hidden, isSettingsFocused() {
            place(beside: settings.frame ?? session.placedBeside)
            panel.orderFrontRegardless()
            return
        }
        follow(settings)
        if !session.isPanelVisible, session.cancelWaitLimit == nil {
            session.cancelWaitLimit = schedule(Self.settingsWaitLimit) { [weak self] in self?.stopWaitingForSettings() }
        }
    }

    /// Opens the guide again when Mysli starts while System Settings is still open. `window` is the Mysli
    /// window that launch showed, if any.
    func resumeAtLaunch(returningTo window: NSWindow?) {
        guard let permission = PermissionGuide.permissionToResume(required: required(), snapshot: permissions.snapshot,
                                                                  settingsWindowVisible: systemSettings().frame != nil)
        else { return }
        permissions.openPane(for: permission)
        // At launch Mysli can be inactive, and then `paneOpened` finds no key or main window.
        if guide.isOpen { session.startingWindow = window }
    }

    func render(_ snapshot: PermissionSnapshot) {
        guard guide.isOpen, update(snapshot: snapshot, settings: systemSettings()) else { return }
        panel.guideView.render(guide, in: snapshot)
        session.panelSize = panel.guideView.measuredSize()
        if session.isPanelVisible { place(beside: session.placedBeside) }
    }

    func close() {
        end(returningToMysli: true)
    }

    private func end(returningToMysli: Bool) {
        let ended = session
        session = Session()
        ended.cancelAll()
        guide.close()
        permissions.stopPolling(for: .guide)
        panel.orderOut(nil)
        guard returningToMysli, let window = ended.startingWindow, window.isVisible else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Returns false when the guide closed.
    private func update(snapshot: PermissionSnapshot, settings: SystemSettingsWindow.State) -> Bool {
        switch guide.update(snapshot: snapshot, settingsWindowExists: settings.exists) {
        case .closeNow:
            // The user closed System Settings and went on to something else, so Mysli does not take the focus.
            end(returningToMysli: false)
            return false
        case .closeAfterDelay:
            cancelPendingClose()
            session.cancelClose = schedule(Self.closeDelay) { [weak self] in self?.close() }
        case .stay:
            break
        }
        return true
    }

    private func cancelPendingClose() {
        session.cancelClose?()
        session.cancelClose = nil
    }

    /// Runs on each display frame while the guide is open. When nothing changed, it only reads the window
    /// state, runs the pure update, and compares the frame. A status change comes through `render(_:)`.
    private func followSettings() {
        guard guide.isOpen else { return }
        let settings = systemSettings()
        guard update(snapshot: permissions.snapshot, settings: settings) else { return }
        follow(settings)
    }

    /// Shows, hides, or moves the panel with the System Settings window. While the user moves the panel,
    /// only the move places it.
    private func follow(_ settings: SystemSettingsWindow.State) {
        guard !session.move.isMoving else { return }
        guard isSettingsFocused() else {
            hidePanel()
            return
        }
        switch settings {
        case .onScreen(let frame):
            if !session.isPanelVisible {
                appear(beside: frame)
            } else if frame != session.placedBeside {
                place(beside: frame)
            }
        case .hidden:
            hidePanel()
        case .absent:
            break
        }
    }

    private func startFollowingIfNeeded() {
        guard guide.isOpen, session.stopFollowing == nil else { return }
        session.stopFollowing = frameTicks { [weak self] in self?.followSettings() }
    }

    private func pauseFollowingAndPolling() {
        session.stopFollowing?()
        session.stopFollowing = nil
        permissions.stopPolling(for: .guide)
    }

    private func workspaceDidWake() {
        guard guide.isOpen else { return }
        let settings = systemSettings()
        guard update(snapshot: permissions.snapshot, settings: settings) else { return }
        guard isSettingsFocused(), settings != .hidden else { return }
        permissions.startPolling(for: .guide)
        startFollowingIfNeeded()
        follow(settings)
    }

    private func hidePanel() {
        pauseFollowingAndPolling()
        guard session.isPanelVisible else { return }
        session.isPanelVisible = false
        panel.orderOut(nil)
    }

    /// A hidden System Settings window shows the panel again when it is back on screen, not in the corner.
    private func stopWaitingForSettings() {
        session.cancelWaitLimit = nil
        let settings = systemSettings()
        guard guide.isOpen, !session.isPanelVisible, settings != .hidden, isSettingsFocused() else { return }
        appear(beside: settings.frame)
    }

    private func appear(beside settings: CGRect?) {
        session.cancelWaitLimit?()
        session.cancelWaitLimit = nil
        session.isPanelVisible = true
        place(beside: settings)
        let fades = !Motion.isReduced
        panel.setAlphaImmediately(fades ? 0 : 1)
        panel.orderFrontRegardless()
        if fades { panel.fadeIn(duration: Motion.standard, timingFunction: Motion.easeOut) }
    }

    private func moved(by distance: CGSize) {
        session.move.moved(by: distance)
        place(beside: session.placedBeside)
    }

    private func moveEnded() {
        session.move.ended(settings: session.placedBeside, panel: session.panelSize,
                           visible: visibleFrame(beside: session.placedBeside))
    }

    private func place(beside settings: CGRect?) {
        session.placedBeside = settings
        guard let visible = visibleFrame(beside: settings) else { return }
        let frame = PermissionGuidePlacement.frame(settings: settings, panel: session.panelSize, visible: visible,
                                                   offset: session.move.offset)
        guard frame != session.placedFrame else { return }
        if frame.size == session.placedFrame?.size {
            panel.setFrameOrigin(frame.origin)
        } else {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        session.placedFrame = frame
    }

    /// The panel stays on the screen that shows most of System Settings, so a move by hand cannot take it
    /// to another display.
    private func visibleFrame(beside settings: CGRect?) -> CGRect? {
        let all = screens.all
        let settingsScreen = settings.flatMap { ScreenCoordinates.bestScreenIndex(for: $0, screenFrames: all.map(\.frame)) }
        return settingsScreen.map { all[$0].visibleFrame } ?? screens.mainOrPrimary?.visibleFrame
    }
}
