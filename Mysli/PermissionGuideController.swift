import Cocoa

/// Shows the permission guide beside System Settings after Mysli opens a pane there for a permission.
/// The guide closes when every permission it shows is allowed, when System Settings closes, or when
/// the user closes it. It writes no preference.
@MainActor
final class PermissionGuideController {
    /// Calls `tick` once for each display frame until the returned closure runs.
    typealias FrameTicks = @MainActor (_ tick: @escaping @MainActor () -> Void) -> () -> Void

    private static let closeDelay: TimeInterval = 1.5
    /// How long a new guide waits for the System Settings window before it shows in the screen corner.
    private static let settingsWaitLimit: TimeInterval = 2

    private let permissions: PermissionsManager
    private let actions: PermissionActions
    private let required: @MainActor () -> RequiredPermissions
    private let settingsFrame: @MainActor () -> CGRect?
    private let screens: any Screens
    private let schedule: DictationSchedule
    private let frameTicks: FrameTicks
    private var guide = PermissionGuide()
    private var cancelClose: (() -> Void)?
    private var cancelWaitLimit: (() -> Void)?
    private var stopFollowing: (() -> Void)?
    private var isShown = false
    /// The System Settings frame that the panel was last placed beside, or nil for the screen corner.
    private var placedBeside: CGRect?
    /// The frame last given to the panel. AppKit rounds a window frame to whole points, so the frame of
    /// the panel can differ from it, and a compare with the panel frame would set the size again on each move.
    private var placedFrame: CGRect?
    /// Measured only when the content changes, because a measure is a layout pass and the panel follows
    /// System Settings on each display frame.
    private var panelSize = NSSize.zero
    /// The move by hand from the default place. It lasts until the guide closes, and Mysli saves nothing.
    private var offset = CGVector.zero
    /// Set while the user moves the panel.
    private var offsetAtMoveStart: CGVector?
    /// The Mysli window that was in front when the guide opened. It comes to the front again when the guide closes.
    private weak var startingWindow: NSWindow?
    private lazy var panel: PermissionGuidePanel = {
        let panel = PermissionGuidePanel(actions: actions, onClose: { [weak self] in self?.close() })
        panel.guideView.onMoveBegan = { [weak self] in self?.moveBegan() }
        panel.guideView.onMoved = { [weak self] in self?.moved(by: $0) }
        panel.guideView.onMoveEnded = { [weak self] in self?.moveEnded() }
        return panel
    }()

    init(permissions: PermissionsManager, actions: PermissionActions,
         required: @escaping @MainActor () -> RequiredPermissions,
         settingsFrame: @escaping @MainActor () -> CGRect?, screens: any Screens,
         schedule: @escaping DictationSchedule, frameTicks: @escaping FrameTicks) {
        self.permissions = permissions
        self.actions = actions
        self.required = required
        self.settingsFrame = settingsFrame
        self.screens = screens
        self.schedule = schedule
        self.frameTicks = frameTicks
    }

    /// A Grant click in the panel opens its pane through the same actions, so it comes back here.
    func paneOpened(_ permission: MysliPermission) {
        cancelPendingClose()
        if !guide.isOpen {
            // At launch Mysli is not active yet, so it has no key or main window. Take its visible titled window.
            let front = NSApp.keyWindow ?? NSApp.mainWindow
                ?? NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.titled) }
            startingWindow = front is FloatingPanel ? nil : front
        }
        guide.paneOpened(for: permission, required: required())
        permissions.startPolling(for: .guide)
        panel.guideView.show(guide)
        panel.guideView.render(permissions.snapshot)
        panelSize = panel.guideView.measuredSize()
        if stopFollowing == nil {
            stopFollowing = frameTicks { [weak self] in self?.followSettings() }
        }
        if isShown {
            place(beside: settingsFrame() ?? placedBeside)
            panel.orderFrontRegardless()
        } else if let settings = settingsFrame() {
            appear(beside: settings)
        } else if cancelWaitLimit == nil {
            cancelWaitLimit = schedule(Self.settingsWaitLimit) { [weak self] in self?.stopWaitingForSettings() }
        }
    }

    /// Opens the guide again when Mysli starts while System Settings is still open.
    func resumeAtLaunch() {
        guard let permission = PermissionGuide.permissionToResume(required: required(), snapshot: permissions.snapshot,
                                                                  settingsWindowVisible: settingsFrame() != nil)
        else { return }
        permissions.openPane(for: permission)
    }

    func pollTick() {
        guard guide.isOpen else { return }
        let settings = settingsFrame()
        let snapshot = permissions.snapshot
        switch guide.update(snapshot: snapshot, settingsWindowVisible: settings != nil) {
        case .closeNow:
            close()
            return
        case .closeAfterDelay:
            cancelPendingClose()
            cancelClose = schedule(Self.closeDelay) { [weak self] in self?.close() }
        case .stay:
            break
        }
        panel.guideView.render(snapshot)
        panelSize = panel.guideView.measuredSize()
        if isShown, !isMoving { place(beside: settings ?? placedBeside) }
    }

    func render(_ snapshot: PermissionSnapshot) {
        guard guide.isOpen else { return }
        panel.guideView.render(snapshot)
        panelSize = panel.guideView.measuredSize()
        if isShown { place(beside: placedBeside) }
    }

    func close() {
        cancelPendingClose()
        cancelWaitLimit?()
        cancelWaitLimit = nil
        stopFollowing?()
        stopFollowing = nil
        guide.close()
        isShown = false
        placedBeside = nil
        placedFrame = nil
        offset = .zero
        offsetAtMoveStart = nil
        permissions.stopPolling(for: .guide)
        panel.orderOut(nil)
        let window = startingWindow
        startingWindow = nil
        guard let window, window.isVisible else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func cancelPendingClose() {
        cancelClose?()
        cancelClose = nil
    }

    /// While the user moves the panel, only the move places it.
    private var isMoving: Bool { offsetAtMoveStart != nil }

    /// Runs on each display frame while the guide is open. When nothing moved, it only reads and compares the frame.
    private func followSettings() {
        guard guide.isOpen, !isMoving, let settings = settingsFrame() else { return }
        if !isShown {
            appear(beside: settings)
        } else if settings != placedBeside {
            place(beside: settings)
        }
    }

    private func stopWaitingForSettings() {
        cancelWaitLimit = nil
        guard guide.isOpen, !isShown else { return }
        appear(beside: settingsFrame())
    }

    private func appear(beside settings: CGRect?) {
        cancelWaitLimit?()
        cancelWaitLimit = nil
        isShown = true
        place(beside: settings)
        let fades = !Motion.isReduced
        panel.setAlphaImmediately(fades ? 0 : 1)
        panel.orderFrontRegardless()
        if fades { panel.fadeIn(duration: Motion.standard, timingFunction: Motion.easeOut) }
    }

    private func moveBegan() {
        offsetAtMoveStart = offset
    }

    private func moved(by distance: CGSize) {
        guard let start = offsetAtMoveStart else { return }
        offset = CGVector(dx: start.dx + distance.width, dy: start.dy + distance.height)
        place(beside: placedBeside)
    }

    /// Keeps only the part of the move that the visible area let through. Otherwise a panel pushed past
    /// the screen edge would stay at the edge when System Settings moves away from it.
    private func moveEnded() {
        offsetAtMoveStart = nil
        guard let placedFrame, let visible = visibleFrame(beside: placedBeside) else { return }
        let start = PermissionGuidePlacement.frame(settings: placedBeside, panel: placedFrame.size, visible: visible,
                                                   offset: .zero)
        offset = CGVector(dx: placedFrame.minX - start.minX, dy: placedFrame.minY - start.minY)
    }

    private func place(beside settings: CGRect?) {
        placedBeside = settings
        guard let visible = visibleFrame(beside: settings) else { return }
        let frame = PermissionGuidePlacement.frame(settings: settings, panel: panelSize, visible: visible, offset: offset)
        guard frame != placedFrame else { return }
        if frame.size == placedFrame?.size {
            panel.setFrameOrigin(frame.origin)
        } else {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        placedFrame = frame
    }

    /// The panel stays on the screen that shows most of System Settings, so a move by hand cannot take it
    /// to another display.
    private func visibleFrame(beside settings: CGRect?) -> CGRect? {
        let all = screens.all
        let settingsScreen = settings.flatMap { ScreenCoordinates.bestScreenIndex(for: $0, screenFrames: all.map(\.frame)) }
        return settingsScreen.map { all[$0].visibleFrame } ?? screens.mainOrPrimary?.visibleFrame
    }
}

extension PermissionGuideController {
    /// Ticks in step with the fastest display, so that the panel moves on each frame on any display.
    static func everyDisplayFrame(_ tick: @escaping @MainActor () -> Void) -> () -> Void {
        let fastest = NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }
        guard let link = fastest?.displayLink(target: FrameTickTarget(tick), selector: #selector(FrameTickTarget.step))
        else { return {} }
        link.add(to: .main, forMode: .common)
        return { link.invalidate() }
    }
}

/// A display link calls a selector on its target, and keeps the target until it is invalidated.
private final class FrameTickTarget: NSObject {
    private let tick: @MainActor () -> Void

    init(_ tick: @escaping @MainActor () -> Void) {
        self.tick = tick
    }

    // The link runs on the main run loop.
    @objc func step(_ link: CADisplayLink) {
        MainActor.assumeIsolated { tick() }
    }
}
