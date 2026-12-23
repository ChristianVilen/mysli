import Cocoa

/// Takes the panel to what it must show: at once, or with a motion. A motion starts from what is on screen, so it can
/// replace one that still runs.
///
/// The views always have their final state at once. When the body changes, a picture of the old one fades out, and only
/// then the new one fades in, so nobody sees one text through another.
@MainActor
final class MeetingPanelMotion {
    /// Runs `changes`, which go through animators, and calls `completion` when they end or when others replace them.
    typealias Runner = @MainActor (_ duration: TimeInterval, _ changes: @escaping @MainActor () -> Void,
                                   _ completion: @escaping @MainActor () -> Void) -> Void
    private typealias Layout = MeetingControlsPanel.Layout

    /// The number tells the motion that runs now from an older one, whose completion must do nothing.
    private enum State {
        case still, resizing(Int), leaving(Int)
    }

    private unowned let panel: FloatingPanel
    private let view: MeetingPanelView
    private let run: Runner
    private var state = State.still
    private var lastNumber = 0
    private(set) var place: MeetingPanelPlace?

    init(panel: FloatingPanel, view: MeetingPanelView, run: @escaping Runner) {
        self.panel = panel
        self.view = view
        self.run = run
    }

    static func runAnimation(duration: TimeInterval, changes: @escaping @MainActor () -> Void,
                             completion: @escaping @MainActor () -> Void) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            changes()
        }, completionHandler: { MainActor.assumeIsolated { completion() } })
    }

    var isResizing: Bool { if case .resizing = state { true } else { false } }
    /// The window fades out, but it is still visible.
    var isLeaving: Bool { if case .leaving = state { true } else { false } }

    // MARK: - The body and the frame

    /// Returns false when it shows the content at once.
    @discardableResult
    func show(_ content: MeetingPanelContent, at place: MeetingPanelPlace, animated: Bool) -> Bool {
        let body = view.body
        let isSame = content == body.content && place.frame == self.place?.frame
        // An open drawer that goes to the other side of the pill has no path that keeps the pill still.
        let changesSide = content != .none && place.drawerAbove != body.place.drawerAbove && (body.content != .none || isResizing)
        self.place = place
        guard animated, !isLeaving, !changesSide, !isSame || isResizing else {
            settle(content)
            return false
        }
        if isSame { put(content, at: place) } else { resize(to: content, at: place) }
        return true
    }

    /// Ends a motion of the frame now.
    func finish() {
        if isResizing { settle(view.body.content) }
    }

    /// Lets go of the body at once, and of a window that still fades out with it.
    func clear() {
        if isLeaving { leaveScreen() }
        place = place?.closed
        settle(.none)
    }

    /// Call before a view leaves the body, so that the body can fade out with it.
    func keepPicture() {
        guard view.body.content != .none, !isSeen(pictureOpacity) else { return }
        let opacity = bodyOpacity
        guard isSeen(opacity) else { return }
        setBodyOpacity(1)
        view.takePicture()
        setPictureOpacity(opacity)
        setBodyOpacity(0)
    }

    private func settle(_ content: MeetingPanelContent) {
        guard let place else { return }
        stopFrame()
        if isResizing { state = .still }
        view.removePicture()
        view.fixedPillTop = nil
        view.isPillJoined = content != .none
        setBodyOpacity(1)
        put(content, at: place)
        if panel.frame != place.frame { panel.setFrame(place.frame, display: true) }
        view.layoutSubtreeIfNeeded()
        view.body.drawer.isPanelMoving = false
        panel.invalidateShadow()
    }

    /// A plain `setFrame` does not stop an animation of the frame: its next step would overwrite it.
    private func stopFrame() {
        if case .still = state { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().setFrame(panel.frame, display: false)
        }
    }

    /// Gives the body its final state.
    private func put(_ content: MeetingPanelContent, at place: MeetingPanelPlace) {
        let drawer = view.body.drawer
        let showedTranscript = view.body.content.showsTranscript
        view.show(content, at: place)
        drawer.ignoringScroll { view.layoutSubtreeIfNeeded() }
        if content.showsTranscript, !showedTranscript { drawer.opened() }
        if !content.showsTranscript, showedTranscript { drawer.clear() }
    }

    private func resize(to content: MeetingPanelContent, at place: MeetingPanelPlace) {
        let next = MeetingPanelBody.Arrangement(content, place)
        view.layoutSubtreeIfNeeded()
        if next != view.body.arrangement { keepPicture() }
        var opacity = view.body.content == .none ? 0 : bodyOpacity
        if view.picture?.arrangement == next, isSeen(pictureOpacity) {
            opacity = pictureOpacity
            view.removePicture()
        }
        let old = pictureOpacity
        if !isSeen(old) { view.removePicture() }

        view.fixedPillTop = abs(view.pillTop - place.pillTopRight.y) < 0.5 ? place.pillTopRight.y : nil
        // On a close, the pill gets its round corners back at the end, when nobody can see the change.
        if content != .none { view.isPillJoined = true }
        setPictureOpacity(old)
        setBodyOpacity(opacity)
        view.body.drawer.isPanelMoving = true
        let isDrop = place.gap > 0 && (view.body.content == .none) != (content == .none)
        let duration = isDrop ? Layout.dropDuration : Layout.resizeDuration
        put(content, at: place)

        let takesTurns = content != .none && view.picture != nil
        let leaving = takesTurns ? duration * Layout.leavingShare : duration
        let wait = takesTurns ? leaving : 0
        let timing = takesTurns ? Motion.easeOut : Motion.easeInOut
        start(duration, State.resizing) { [self] in
            NSAnimationContext.current.timingFunction = Motion.easeInOut
            panel.animator().setFrame(place.frame, display: true)
            setPictureOpacity(0)
            view.picture?.layer.animate("opacity", from: old, duration: leaving, timing: timing)
            setBodyOpacity(1)
            view.body.layer?.animate("opacity", from: opacity, duration: duration - wait, delay: wait, timing: timing)
        }
    }

    // MARK: - The window

    /// A window that fades out comes back from the opacity on screen. Call it after `show`.
    func appear() {
        if !panel.isVisible {
            panel.setAlphaImmediately(0)
            panel.orderFrontRegardless()
        }
        state = .still
        panel.fadeIn(duration: Layout.fadeDuration)
    }

    func leave(animated: Bool) {
        guard panel.isVisible else { return }
        guard animated else { return leaveScreen() }
        guard !isLeaving else { return }
        start(Layout.fadeDuration, State.leaving) { [self] in
            NSAnimationContext.current.timingFunction = Motion.easeOut
            panel.animator().alphaValue = 0
        }
    }

    private func leaveScreen() {
        panel.orderOut(nil)
        settle(view.body.content)
        state = .still
        panel.setAlphaImmediately(1)
        view.body.drawer.finishMotion()
    }

    private func start(_ duration: TimeInterval, _ next: (Int) -> State, changes: @escaping @MainActor () -> Void) {
        lastNumber += 1
        let number = lastNumber
        state = next(number)
        run(duration, changes) { [weak self] in
            guard let self else { return }
            switch state {
            case .resizing(number): settle(view.body.content)
            case .leaving(number): leaveScreen()
            default: break
            }
        }
    }

    // MARK: - Opacity

    private func isSeen(_ opacity: CGFloat) -> Bool { opacity > 0.01 }

    private var bodyOpacity: CGFloat { opacityOnScreen(of: view.body.layer) }
    private var pictureOpacity: CGFloat { opacityOnScreen(of: view.picture?.layer) }

    /// Without an animation, the presentation layer can still have the value from before the last change.
    private func opacityOnScreen(of layer: CALayer?) -> CGFloat {
        guard let layer else { return 0 }
        let isAnimating = layer.animationKeys()?.isEmpty == false
        return CGFloat((isAnimating ? layer.presentation() ?? layer : layer).opacity)
    }

    private func setBodyOpacity(_ opacity: CGFloat) {
        view.body.layer?.removeMotion()
        view.body.alphaValue = opacity
    }

    private func setPictureOpacity(_ opacity: CGFloat) {
        view.picture?.layer.removeMotion()
        Motion.withoutAnimation { view.picture?.layer.opacity = Float(opacity) }
    }
}
