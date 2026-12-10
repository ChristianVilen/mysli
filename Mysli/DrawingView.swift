import Cocoa

class DrawingView: NSView {
    private let image: NSImage
    private lazy var sourceCGImage: CGImage? = image.cgImage(forProposedRect: nil, context: nil, hints: nil)

    private(set) var annotations: [Annotation] = []
    private var activeDrag: ActiveDrag?

    var tool: EditorTool = .draw {
        didSet {
            guard tool != oldValue else { return }
            activeDrag = nil
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    var color: AnnotationColor = .red
    var onAnnotationsChanged: (() -> Void)?

    var canUndo: Bool { !annotations.isEmpty }

    private enum TwoPointKind {
        case arrow(AnnotationColor)
        case rectangle(AnnotationColor)
        case blur
    }

    private enum ActiveDrag {
        case freehand(points: [CGPoint], color: AnnotationColor)
        case twoPoint(TwoPointKind, origin: CGPoint, current: CGPoint)

        var previewAnnotation: Annotation {
            switch self {
            case .freehand(let points, let color):
                return .stroke(points: points, color: color)
            case .twoPoint(.arrow(let color), let origin, let current):
                return .arrow(from: origin, to: current, color: color)
            case .twoPoint(.rectangle(let color), let origin, let current):
                return .rectangle(Self.standardizedRect(from: origin, to: current), color: color)
            case .twoPoint(.blur, let origin, let current):
                return .blur(Self.standardizedRect(from: origin, to: current))
            }
        }

        func committedAnnotation() -> Annotation? {
            let minDrag = AnnotationRenderer.minimumDragDistance
            switch self {
            case .freehand(let points, let color):
                return points.isEmpty ? nil : .stroke(points: points, color: color)
            case .twoPoint(.arrow(let color), let origin, let current):
                guard hypot(current.x - origin.x, current.y - origin.y) >= minDrag else { return nil }
                return .arrow(from: origin, to: current, color: color)
            case .twoPoint(let kind, let origin, let current):
                let rect = Self.standardizedRect(from: origin, to: current)
                guard rect.width >= minDrag && rect.height >= minDrag else { return nil }
                switch kind {
                case .rectangle(let color): return .rectangle(rect, color: color)
                case .blur: return .blur(rect)
                case .arrow: return nil
                }
            }
        }

        private static func standardizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
            CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
        }
    }

    /// Pixel size of the capture. Falls back to the point size when the
    /// image has no bitmap, in which case nothing can be composited anyway.
    var imagePixelSize: CGSize {
        guard let cgImage = sourceCGImage else { return image.size }
        return CGSize(width: cgImage.width, height: cgImage.height)
    }

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    func undo() {
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
        needsDisplay = true
        onAnnotationsChanged?()
    }

    /// Flatten all annotations and blur regions onto the screenshot in a
    /// CGBitmapContext at the source's pixel dimensions, then cut out `rect`
    /// (view points, origin bottom-left) when one is given. Compositing via
    /// NSImage.lockFocus would re-render at the screen's backing scale,
    /// doubling the pixel size.
    func compositeImage(croppedTo rect: CGRect? = nil) -> NSImage {
        guard let cgImage = sourceCGImage,
              bounds.width > 0, bounds.height > 0,
              let context = CGContext(
                data: nil,
                width: cgImage.width,
                height: cgImage.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return image }

        let pixelSize = CGSize(width: cgImage.width, height: cgImage.height)
        context.draw(cgImage, in: CGRect(origin: .zero, size: pixelSize))

        context.saveGState()
        context.scaleBy(x: pixelSize.width / bounds.width, y: pixelSize.height / bounds.height)
        for annotation in annotations {
            AnnotationRenderer.draw(annotation, in: context, sourceImage: cgImage, viewBounds: bounds)
        }
        context.restoreGState()

        guard let composited = context.makeImage() else { return image }
        let output = rect.flatMap {
            composited.cropping(to: Self.pixelRect(for: $0, in: bounds, imagePixelSize: pixelSize))
        } ?? composited
        return NSImage(cgImage: output, size: NSSize(width: output.width, height: output.height))
    }

    /// Map a rect in view points (origin bottom-left, inside `bounds`) to
    /// image pixels (origin top-left, which is what CGImage.cropping expects).
    /// Edges are rounded, not origin and size, so the far edge can't drift
    /// a pixel. The crop overlay uses the same mapping for its size label.
    static func pixelRect(for rect: CGRect, in bounds: CGRect, imagePixelSize: CGSize) -> CGRect {
        let scaleX = imagePixelSize.width / bounds.width
        let scaleY = imagePixelSize.height / bounds.height
        let left = (rect.minX * scaleX).rounded()
        let right = (rect.maxX * scaleX).rounded()
        let top = ((bounds.height - rect.maxY) * scaleY).rounded()
        let bottom = ((bounds.height - rect.minY) * scaleY).rounded()
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    override func resetCursorRects() {
        guard tool != .crop, tool != .text else { return }
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(in: bounds)
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        for annotation in annotations {
            AnnotationRenderer.draw(annotation, in: context, sourceImage: sourceCGImage, viewBounds: bounds)
        }
        if let active = activeDrag {
            let preview = active.previewAnnotation
            AnnotationRenderer.draw(preview, in: context, sourceImage: sourceCGImage, viewBounds: bounds)
            if case .blur(let rect) = preview, rect.width > 0 && rect.height > 0 {
                drawBlurGuide(rect, in: context)
            }
        }
    }

    private func drawBlurGuide(_ rect: CGRect, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(1.5)
        context.stroke(rect)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
        context.setLineDash(phase: 0, lengths: [4, 4])
        context.stroke(rect)
        context.restoreGState()
    }

    // MARK: - Pointer interaction

    override func mouseDown(with event: NSEvent) {
        beginDrag(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        drag(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        endDrag()
    }

    func beginDrag(at point: CGPoint) {
        let clamped = clamp(point)
        switch tool {
        case .draw:
            activeDrag = .freehand(points: [clamped], color: color)
        case .arrow:
            activeDrag = .twoPoint(.arrow(color), origin: clamped, current: clamped)
        case .rectangle:
            activeDrag = .twoPoint(.rectangle(color), origin: clamped, current: clamped)
        case .blur:
            activeDrag = .twoPoint(.blur, origin: clamped, current: clamped)
        case .crop, .text:
            return
        }
        needsDisplay = true
    }

    func drag(to point: CGPoint) {
        guard let active = activeDrag else { return }
        let clamped = clamp(point)
        switch active {
        case .freehand(var points, let color):
            points.append(clamped)
            activeDrag = .freehand(points: points, color: color)
        case .twoPoint(let kind, let origin, _):
            activeDrag = .twoPoint(kind, origin: origin, current: clamped)
        }
        needsDisplay = true
    }

    func endDrag() {
        defer {
            activeDrag = nil
            needsDisplay = true
        }
        guard let committed = activeDrag?.committedAnnotation() else { return }
        annotations.append(committed)
        onAnnotationsChanged?()
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }
}

#if DEBUG
extension DrawingView {
    func addPreviewAnnotation(_ annotation: Annotation) {
        annotations.append(annotation)
        needsDisplay = true
        onAnnotationsChanged?()
    }

    func addPreviewStroke(_ path: NSBezierPath, color: AnnotationColor = .red) {
        let flat = path.flattened
        var points: [CGPoint] = []
        var coords = [NSPoint](repeating: .zero, count: 3)
        for index in 0..<flat.elementCount {
            switch flat.element(at: index, associatedPoints: &coords) {
            case .moveTo, .lineTo:
                points.append(coords[0])
            case .closePath:
                if let first = points.first { points.append(first) }
            default:
                break
            }
        }
        guard !points.isEmpty else { return }
        addPreviewAnnotation(.stroke(points: points, color: color))
    }
}
#endif
