import Cocoa

/// Resolved screen-space placement for a tiling target snap outline.
/// All coordinates are global NS coordinates (bottom-left origin).
struct TilingSnapOutlinePlacement: Equatable {
    let frame: CGRect
    let screenIndex: Int

    /// Resolves where to place the snap outline for `targetFrame` across `screens`
    /// (side-by-side or vertically stacked), using `ScreenCoordinates.bestScreenIndex`.
    /// Returns nil when `targetFrame` is empty or does not intersect any screen.
    static func resolve(
        for targetFrame: CGRect,
        in screens: [ScreenGeometry],
        inset: CGFloat = 4
    ) -> TilingSnapOutlinePlacement? {
        guard let screenIndex = ScreenCoordinates.bestScreenIndex(
            for: targetFrame,
            screenFrames: screens.map(\.frame)
        ) else {
            return nil
        }

        let clamped = targetFrame.intersection(screens[screenIndex].frame)
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }

        let finalFrame: CGRect
        if inset > 0, clamped.width > inset * 2, clamped.height > inset * 2 {
            finalFrame = clamped.insetBy(dx: inset, dy: inset)
        } else {
            finalFrame = clamped
        }
        return TilingSnapOutlinePlacement(frame: finalFrame.integral, screenIndex: screenIndex)
    }

    enum Start: Equatable {
        case target
        case windowFrame(CGRect)
        case visibleOutline
    }

    /// `visibleOutlineTarget` is the last target of an outline that is still on screen. That outline belongs to
    /// this window only when the window was at that target before the move.
    /// A glide never crosses displays, because a window cannot span them when each display has its own Space.
    func start(
        from previousFrame: CGRect?,
        visibleOutlineTarget: CGRect?,
        in screens: [ScreenGeometry],
        inset: CGFloat
    ) -> Start {
        guard let previousFrame,
              let previous = Self.resolve(for: previousFrame, in: screens, inset: inset),
              previous.screenIndex == screenIndex,
              !TilingLayoutEngine.isWithinTolerance(previous.frame, frame) else {
            return .target
        }
        if let visibleOutlineTarget, TilingLayoutEngine.isWithinTolerance(visibleOutlineTarget, previousFrame) {
            return .visibleOutline
        }
        return .windowFrame(previous.frame)
    }
}

@MainActor
protocol TilingSnapOutlining {
    /// `previousFrame` is the frame of the window before the move.
    func flash(targetFrame: CGRect, from previousFrame: CGRect?, screens: [ScreenGeometry])
}

/// Mouse-ignoring, non-focusing translucent Liquid Glass outline that glides from the old frame
/// of a tiled window to the new one, or flashes at the new frame when there is no glide.
@MainActor
final class TilingSnapOutlinePanel: FloatingPanel, TilingSnapOutlining {
    enum Layout {
        static let cornerRadius: CGFloat = 12
        static let inset: CGFloat = 4
        static let initialAlpha: CGFloat = 0.95
        static let reducedMotionAlpha: CGFloat = 0.85
        static let normalDuration: TimeInterval = 0.18
        static let glideDuration: TimeInterval = Motion.standard
        static let reducedMotionDuration: TimeInterval = Motion.quick
        static let initialScale: CGFloat = 0.985
    }

    typealias FadeRunner = @MainActor (
        _ panel: TilingSnapOutlinePanel,
        _ duration: TimeInterval,
        _ completion: @escaping @MainActor () -> Void
    ) -> Void

    typealias GlideRunner = @MainActor (
        _ panel: TilingSnapOutlinePanel,
        _ targetFrame: CGRect,
        _ completion: @escaping @MainActor () -> Void
    ) -> Void

    private let reduceMotion: () -> Bool
    private let reduceTransparency: () -> Bool
    private let runFade: FadeRunner
    private let runGlide: GlideRunner
    private let borderView = TilingSnapOutlineBorderView(cornerRadius: Layout.cornerRadius)
    private var solid: Bool?
    private var generation: UInt64 = 0
    private var lastTarget: CGRect?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Never let AppKit clamp or shift the outline across vertically stacked or
    // multi-display boundaries.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(
        reduceMotion: @escaping () -> Bool = { Motion.isReduced },
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        runFade: @escaping FadeRunner = TilingSnapOutlinePanel.defaultFadeRunner,
        runGlide: @escaping GlideRunner = TilingSnapOutlinePanel.defaultGlideRunner
    ) {
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.runFade = runFade
        self.runGlide = runGlide
        super.init(contentRect: .zero)
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        setAccessibilityElement(false)
    }

    func flash(targetFrame: CGRect, from previousFrame: CGRect?, screens: [ScreenGeometry]) {
        guard let placement = TilingSnapOutlinePlacement.resolve(
            for: targetFrame,
            in: screens,
            inset: Layout.inset
        ) else {
            return
        }

        generation &+= 1
        let token = generation
        let reduced = reduceMotion()
        let hideWhenDone: @MainActor () -> Void = { [weak self] in
            guard let self, self.generation == token else { return }
            self.orderOut(nil)
        }
        let start = reduced ? .target : placement.start(
            from: previousFrame,
            visibleOutlineTarget: isVisible ? lastTarget : nil,
            in: screens,
            inset: Layout.inset
        )
        lastTarget = targetFrame

        applyMaterial()
        contentView?.layer?.removeMotion()

        switch start {
        case .target:
            fadeInPlace(at: placement.frame, reduced: reduced, completion: hideWhenDone)
        case .windowFrame(let windowFrame):
            placeImmediately(at: windowFrame)
            setAlphaImmediately(Layout.initialAlpha)
            orderFrontRegardless()
            runGlide(self, placement.frame, hideWhenDone)
        case .visibleOutline:
            runGlide(self, placement.frame, hideWhenDone)
        }
    }

    private func fadeInPlace(at frame: CGRect, reduced: Bool, completion: @escaping @MainActor () -> Void) {
        let duration = reduced ? Layout.reducedMotionDuration : Layout.normalDuration
        placeImmediately(at: frame)
        setAlphaImmediately(reduced ? Layout.reducedMotionAlpha : Layout.initialAlpha)
        orderFrontRegardless()

        if !reduced, let layer = contentView?.layer {
            let fromTransform = layer.scaledAboutCenter(Layout.initialScale, size: frame.size)
            layer.transform = CATransform3DIdentity
            layer.animate("transform", from: fromTransform, duration: duration, timing: Motion.easeOut)
        }

        runFade(self, duration, completion)
    }

    /// A plain `setFrame` during a glide is lost, because the running animation writes its own frame on the next tick.
    /// A zero-duration animation replaces it.
    private func placeImmediately(at newFrame: CGRect) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            animator().setFrame(newFrame, display: false)
        }
        contentView?.frame = NSRect(origin: .zero, size: newFrame.size)
        borderView.frame = NSRect(origin: .zero, size: newFrame.size)
    }

    private func applyMaterial() {
        let reduced = reduceTransparency()
        guard solid != reduced else { return }
        solid = reduced
        borderView.drawsFallbackFill = reduced
        (contentView as? NSGlassEffectView)?.contentView = nil
        borderView.removeFromSuperview()

        let root: NSView
        if reduced {
            root = borderView
        } else {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = Layout.cornerRadius
            glass.tintColor = NSColor.controlAccentColor.withAlphaComponent(0.12)
            glass.contentView = borderView
            root = glass
        }
        root.wantsLayer = true
        contentView = root
    }

    private static func defaultFadeRunner(
        panel: TilingSnapOutlinePanel,
        duration: TimeInterval,
        completion: @escaping @MainActor () -> Void
    ) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                completion()
            }
        })
    }

    private static func defaultGlideRunner(
        panel: TilingSnapOutlinePanel,
        targetFrame: CGRect,
        completion: @escaping @MainActor () -> Void
    ) {
        // Full opacity while the outline travels, then a fade near the end.
        let opacity = CAKeyframeAnimation(keyPath: "alphaValue")
        opacity.values = [panel.alphaValue, Layout.initialAlpha, Layout.initialAlpha, 0]
        opacity.keyTimes = [0, 0.2, 0.7, 1]
        opacity.duration = Layout.glideDuration

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Layout.glideDuration
            context.timingFunction = Motion.easeInOut
            panel.animator().setFrame(targetFrame, display: true)
            // `animations` applies to every later change of the property, so clear it after this one.
            panel.animations = ["alphaValue": opacity]
            panel.animator().alphaValue = 0
            panel.animations = [:]
        }, completionHandler: {
            MainActor.assumeIsolated {
                completion()
            }
        })
    }
}

private final class TilingSnapOutlineBorderView: NSView {
    private let cornerRadius: CGFloat
    var drawsFallbackFill = false { didSet { needsDisplay = true } }

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let outerInset: CGFloat = 1
        guard bounds.width > outerInset * 2, bounds.height > outerInset * 2 else { return }

        let outerRect = bounds.insetBy(dx: outerInset, dy: outerInset)
        let outerRadius = max(0, cornerRadius - outerInset)
        let outerPath = NSBezierPath(roundedRect: outerRect, xRadius: outerRadius, yRadius: outerRadius)

        if drawsFallbackFill {
            NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
            outerPath.fill()
        }

        NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
        outerPath.lineWidth = 2
        outerPath.stroke()

        let innerInset: CGFloat = 2.5
        if bounds.width > innerInset * 2, bounds.height > innerInset * 2 {
            let innerRect = bounds.insetBy(dx: innerInset, dy: innerInset)
            let innerRadius = max(0, cornerRadius - innerInset)
            let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: innerRadius, yRadius: innerRadius)
            NSColor.white.withAlphaComponent(0.35).setStroke()
            innerPath.lineWidth = 1
            innerPath.stroke()
        }
    }
}
