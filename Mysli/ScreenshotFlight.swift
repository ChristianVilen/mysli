import Cocoa

/// The way of a small picture from a screenshot to the Notes button, in global NS coordinates.
struct ScreenshotFlightPath: Equatable {
    static let maxPictureSide: CGFloat = 200

    /// The picture before it moves.
    let start: CGRect
    let button: CGRect
    /// The control point of the quadratic curve between the two centres.
    let control: CGPoint

    var end: CGPoint { CGPoint(x: button.midX, y: button.midY) }

    /// Nil when no flight may run.
    static func resolve(
        imageSize: CGSize,
        from source: CGRect?,
        to button: CGRect?,
        in screens: [ScreenGeometry],
        reduceMotion: Bool,
        hidesMeetingText: Bool
    ) -> ScreenshotFlightPath? {
        guard !reduceMotion, !hidesMeetingText, let source, let button else { return nil }

        let scale = min(1, source.width / imageSize.width, source.height / imageSize.height,
                        maxPictureSide / max(imageSize.width, imageSize.height))
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let start = CGRect(x: source.midX - size.width / 2, y: source.midY - size.height / 2,
                           width: size.width, height: size.height)

        let frames = screens.map(\.frame)
        // An empty rectangle is on no screen, so this also stops an empty source, button, or picture.
        guard let screenIndex = ScreenCoordinates.bestScreenIndex(for: start, screenFrames: frames),
              screenIndex == ScreenCoordinates.bestScreenIndex(for: button, screenFrames: frames) else { return nil }
        return ScreenshotFlightPath(start: start, button: button,
                                    control: control(from: start, to: button, on: frames[screenIndex]))
    }

    /// The curve bends toward the middle of the display, because both ends are usually near its edge.
    private static func control(from start: CGRect, to button: CGRect, on screen: CGRect) -> CGPoint {
        let dx = button.midX - start.midX
        let dy = button.midY - start.midY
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

/// Lets a small copy of an attached screenshot fly into the Notes button of the meeting controls. The number on the
/// button changes when the picture arrives, or at once when no flight runs.
@MainActor
final class ScreenshotFlights {
    /// Calls `completion` when the picture has arrived. A late call is safe.
    typealias Runner = @MainActor (_ flight: ScreenshotFlightPanel, _ completion: @escaping @MainActor () -> Void) -> Void

    static let limit = 3

    private let controls: MeetingControlsPanel
    private let recorder: MeetingRecorder
    private let screens: Screens
    private let reduceMotion: () -> Bool
    private let run: Runner
    /// The oldest is first.
    private var flights: [ScreenshotFlightPanel] = []

    init(controls: MeetingControlsPanel, recorder: MeetingRecorder, screens: Screens = SystemScreens(),
         reduceMotion: @escaping () -> Bool = { Motion.isReduced },
         run: @escaping Runner = { flight, completion in flight.animate(completion: completion) }) {
        self.controls = controls
        self.recorder = recorder
        self.screens = screens
        self.reduceMotion = reduceMotion
        self.run = run
        controls.onControlsReloaded = { [weak self] in self?.endFlightsThatMayNotShow() }
    }

    /// Call after `image` is in the notes. `sourceFrame` is where the user saw it, in screen coordinates.
    func attached(_ image: NSImage, from sourceFrame: CGRect?) {
        guard let path = ScreenshotFlightPath.resolve(
            imageSize: image.size, from: sourceFrame, to: controls.notesButtonScreenFrame, in: screens.all,
            reduceMotion: reduceMotion(), hidesMeetingText: recorder.hidesMeetingText
        ) else {
            controls.noteAttached()
            return
        }
        if flights.count >= Self.limit { finish(flights[0]) }

        controls.noteAttached(inFlight: true)
        let flight = ScreenshotFlightPanel(image: image, path: path)
        flights.append(flight)
        flight.orderFrontRegardless()
        run(flight) { [weak self, weak flight] in
            if let flight { self?.finish(flight) }
        }
    }

    private func endFlightsThatMayNotShow() {
        guard recorder.hidesMeetingText || controls.notesButtonScreenFrame == nil else { return }
        for flight in flights { finish(flight) }
    }

    private func finish(_ flight: ScreenshotFlightPanel) {
        guard let index = flights.firstIndex(where: { $0 === flight }) else { return }
        flights.remove(at: index)
        flight.removePicture()
        controls.attachmentLanded()
    }
}

/// Covers the whole path and never moves. Only the picture layer inside it moves.
@MainActor
final class ScreenshotFlightPanel: FloatingPanel {
    private enum Layout {
        static let duration: CFTimeInterval = 0.4
        static let liftScale: CGFloat = 1.05
        static let cornerRadius: CGFloat = 6
        static let shadowRadius: CGFloat = 10
        static let shadowOffset = CGSize(width: 0, height: -4)
        static let shadowMargin: CGFloat = 26
    }

    let picture = CALayer()
    private let path: ScreenshotFlightPath

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(image: NSImage, path: ScreenshotFlightPath) {
        self.path = path
        let reach = max(path.start.width, path.start.height) / 2 * Layout.liftScale + Layout.shadowMargin
        super.init(contentRect: path.curve().boundingBoxOfPath.insetBy(dx: -reach, dy: -reach).integral)
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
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
            picture.bounds = CGRect(origin: .zero, size: path.start.size)
            picture.position = CGPoint(x: path.start.midX - frame.minX, y: path.start.midY - frame.minY)
            picture.contentsScale = backingScaleFactor
            picture.contents = Self.smallCopy(of: image, size: path.start.size, scale: backingScaleFactor)
            picture.shadowPath = CGPath(rect: picture.bounds, transform: nil)
            picture.shadowOpacity = 0.3
            picture.shadowRadius = Layout.shadowRadius
            picture.shadowOffset = Layout.shadowOffset
            content.layer?.addSublayer(picture)
        }
    }

    func animate(completion: @escaping @MainActor () -> Void) {
        let endScale = min(1, 0.8 * path.button.height / max(path.start.width, path.start.height))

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
        picture.opacity = 0
        picture.add(flight, forKey: "screenshot.flight")
        CATransaction.commit()
    }

    func removePicture() {
        Motion.withoutAnimation {
            picture.removeAllAnimations()
            picture.contents = nil
            picture.removeFromSuperlayer()
        }
        close()
    }

    /// Has round corners in its pixels, because a layer that clips its corners also clips its shadow.
    private static func smallCopy(of image: NSImage, size: CGSize, scale: CGFloat) -> CGImage? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int((size.width * scale).rounded())),
            pixelsHigh: max(1, Int((size.height * scale).rounded())),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        bitmap.size = size
        let bounds = NSRect(origin: .zero, size: size)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSBezierPath(roundedRect: bounds, xRadius: Layout.cornerRadius, yRadius: Layout.cornerRadius).addClip()
        image.draw(in: bounds)
        return bitmap.cgImage
    }
}
