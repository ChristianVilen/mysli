import Cocoa

/// The Mysli icon that the user drags into a privacy list in System Settings. While the drag is
/// possible, a blue glow behind the icon shows that the drag is the best way.
@MainActor
final class PermissionGuideIconView: NSView, NSDraggingSource {
    static let side: CGFloat = 112

    /// At its peak the glow is under 5 % at 21 pt and under 2 % at 27 pt beyond the icon frame.
    /// Keep in step with the room that `PermissionGuideView.Layout` leaves around the icon.
    private enum Glow {
        static let restOpacity: Float = 0.6
        static let peakOpacity: Float = 0.95
        static let restRadius: CGFloat = 15
        static let peakRadius: CGFloat = 20
        static let breath: CFTimeInterval = 1.6
        static let pulseKey = "pulse"
        // macOS draws an app icon as a rounded square with a margin of about a tenth of the icon size.
        static let iconMargin: CGFloat = 10.5
        static let iconCornerRadius: CGFloat = 21
    }

    private let appURL: URL
    private let iconLabel: String
    private let dragLabel: String
    private let imageView = NSImageView()
    private let glowView = NSView()
    private let glow = CALayer()
    private var occlusionObserver: NSObjectProtocol?

    var isDragEnabled = true {
        didSet {
            alphaValue = isDragEnabled ? 1 : 0.35
            setAccessibilityLabel(isDragEnabled ? dragLabel : iconLabel)
            updateGlow()
        }
    }

    init(appURL: URL, appName: String) {
        self.appURL = appURL
        iconLabel = "\(appName) app icon"
        dragLabel = "\(iconLabel). Drag it into the list in System Settings."
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        glow.shadowOffset = .zero
        glow.shadowOpacity = Glow.restOpacity
        glow.shadowRadius = Glow.restRadius
        glowView.layer = glow
        glowView.wantsLayer = true
        glowView.frame = bounds
        glowView.autoresizingMask = [.width, .height]
        addSubview(glowView)
        imageView.image = NSApp.applicationIconImage
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(dragLabel)
        shapeGlow()
        applyGlowColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }

    override func layout() {
        super.layout()
        shapeGlow()
    }

    // The panel only orders out, it never closes, so this view stays in its window. The occlusion
    // state of the window tells when the panel is on screen and the glow can pulse.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = newWindow.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                   object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateGlow() }
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateGlow()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyGlowColor()
    }

    /// Also call this when Reduce Motion changes.
    func updateGlow() {
        let pulses = isDragEnabled && !Motion.isReduced && window?.occlusionState.contains(.visible) == true
        withoutImplicitAnimation {
            glow.isHidden = !isDragEnabled
            if !pulses {
                glow.removeAnimation(forKey: Glow.pulseKey)
            } else if glow.animation(forKey: Glow.pulseKey) == nil {
                glow.add(Self.pulse(), forKey: Glow.pulseKey)
            }
        }
    }

    private static func pulse() -> CAAnimation {
        let opacity = CABasicAnimation(keyPath: "shadowOpacity")
        opacity.fromValue = Glow.restOpacity
        opacity.toValue = Glow.peakOpacity
        let radius = CABasicAnimation(keyPath: "shadowRadius")
        radius.fromValue = Glow.restRadius
        radius.toValue = Glow.peakRadius
        let pulse = CAAnimationGroup()
        pulse.animations = [opacity, radius]
        for animation in [opacity, radius, pulse] { animation.duration = Glow.breath }
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        return pulse
    }

    private func shapeGlow() {
        let icon = glowView.bounds.insetBy(dx: Glow.iconMargin, dy: Glow.iconMargin)
        withoutImplicitAnimation {
            glow.shadowPath = CGPath(roundedRect: icon, cornerWidth: Glow.iconCornerRadius,
                                     cornerHeight: Glow.iconCornerRadius, transform: nil)
        }
    }

    private func applyGlowColor() {
        withoutImplicitAnimation {
            effectiveAppearance.performAsCurrentDrawingAppearance { glow.shadowColor = NSColor.systemBlue.cgColor }
        }
    }

    /// Mysli owns the glow layer, so Core Animation would animate each change to it.
    private func withoutImplicitAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    // The panel is non-activating and Mysli is not the active app during the drag.
    // Without this, the first click would only activate the window and start no drag.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isDragEnabled else { return }
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        item.setDraggingFrame(bounds, contents: NSApp.applicationIconImage)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }
}
