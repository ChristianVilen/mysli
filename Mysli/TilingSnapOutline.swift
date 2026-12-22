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

    /// Where a glide to this placement starts, or nil when the outline shows at the target only.
    /// An outline that is still visible continues from its own frame. A glide never crosses displays,
    /// because a window cannot span them when each display has its own Space.
    func startFrame(
        from previousFrame: CGRect?,
        outlineOnScreen: CGRect?,
        in screens: [ScreenGeometry],
        inset: CGFloat = 4
    ) -> CGRect? {
        let start: CGRect
        if let outlineOnScreen,
           ScreenCoordinates.bestScreenIndex(for: outlineOnScreen, screenFrames: screens.map(\.frame)) == screenIndex {
            start = outlineOnScreen
        } else if let previousFrame,
                  let previous = Self.resolve(for: previousFrame, in: screens, inset: inset),
                  previous.screenIndex == screenIndex {
            start = previous.frame
        } else {
            return nil
        }
        return TilingLayoutEngine.isWithinTolerance(start, frame) ? nil : start
    }
}

@MainActor
protocol TilingSnapOutlining {
    func flash(targetFrame: CGRect, screens: [ScreenGeometry])
}

/// Mouse-ignoring, non-focusing translucent Liquid Glass outline flashed briefly
/// at the destination frame when a window tiles or hops across displays.
@MainActor
final class TilingSnapOutlinePanel: FloatingPanel, TilingSnapOutlining {
    enum Layout {
        static let cornerRadius: CGFloat = 12
        static let inset: CGFloat = 4
        static let initialAlpha: CGFloat = 0.95
        static let reducedMotionAlpha: CGFloat = 0.85
        static let normalDuration: TimeInterval = 0.18
        static let reducedMotionDuration: TimeInterval = Motion.quick
        static let initialScale: CGFloat = 0.985
    }

    typealias FadeRunner = @MainActor (
        _ panel: TilingSnapOutlinePanel,
        _ duration: TimeInterval,
        _ completion: @escaping @MainActor () -> Void
    ) -> Void

    private let reduceMotion: () -> Bool
    private let reduceTransparency: () -> Bool
    private let runFade: FadeRunner
    private let borderView = TilingSnapOutlineBorderView(cornerRadius: Layout.cornerRadius)
    private var solid: Bool?
    private var generation: UInt64 = 0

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
        runFade: @escaping FadeRunner = TilingSnapOutlinePanel.defaultFadeRunner
    ) {
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.runFade = runFade
        super.init(contentRect: .zero)
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        setAccessibilityElement(false)
    }

    func flash(targetFrame: CGRect, screens: [ScreenGeometry]) {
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
        let duration = reduced ? Layout.reducedMotionDuration : Layout.normalDuration

        applyMaterial()
        setFrame(placement.frame, display: false)
        contentView?.frame = NSRect(origin: .zero, size: placement.frame.size)
        borderView.frame = NSRect(origin: .zero, size: placement.frame.size)

        contentView?.layer?.removeMotion()
        setAlphaImmediately(reduced ? Layout.reducedMotionAlpha : Layout.initialAlpha)
        orderFrontRegardless()

        if !reduced, let layer = contentView?.layer {
            let fromTransform = layer.scaledAboutCenter(Layout.initialScale, size: placement.frame.size)
            layer.transform = CATransform3DIdentity
            layer.animate("transform", from: fromTransform, duration: duration, timing: Motion.easeOut)
        }

        runFade(self, duration) { [weak self] in
            guard let self, self.generation == token else { return }
            self.orderOut(nil)
        }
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
