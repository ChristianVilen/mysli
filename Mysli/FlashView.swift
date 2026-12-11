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
    let veilLayer = CALayer()
    let edgeLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let root = layer else { return }

        veilLayer.frame = bounds
        veilLayer.backgroundColor = NSColor.white.withAlphaComponent(FlashView.veilOpacity).cgColor
        root.addSublayer(veilLayer)

        edgeLayer.frame = bounds
        edgeLayer.fillColor = nil
        edgeLayer.strokeColor = NSColor.white.withAlphaComponent(FlashView.edgeStrokeOpacity).cgColor
        edgeLayer.lineWidth = FlashView.edgeLineWidth
        edgeLayer.shadowColor = NSColor.white.cgColor
        edgeLayer.shadowRadius = 22
        edgeLayer.shadowOpacity = 0.85
        edgeLayer.shadowOffset = .zero
        let inset = FlashView.edgeLineWidth / 2
        edgeLayer.path = CGPath(rect: bounds.insetBy(dx: inset, dy: inset), transform: nil)
        root.addSublayer(edgeLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func animateShutter(reducedMotion: Bool, duration: CFTimeInterval) {
        guard !reducedMotion else { return }
        let startScale = edgeLayer.scaledAboutCenter(1.012, size: bounds.size)
        let spring = ScreenshotMotion.makeSpring(
            keyPath: "transform",
            from: startScale,
            to: NSValue(caTransform3D: CATransform3DIdentity),
            stiffness: 420,
            damping: 30,
            maxDuration: duration
        )
        edgeLayer.add(spring, forKey: "shutter.edgeScale")
    }
}

#if DEBUG
extension FlashView {
    static func previewOverlay(frame: NSRect) -> NSView {
        ShutterFlashContentView(frame: frame)
    }
}
#endif
