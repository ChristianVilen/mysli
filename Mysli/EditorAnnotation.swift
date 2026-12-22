import Cocoa

/// Active editing mode in the screenshot editor toolbar.
enum EditorTool: Int, CaseIterable, Equatable {
    case draw
    case arrow
    case rectangle
    case blur
    case crop
    case text

    var symbolName: String {
        switch self {
        case .draw: return "pencil.tip"
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .blur: return "checkerboard.rectangle"
        case .crop: return "crop"
        case .text: return "text.viewfinder"
        }
    }

    var label: String {
        switch self {
        case .draw: return "Draw"
        case .arrow: return "Arrow"
        case .rectangle: return "Rectangle"
        case .blur: return "Pixelate"
        case .crop: return "Crop"
        case .text: return "Select Text"
        }
    }

    var usesColor: Bool {
        switch self {
        case .draw, .arrow, .rectangle: return true
        case .blur, .crop, .text: return false
        }
    }

    var drawsOnCanvas: Bool {
        switch self {
        case .draw, .arrow, .rectangle, .blur: return true
        case .crop, .text: return false
        }
    }
}

/// Compact color palette for Draw, Arrow, and Rectangle annotations.
enum AnnotationColor: CaseIterable, Equatable {
    case red
    case yellow
    case blue
    case black

    /// Fixed sRGB values so on-screen rendering and saved PNGs match across
    /// light and dark appearance.
    var nsColor: NSColor {
        switch self {
        case .red: return NSColor(srgbRed: 0.92, green: 0.22, blue: 0.20, alpha: 1)
        case .yellow: return NSColor(srgbRed: 0.98, green: 0.78, blue: 0.05, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.08, green: 0.48, blue: 0.96, alpha: 1)
        case .black: return NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        }
    }

    var cgColor: CGColor { nsColor.cgColor }

    var label: String {
        switch self {
        case .red: return "Red"
        case .yellow: return "Yellow"
        case .blue: return "Blue"
        case .black: return "Black"
        }
    }
}

/// One undoable edit in `DrawingView`, stored in view coordinates (origin bottom-left).
enum Annotation: Equatable {
    case stroke(points: [CGPoint], color: AnnotationColor)
    case arrow(from: CGPoint, to: CGPoint, color: AnnotationColor)
    case rectangle(CGRect, color: AnnotationColor)
    case blur(CGRect)
}

/// Pure geometry and CoreGraphics rendering shared by `DrawingView.draw(_:)`
/// and `DrawingView.compositeImage(croppedTo:)`.
enum AnnotationRenderer {
    static let baseLineWidth: CGFloat = 3
    static let minimumDragDistance: CGFloat = 2
    static let blurBlockPoints: CGFloat = 10

    struct ArrowGeometry: Equatable {
        let shaftEnd: CGPoint
        let tip: CGPoint
        let leftWing: CGPoint
        let rightWing: CGPoint

        static func compute(from start: CGPoint, to end: CGPoint, lineWidth: CGFloat = baseLineWidth) -> ArrowGeometry? {
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 0.001 else { return nil }

            let angle = atan2(dy, dx)
            let headLength = min(max(lineWidth * 4.5, 12), length * 0.65)
            let wingSpread: CGFloat = 0.48
            let leftWing = CGPoint(
                x: end.x - headLength * cos(angle - wingSpread),
                y: end.y - headLength * sin(angle - wingSpread)
            )
            let rightWing = CGPoint(
                x: end.x - headLength * cos(angle + wingSpread),
                y: end.y - headLength * sin(angle + wingSpread)
            )
            let shaftEnd = CGPoint(
                x: (leftWing.x + rightWing.x) / 2,
                y: (leftWing.y + rightWing.y) / 2
            )
            return ArrowGeometry(shaftEnd: shaftEnd, tip: end, leftWing: leftWing, rightWing: rightWing)
        }
    }

    /// Renders `annotation` in view coordinates into `context`. Callers targeting
    /// a full-resolution bitmap context scale `context` by `(scaleX, scaleY)`
    /// beforehand so vector geometry and pixelated patches match on screen and on disk.
    /// False means that a part the user hid with a blur is still readable.
    @discardableResult
    static func draw(_ annotation: Annotation, in context: CGContext, sourceImage: CGImage?, viewBounds: CGRect) -> Bool {
        switch annotation {
        case .stroke(let points, let color):
            guard let first = points.first else { return true }
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(baseLineWidth)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.beginPath()
            context.move(to: first)
            if points.count == 1 {
                context.addLine(to: first)
            } else {
                for point in points.dropFirst() {
                    context.addLine(to: point)
                }
            }
            context.strokePath()
            context.restoreGState()

        case .arrow(let from, let to, let color):
            guard let geom = ArrowGeometry.compute(from: from, to: to, lineWidth: baseLineWidth) else { return true }
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(baseLineWidth)
            context.setLineCap(.round)
            context.beginPath()
            context.move(to: from)
            context.addLine(to: geom.shaftEnd)
            context.strokePath()

            context.setFillColor(color.cgColor)
            context.beginPath()
            context.move(to: geom.tip)
            context.addLine(to: geom.leftWing)
            context.addLine(to: geom.rightWing)
            context.closePath()
            context.fillPath()
            context.restoreGState()

        case .rectangle(let rect, let color):
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(baseLineWidth)
            context.setLineJoin(.round)
            context.stroke(rect)
            context.restoreGState()

        case .blur(let rect):
            guard let sourceImage, viewBounds.width > 0, viewBounds.height > 0 else { return false }
            let pixelSize = CGSize(width: sourceImage.width, height: sourceImage.height)
            let scaleX = pixelSize.width / viewBounds.width
            let cropRect = DrawingView.pixelRect(for: rect, in: viewBounds, imagePixelSize: pixelSize)
            guard !cropRect.isEmpty else { return true }
            let blockSize = max(4, Int((blurBlockPoints * scaleX).rounded()))
            guard let patch = pixelatedPatch(from: sourceImage, pixelCropRect: cropRect, blockSize: blockSize) else {
                return false
            }
            context.saveGState()
            context.interpolationQuality = .none
            context.draw(patch, in: rect)
            context.restoreGState()
        }
        return true
    }

    /// Downscales `pixelCropRect` (top-left origin, in `source`'s pixel space)
    /// into a coarse mosaic tile image that the caller draws back with `.none`
    /// interpolation.
    static func pixelatedPatch(from source: CGImage, pixelCropRect: CGRect, blockSize: Int) -> CGImage? {
        let imageBounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let clamped = pixelCropRect.intersection(imageBounds)
        guard !clamped.isNull, !clamped.isEmpty,
              let cropped = source.cropping(to: clamped) else { return nil }

        let block = max(2, blockSize)
        let smallW = max(1, Int(ceil(CGFloat(cropped.width) / CGFloat(block))))
        let smallH = max(1, Int(ceil(CGFloat(cropped.height) / CGFloat(block))))

        guard let smallContext = CGContext(
            data: nil,
            width: smallW,
            height: smallH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: source.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        smallContext.interpolationQuality = .medium
        smallContext.draw(cropped, in: CGRect(x: 0, y: 0, width: smallW, height: smallH))
        return smallContext.makeImage()
    }
}
