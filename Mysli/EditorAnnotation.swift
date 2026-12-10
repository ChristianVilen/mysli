import Cocoa

/// Active editing mode in the screenshot editor toolbar.
enum EditorTool: Int, CaseIterable, Equatable {
    case draw
    case arrow
    case rectangle
    case blur
    case crop

    var symbolName: String {
        switch self {
        case .draw: return "pencil.tip"
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .blur: return "checkerboard.rectangle"
        case .crop: return "crop"
        }
    }

    var label: String {
        switch self {
        case .draw: return "Draw"
        case .arrow: return "Arrow"
        case .rectangle: return "Rectangle"
        case .blur: return "Pixelate"
        case .crop: return "Crop"
        }
    }

    var usesColor: Bool {
        switch self {
        case .draw, .arrow, .rectangle: return true
        case .blur, .crop: return false
        }
    }
}

/// Compact color palette for Draw, Arrow, and Rectangle annotations.
enum AnnotationColor: Int, CaseIterable, Equatable {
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

        static func compute(from start: CGPoint, to end: CGPoint, lineWidth: CGFloat) -> ArrowGeometry? {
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

    static func drawVector(_ annotation: Annotation, in context: CGContext, scaleX: CGFloat, scaleY: CGFloat) {
        let lineWidth = baseLineWidth * scaleX
        switch annotation {
        case .stroke(let points, let color):
            guard let first = points.first else { return }
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.beginPath()
            context.move(to: CGPoint(x: first.x * scaleX, y: first.y * scaleY))
            if points.count == 1 {
                context.addLine(to: CGPoint(x: first.x * scaleX, y: first.y * scaleY))
            } else {
                for point in points.dropFirst() {
                    context.addLine(to: CGPoint(x: point.x * scaleX, y: point.y * scaleY))
                }
            }
            context.strokePath()
            context.restoreGState()

        case .arrow(let from, let to, let color):
            let p1 = CGPoint(x: from.x * scaleX, y: from.y * scaleY)
            let p2 = CGPoint(x: to.x * scaleX, y: to.y * scaleY)
            guard let geom = ArrowGeometry.compute(from: p1, to: p2, lineWidth: lineWidth) else { return }
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.setLineCap(.round)
            context.beginPath()
            context.move(to: p1)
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
            let scaled = CGRect(
                x: rect.minX * scaleX,
                y: rect.minY * scaleY,
                width: rect.width * scaleX,
                height: rect.height * scaleY
            )
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(lineWidth)
            context.setLineJoin(.round)
            context.stroke(scaled)
            context.restoreGState()

        case .blur:
            break
        }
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
