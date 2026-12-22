import XCTest
@testable import Mysli

final class DrawingViewTests: XCTestCase {
    // Regression: compositing via NSImage.lockFocus re-rendered at the
    // screen's backing scale, saving annotated screenshots at 2x resolution.
    func testCompositeImageKeepsSourcePixelDimensions() throws {
        let cg = MockScreenCapture.makeImage(width: 100, height: 80)
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let view = DrawingView(image: image)
        view.frame = NSRect(x: 0, y: 0, width: 50, height: 40)

        let composited = try view.compositeImage().cgImage(forProposedRect: nil, context: nil, hints: nil)

        XCTAssertEqual(composited?.width, 100)
        XCTAssertEqual(composited?.height, 80)
    }

    func testCompositeImageThrowsWhenItCannotDrawTheEdits() {
        // A view without a size stands for each case where no bitmap can be made.
        let cg = MockScreenCapture.makeImage(width: 100, height: 80)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))

        XCTAssertThrowsError(try view.compositeImage())
    }

    func testCompositeImageThrowsWhenTheCropCannotBeCut() {
        let cg = MockScreenCapture.makeImage(width: 100, height: 80)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
        view.frame = NSRect(x: 0, y: 0, width: 50, height: 40)

        XCTAssertThrowsError(try view.compositeImage(croppedTo: CGRect(x: 60, y: 60, width: 10, height: 10)))
    }

    func testCropReturnsTheBoxInSourcePixels() throws {
        // 100x80 px shown at 50x40 pt — 2 px per point. A 20x10 pt box must
        // come back as 40x20 px, cut from the full-resolution composite.
        let cg = MockScreenCapture.makeImage(width: 100, height: 80)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
        view.frame = NSRect(x: 0, y: 0, width: 50, height: 40)

        let cropped = try view.compositeImage(croppedTo: CGRect(x: 10, y: 10, width: 20, height: 10))
            .cgImage(forProposedRect: nil, context: nil, hints: nil)

        XCTAssertEqual(cropped?.width, 40)
        XCTAssertEqual(cropped?.height, 20)
    }

    func testCropKeepsTheSelectedRegionNotItsMirror() throws {
        let cg = makeTwoToneImage()
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
        view.frame = NSRect(x: 0, y: 0, width: 50, height: 40)

        // The top 10 points of the view: the red half
        let cropped = try view.compositeImage(croppedTo: CGRect(x: 0, y: 30, width: 50, height: 10))
            .cgImage(forProposedRect: nil, context: nil, hints: nil)!

        let color = NSBitmapImageRep(cgImage: cropped).colorAt(x: 10, y: 10)!.usingColorSpace(.deviceRGB)!
        XCTAssertEqual(color.redComponent, 1, accuracy: 0.02)
        XCTAssertEqual(color.greenComponent, 0, accuracy: 0.02)
    }

    func testArrowGeometryPointsTowardEndAndStopsShaftAtHeadBase() throws {
        XCTAssertNil(AnnotationRenderer.ArrowGeometry.compute(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10), lineWidth: 3))

        let geom = try XCTUnwrap(AnnotationRenderer.ArrowGeometry.compute(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 100, y: 0),
            lineWidth: 3
        ))
        XCTAssertEqual(geom.tip, CGPoint(x: 100, y: 0))
        XCTAssertLessThan(geom.leftWing.x, geom.tip.x)
        XCTAssertEqual(geom.leftWing.x, geom.rightWing.x, accuracy: 0.001)
        XCTAssertEqual(geom.leftWing.y, -geom.rightWing.y, accuracy: 0.001)
        XCTAssertEqual(geom.shaftEnd.x, geom.leftWing.x, accuracy: 0.001)
        XCTAssertEqual(geom.shaftEnd.y, 0, accuracy: 0.001)
    }

    func testDragLifecyclePushesAllToolsOntoSharedUndoStackAndSkipsTinyDrags() {
        let cg = makeSolidImage(width: 100, height: 80, r: 1, g: 1, b: 1)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: 100, height: 80)))
        view.frame = NSRect(x: 0, y: 0, width: 100, height: 80)

        view.tool = .draw
        view.color = .red
        view.beginDrag(at: CGPoint(x: 5, y: 5))
        view.drag(to: CGPoint(x: 15, y: 15))
        view.endDrag()

        // Degenerate 1pt arrow drag should not push an annotation.
        view.tool = .arrow
        view.color = .blue
        view.beginDrag(at: CGPoint(x: 10, y: 10))
        view.drag(to: CGPoint(x: 11, y: 10))
        view.endDrag()

        view.beginDrag(at: CGPoint(x: 10, y: 10))
        view.drag(to: CGPoint(x: 40, y: 10))
        view.endDrag()

        view.tool = .rectangle
        view.color = .yellow
        view.beginDrag(at: CGPoint(x: 50, y: 50))
        view.drag(to: CGPoint(x: 20, y: 20))
        view.endDrag()

        view.tool = .blur
        view.beginDrag(at: CGPoint(x: 60, y: 10))
        view.drag(to: CGPoint(x: 90, y: 40))
        view.endDrag()

        XCTAssertEqual(view.annotations, [
            .stroke(points: [CGPoint(x: 5, y: 5), CGPoint(x: 15, y: 15)], color: .red),
            .arrow(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 40, y: 10), color: .blue),
            .rectangle(CGRect(x: 20, y: 20, width: 30, height: 30), color: .yellow),
            .blur(CGRect(x: 60, y: 10, width: 30, height: 30)),
        ])

        view.undo()
        XCTAssertEqual(view.annotations.count, 3)
        view.undo()
        XCTAssertEqual(view.annotations.count, 2)
        view.undo()
        XCTAssertEqual(view.annotations.count, 1)
        view.undo()
        XCTAssertTrue(view.annotations.isEmpty)
        XCTAssertFalse(view.canUndo)
    }

    func testCompositeImageBakesColoredArrowAndRectangle() throws {
        let cg = makeSolidImage(width: 100, height: 80, r: 1, g: 1, b: 1)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: 100, height: 80)))
        view.frame = NSRect(x: 0, y: 0, width: 50, height: 40)

        // Blue horizontal arrow at y=10 (view) -> y=20 (CG bottom-up) -> y=60 (NSBitmapImageRep top-down)
        view.tool = .arrow
        view.color = .blue
        view.beginDrag(at: CGPoint(x: 5, y: 10))
        view.drag(to: CGPoint(x: 35, y: 10))
        view.endDrag()

        // Yellow rectangle spanning x: 10..40, y: 20..35 (view)
        view.tool = .rectangle
        view.color = .yellow
        view.beginDrag(at: CGPoint(x: 10, y: 20))
        view.drag(to: CGPoint(x: 40, y: 35))
        view.endDrag()

        let composited = try XCTUnwrap(try view.compositeImage().cgImage(forProposedRect: nil, context: nil, hints: nil))
        let rep = NSBitmapImageRep(cgImage: composited)

        // Midpoint of arrow shaft: view (20, 10) -> pixel top-down (40, 60)
        let arrowPixel = try XCTUnwrap(rep.colorAt(x: 40, y: 60)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(arrowPixel.blueComponent, 0.8)
        XCTAssertLessThan(arrowPixel.redComponent, 0.25)

        // Top edge of rectangle: view (25, 35) -> pixel top-down (50, 10)
        let rectPixel = try XCTUnwrap(rep.colorAt(x: 50, y: 10)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(rectPixel.redComponent, 0.85)
        XCTAssertGreaterThan(rectPixel.greenComponent, 0.65)
        XCTAssertLessThan(rectPixel.blueComponent, 0.2)

        // Untouched corner stays white
        let bgPixel = try XCTUnwrap(rep.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
        XCTAssertEqual(bgPixel.redComponent, 1, accuracy: 0.02)
        XCTAssertEqual(bgPixel.greenComponent, 1, accuracy: 0.02)
        XCTAssertEqual(bgPixel.blueComponent, 1, accuracy: 0.02)
    }

    func testCompositeImagePixelatesOnlySelectedRegionNotItsMirror() throws {
        // 100x80 image of alternating 1px vertical red and green stripes.
        let cg = makeStripedImage(width: 100, height: 80)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: 100, height: 80)))
        view.frame = NSRect(x: 0, y: 0, width: 50, height: 40)

        // Blur the top half (view y: 24..38 -> top-down pixels y: 4..32).
        view.tool = .blur
        view.beginDrag(at: CGPoint(x: 4, y: 24))
        view.drag(to: CGPoint(x: 46, y: 38))
        view.endDrag()

        let composited = try XCTUnwrap(try view.compositeImage().cgImage(forProposedRect: nil, context: nil, hints: nil))
        let rep = NSBitmapImageRep(cgImage: composited)

        // Inside the blurred top region (top-down y=18), alternating red/green stripes blend to olive/brown.
        let blurred = try XCTUnwrap(rep.colorAt(x: 50, y: 18)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(blurred.redComponent, 0.2)
        XCTAssertLessThan(blurred.redComponent, 0.8)
        XCTAssertGreaterThan(blurred.greenComponent, 0.2)
        XCTAssertLessThan(blurred.greenComponent, 0.8)

        // In the unblurred bottom mirror (top-down y=62), stripes stay crisp pure red (even x) and pure green (odd x).
        let unblurredEven = try XCTUnwrap(rep.colorAt(x: 50, y: 62)?.usingColorSpace(.deviceRGB))
        let unblurredOdd = try XCTUnwrap(rep.colorAt(x: 51, y: 62)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(unblurredEven.redComponent, 1, accuracy: 0.02)
        XCTAssertEqual(unblurredEven.greenComponent, 0, accuracy: 0.02)
        XCTAssertEqual(unblurredOdd.redComponent, 0, accuracy: 0.02)
        XCTAssertEqual(unblurredOdd.greenComponent, 1, accuracy: 0.02)
    }

    func testUndoRemovesLastAnnotationFromCompositedOutput() throws {
        let cg = makeSolidImage(width: 100, height: 80, r: 1, g: 1, b: 1)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: 100, height: 80)))
        view.frame = NSRect(x: 0, y: 0, width: 100, height: 80)

        view.tool = .rectangle
        view.color = .red
        view.beginDrag(at: CGPoint(x: 10, y: 10))
        view.drag(to: CGPoint(x: 40, y: 40))
        view.endDrag()

        view.color = .black
        view.beginDrag(at: CGPoint(x: 50, y: 10))
        view.drag(to: CGPoint(x: 80, y: 40))
        view.endDrag()

        view.undo()

        let composited = try XCTUnwrap(try view.compositeImage().cgImage(forProposedRect: nil, context: nil, hints: nil))
        let rep = NSBitmapImageRep(cgImage: composited)

        // First rectangle (red) remains at view (25, 40) -> top-down (25, 40)
        let firstEdge = try XCTUnwrap(rep.colorAt(x: 25, y: 40)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(firstEdge.redComponent, 0.8)
        XCTAssertLessThan(firstEdge.greenComponent, 0.3)

        // Second rectangle (black) was undone -> white at view (65, 40) -> top-down (65, 40)
        let undoneEdge = try XCTUnwrap(rep.colorAt(x: 65, y: 40)?.usingColorSpace(.sRGB))
        XCTAssertEqual(undoneEdge.redComponent, 1, accuracy: 0.02)
        XCTAssertEqual(undoneEdge.greenComponent, 1, accuracy: 0.02)
        XCTAssertEqual(undoneEdge.blueComponent, 1, accuracy: 0.02)
    }

    func testSelectTextToolIgnoresDrags() {
        let cg = makeSolidImage(width: 100, height: 80, r: 1, g: 1, b: 1)
        let view = DrawingView(image: NSImage(cgImage: cg, size: NSSize(width: 100, height: 80)))
        view.frame = NSRect(x: 0, y: 0, width: 100, height: 80)

        view.tool = .text
        view.beginDrag(at: CGPoint(x: 10, y: 10))
        view.drag(to: CGPoint(x: 50, y: 50))
        view.endDrag()

        XCTAssertTrue(view.annotations.isEmpty)
    }

    // MARK: - Private

    /// 100x80 px: top half red, bottom half green. CGContext's y axis points
    /// up, so the fill at y 40...80 is the top of the resulting image.
    private func makeTwoToneImage() -> CGImage {
        let context = CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 40, width: 100, height: 40))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 40))
        return context.makeImage()!
    }

    private func makeSolidImage(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: r, green: g, blue: b, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func makeStripedImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for x in 0..<width {
            if x.isMultiple(of: 2) {
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            } else {
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            }
            context.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        return context.makeImage()!
    }
}
