import Cocoa

class FlashView: NSWindow {
    static let veilOpacity: CGFloat = 0.12
    static let edgeStrokeOpacity: CGFloat = 0.85
    static let edgeLineWidth: CGFloat = 6

    static func flash(on screen: ScreenGeometry, reduceMotion: Bool = Motion.isReduced) {
        let window = FlashView(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true

        let content = ShutterFlashContentView(frame: NSRect(origin: .zero, size: screen.frame.size))
        window.contentView = content
        window.alphaValue = reduceMotion ? 0.65 : 1.0
        window.orderFront(nil)

        let duration = reduceMotion ? ScreenshotMotion.shutterReducedDuration : ScreenshotMotion.shutterDuration
        content.animateShutter(reducedMotion: reduceMotion, duration: duration)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = Motion.easeOut
            window.animator().alphaValue = 0
        }, completionHandler: {
            window.close()
        })
    }
}

/// Renders a subtle full-screen veil with a luminous screen-edge shutter frame.
final class ShutterFlashContentView: NSView {
    static let edgeScaleKey = "shutter.edgeScale"

    let veilLayer = CALayer()
    let edgeLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let root = layer else { return }

        veilLayer.backgroundColor = NSColor.white.withAlphaComponent(FlashView.veilOpacity).cgColor
        root.addSublayer(veilLayer)

        edgeLayer.fillColor = nil
        edgeLayer.strokeColor = NSColor.white.withAlphaComponent(FlashView.edgeStrokeOpacity).cgColor
        edgeLayer.lineWidth = FlashView.edgeLineWidth
        edgeLayer.shadowColor = NSColor.white.cgColor
        edgeLayer.shadowRadius = 22
        edgeLayer.shadowOpacity = 0.85
        edgeLayer.shadowOffset = .zero
        root.addSublayer(edgeLayer)

        updateLayerGeometry()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    func animateShutter(reducedMotion: Bool, duration: CFTimeInterval) {
        guard !reducedMotion else { return }
        edgeLayer.springScale(
            from: 1.012,
            size: bounds.size,
            stiffness: 420,
            damping: 30,
            maxDuration: duration,
            key: Self.edgeScaleKey
        )
    }

    private func updateLayerGeometry() {
        veilLayer.frame = bounds
        edgeLayer.frame = bounds
        let inset = FlashView.edgeLineWidth / 2
        edgeLayer.path = CGPath(rect: bounds.insetBy(dx: inset, dy: inset), transform: nil)
    }
}

#if DEBUG
extension FlashView {
    static func previewOverlay(frame: NSRect) -> NSView {
        ShutterFlashContentView(frame: frame)
    }
}
#endif
