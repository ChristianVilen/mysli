import Cocoa

/// The way of a small picture to the place where the user finds the thing it shows, in global NS coordinates.
struct FlightPath {
    /// The picture before it moves.
    let start: CGRect
    let target: CGRect
    /// The control point of the quadratic curve between the two centres.
    let control: CGPoint

    var end: CGPoint { CGPoint(x: target.midX, y: target.midY) }

    /// Nil when one of the two is not on a display, or when they are on different ones.
    static func resolve(from start: CGRect?, to target: CGRect?, in screens: [ScreenGeometry]) -> FlightPath? {
        let frames = screens.map(\.frame)
        // An empty rectangle is on no screen.
        guard let start, let target,
              let screenIndex = ScreenCoordinates.bestScreenIndex(for: start, screenFrames: frames),
              screenIndex == ScreenCoordinates.bestScreenIndex(for: target, screenFrames: frames) else { return nil }
        return FlightPath(start: start, target: target, control: control(from: start, to: target, on: frames[screenIndex]))
    }

    /// The curve bends toward the middle of the display, because both ends are usually near its edge.
    private static func control(from start: CGRect, to target: CGRect, on screen: CGRect) -> CGPoint {
        let dx = target.midX - start.midX
        let dy = target.midY - start.midY
        let middle = CGPoint(x: start.midX + dx / 2, y: start.midY + dy / 2)
        let bend: CGFloat = 0.2
        let sides = [CGPoint(x: middle.x - dy * bend, y: middle.y + dx * bend),
                     CGPoint(x: middle.x + dy * bend, y: middle.y - dx * bend)]
        func distanceToMiddle(_ point: CGPoint) -> CGFloat { hypot(point.x - screen.midX, point.y - screen.midY) }
        return distanceToMiddle(sides[0]) < distanceToMiddle(sides[1]) ? sides[0] : sides[1]
    }

    func curve(relativeTo origin: CGPoint = .zero) -> CGPath {
        let path = CGMutablePath()
        let toLocal = CGAffineTransform(translationX: -origin.x, y: -origin.y)
        path.move(to: CGPoint(x: start.midX, y: start.midY), transform: toLocal)
        path.addQuadCurve(to: end, control: control, transform: toLocal)
        return path
    }
}

/// Covers the whole path and never moves. Only the carrier inside it moves, with the picture and its shadow.
@MainActor
final class FlightPanel: FloatingPanel {
    /// Calls `completion` when the picture has arrived. A late call is safe.
    typealias Runner = @MainActor (_ flight: FlightPanel, _ completion: @escaping @MainActor () -> Void) -> Void

    private enum Layout {
        static let duration: CFTimeInterval = 0.4
        static let liftScale: CGFloat = 1.05
        static let shadowRadius: CGFloat = 10
        static let shadowOffset = CGSize(width: 0, height: -4)
        static let shadowMargin: CGFloat = 26
    }

    let path: FlightPath
    let picture: NSView
    /// Has no size, because AppKit puts the anchor point of its layer at the origin. So the layer moves and scales
    /// about the centre of the picture.
    private let carrier = NSView()

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// `picture` gets the size of the start of `path`.
    init(carrying picture: NSView, along path: FlightPath, cornerRadius: CGFloat, level: NSWindow.Level) {
        self.path = path
        self.picture = picture
        let reach = max(path.start.width, path.start.height) / 2 * Layout.liftScale + Layout.shadowMargin
        super.init(contentRect: path.curve().boundingBoxOfPath.insetBy(dx: -reach, dy: -reach).integral)
        self.level = level
        hasShadow = false
        ignoresMouseEvents = true
        // The default lets AppKit fade a panel out, and the picture must go at once.
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        setAccessibilityElement(false)

        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.wantsLayer = true
        contentView = content
        Motion.withoutAnimation {
            carrier.wantsLayer = true
            carrier.setFrameOrigin(CGPoint(x: path.start.midX - frame.minX, y: path.start.midY - frame.minY))
            content.addSubview(carrier)
            picture.frame = CGRect(origin: CGPoint(x: -path.start.width / 2, y: -path.start.height / 2), size: path.start.size)
            carrier.layer?.addSublayer(Self.shadow(around: picture.frame, cornerRadius: cornerRadius))
            carrier.addSubview(picture)
        }
    }

    /// A shadow only outside the shape, because glass shows what is behind it.
    private static func shadow(around frame: CGRect, cornerRadius: CGFloat) -> CALayer {
        let shadow = CALayer()
        shadow.frame = frame
        // `CGPath(roundedRect:)` stops the app when a very flat picture has no room for the radius.
        let shape = NSBezierPath(roundedRect: shadow.bounds, xRadius: cornerRadius, yRadius: cornerRadius)
        shadow.shadowPath = shape.cgPath
        shadow.shadowOpacity = 0.3
        shadow.shadowRadius = Layout.shadowRadius
        shadow.shadowOffset = Layout.shadowOffset

        let outside = NSBezierPath(rect: shadow.bounds.insetBy(dx: -Layout.shadowMargin, dy: -Layout.shadowMargin))
        outside.append(shape)
        let mask = CAShapeLayer()
        mask.path = outside.cgPath
        mask.fillRule = .evenOdd
        shadow.mask = mask
        return shadow
    }

    static func runAnimation(of flight: FlightPanel, completion: @escaping @MainActor () -> Void) {
        flight.animate(completion: completion)
    }

    func animate(completion: @escaping @MainActor () -> Void) {
        let endScale = min(1, 0.8 * path.target.height / max(path.start.width, path.start.height))

        let position = CAKeyframeAnimation(keyPath: "position")
        position.path = path.curve(relativeTo: frame.origin)
        position.timingFunction = Motion.easeInOut

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [1, Layout.liftScale, endScale]
        scale.keyTimes = [0, 0.25, 1]
        scale.timingFunctions = [Motion.easeOut, CAMediaTimingFunction(name: .easeInEaseOut)]

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [1, 1, 0]
        opacity.keyTimes = [0, 0.7, 1]

        let flight = CAAnimationGroup()
        flight.animations = [position, scale, opacity]
        flight.duration = Layout.duration

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion() } }
        // The completion can come a frame after the animation ends, and the picture must not show again in that frame.
        carrier.alphaValue = 0
        carrier.layer?.add(flight, forKey: "flight")
        CATransaction.commit()
    }

    func removePicture() {
        Motion.withoutAnimation { carrier.removeFromSuperview() }
        close()
    }
}
