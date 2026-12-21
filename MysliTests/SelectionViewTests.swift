import XCTest
@testable import Mysli

@MainActor
final class SelectionViewTests: XCTestCase {
    private var provider: MockWindowListProvider!
    private var sut: SelectionView!
    private var pointer = NSPoint.zero
    private var selected: [WindowInfo] = []
    private var cancelCount = 0

    override func setUp() {
        super.setUp()
        provider = MockWindowListProvider()
        provider.windows = [WindowInfo(windowID: 7, frame: CGRect(x: 100, y: 100, width: 300, height: 200),
                                       ownerName: "Notes", layer: 0)]
        sut = SelectionView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        sut.windowListProvider = provider
        sut.pointerLocation = { [unowned self] in pointer }
        sut.onWindowSelection = { [unowned self] in selected.append($0) }
        sut.onCancel = { [unowned self] in cancelCount += 1 }
    }

    private func press(keyCode: UInt16, on view: SelectionView? = nil) {
        let target = view ?? sut!
        target.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                              windowNumber: 0, context: nil, characters: " ",
                                              charactersIgnoringModifiers: " ", isARepeat: false, keyCode: keyCode)!)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at location: NSPoint = .zero) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                           windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1,
                           pressure: type == .leftMouseUp ? 0 : 1)!
    }

    private func click(on view: SelectionView? = nil) {
        (view ?? sut!).mouseUp(with: mouseEvent(.leftMouseUp))
    }

    func testSpaceThenClickWithoutMovingSelectsTheWindowUnderThePointer() {
        pointer = NSPoint(x: 150, y: 150)
        press(keyCode: 49)
        click()

        XCTAssertEqual(selected.map(\.windowID), [7])
        XCTAssertEqual(cancelCount, 0)
    }

    func testSpaceThenClickOutsideEveryWindowCancels() {
        pointer = NSPoint(x: 700, y: 500)
        press(keyCode: 49)
        click()

        XCTAssertTrue(selected.isEmpty)
        XCTAssertEqual(cancelCount, 1)
    }

    func testSynchronizedOverlaysShareModeAndRefreshHighlightsAcrossDisplays() {
        provider.windows = [
            WindowInfo(windowID: 7, frame: CGRect(x: 100, y: 100, width: 300, height: 200), ownerName: "Notes", layer: 0),
            WindowInfo(windowID: 9, frame: CGRect(x: 900, y: 120, width: 320, height: 220), ownerName: "Safari", layer: 0),
        ]
        let leftWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        leftWindow.isReleasedWhenClosed = false
        let rightWindow = NSWindow(contentRect: NSRect(x: 800, y: 0, width: 800, height: 600),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        rightWindow.isReleasedWhenClosed = false
        defer {
            leftWindow.close()
            rightWindow.close()
        }

        let left = SelectionView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let right = SelectionView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        left.pointerLocation = { [unowned self] in pointer }
        right.pointerLocation = { [unowned self] in pointer }
        leftWindow.contentView = left
        rightWindow.contentView = right

        SelectionView.synchronize([left, right], windowListProvider: provider)

        pointer = NSPoint(x: 150, y: 150)
        press(keyCode: 49, on: left)

        XCTAssertEqual(left.mode, .windowCapture)
        XCTAssertEqual(right.mode, .windowCapture)
        XCTAssertEqual(provider.callCount, 1)
        XCTAssertEqual(left.highlightedWindow?.windowID, 7)
        XCTAssertEqual(right.highlightedWindow?.windowID, 7)

        // Move pointer across the bezel onto the second monitor's window.
        pointer = NSPoint(x: 950, y: 150)
        right.mouseMoved(with: NSEvent.mouseEvent(
            with: .mouseMoved, location: NSPoint(x: 150, y: 150), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        )!)

        XCTAssertEqual(left.highlightedWindow?.windowID, 9)
        XCTAssertEqual(right.highlightedWindow?.windowID, 9)

        // Toggling Space again returns both displays to selection mode and clears highlights.
        press(keyCode: 49, on: left)
        XCTAssertEqual(left.mode, .selection)
        XCTAssertEqual(right.mode, .selection)
        XCTAssertNil(left.highlightedWindow)
        XCTAssertNil(right.highlightedWindow)
    }

    func testSelectionDragClampsToOverlayBounds() {
        let hostWindow = NSWindow(contentRect: sut.frame, styleMask: .borderless, backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = sut
        defer { hostWindow.close() }

        var capturedRects: [CGRect] = []
        sut.onSelection = { capturedRects.append($0) }

        sut.mouseDown(with: NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: -25, y: 640), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!)
        sut.mouseDragged(with: NSEvent.mouseEvent(
            with: .leftMouseDragged, location: NSPoint(x: 980, y: -40), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!)
        click()

        XCTAssertEqual(capturedRects, [CGRect(x: 0, y: 0, width: 800, height: 600)])
    }

    func testTinyDragCancelsOnMouseUp() {
        let hostWindow = NSWindow(contentRect: sut.frame, styleMask: .borderless, backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = sut
        defer { hostWindow.close() }

        var capturedRects: [CGRect] = []
        sut.onSelection = { capturedRects.append($0) }

        sut.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100)))
        sut.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 101, y: 101)))
        click()

        XCTAssertTrue(capturedRects.isEmpty)
        XCTAssertEqual(cancelCount, 1)
    }

    func testReverseDragNormalizesSelectionRect() {
        let hostWindow = NSWindow(contentRect: sut.frame, styleMask: .borderless, backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = sut
        defer { hostWindow.close() }

        var capturedRects: [CGRect] = []
        sut.onSelection = { capturedRects.append($0) }

        sut.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 300, y: 250)))
        sut.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 100, y: 50)))
        XCTAssertEqual(sut.selectionRect, NSRect(x: 100, y: 50, width: 200, height: 200))
        click()

        XCTAssertEqual(capturedRects, [CGRect(x: 100, y: 50, width: 200, height: 200)])
        XCTAssertEqual(cancelCount, 0)
    }

    func testApplyModeWindowCaptureMidDragClearsDragState() {
        let hostWindow = NSWindow(contentRect: sut.frame, styleMask: .borderless, backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = sut
        defer { hostWindow.close() }

        sut.mouseDown(with: mouseEvent(.leftMouseDown, at: NSPoint(x: 50, y: 50)))
        sut.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 200, y: 180)))
        XCTAssertFalse(sut.selectionBorderLayer.isHidden)
        XCTAssertFalse(sut.sizeLabelLayer.isHidden)

        sut.applyMode(.windowCapture, windows: [])
        XCTAssertEqual(sut.selectionRect, .zero)
        XCTAssertTrue(sut.selectionBorderLayer.isHidden)
        XCTAssertTrue(sut.sizeLabelLayer.isHidden)

        sut.applyMode(.selection, windows: [])
        sut.mouseDragged(with: mouseEvent(.leftMouseDragged, at: NSPoint(x: 300, y: 240)))
        XCTAssertEqual(sut.selectionRect, .zero)
        XCTAssertTrue(sut.selectionBorderLayer.isHidden)
        XCTAssertTrue(sut.sizeLabelLayer.isHidden)
    }

    func testDrawWithBackdropShowsAlignedUndimmedSelectionAndDimmedSurroundings() throws {
        let view = SelectionView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        view.backdrop = MockScreenCapture.makeQuadrantImage(width: 100, height: 100)
        // Select inside the top-right (green) quadrant in NS bottom-left coordinates.
        view.showPreviewSelection(NSRect(x: 55, y: 55, width: 40, height: 40))

        let bitmap = try render(view)
        // NSBitmapImageRep.colorAt(x:y:) uses top-left origin:
        // (75, 25) is inside top-right selection (NS y=75); (25, 25) is top-left (red); (25, 75) is bottom-left (blue).
        let inside = try XCTUnwrap(bitmap.colorAt(x: 75, y: 25)?.usingColorSpace(.deviceRGB))
        let topLeft = try XCTUnwrap(bitmap.colorAt(x: 25, y: 25)?.usingColorSpace(.deviceRGB))
        let bottomLeft = try XCTUnwrap(bitmap.colorAt(x: 25, y: 75)?.usingColorSpace(.deviceRGB))

        XCTAssertEqual(inside.redComponent, 0.0, accuracy: 0.05)
        XCTAssertEqual(inside.greenComponent, 1.0, accuracy: 0.05)
        XCTAssertEqual(inside.blueComponent, 0.0, accuracy: 0.05)
        XCTAssertEqual(inside.alphaComponent, 1.0, accuracy: 0.05)

        XCTAssertEqual(topLeft.redComponent, 0.7, accuracy: 0.05)
        XCTAssertEqual(topLeft.greenComponent, 0.0, accuracy: 0.05)
        XCTAssertEqual(topLeft.alphaComponent, 1.0, accuracy: 0.05)

        XCTAssertEqual(bottomLeft.redComponent, 0.0, accuracy: 0.05)
        XCTAssertEqual(bottomLeft.blueComponent, 0.7, accuracy: 0.05)
        XCTAssertEqual(bottomLeft.alphaComponent, 1.0, accuracy: 0.05)
    }

    func testDrawWithoutBackdropPunchesClearHoleInsideSelection() throws {
        let view = SelectionView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        view.showPreviewSelection(NSRect(x: 20, y: 30, width: 40, height: 40))

        let bitmap = try render(view)
        let inside = try XCTUnwrap(bitmap.colorAt(x: 40, y: 50)?.usingColorSpace(.deviceRGB))
        let outside = try XCTUnwrap(bitmap.colorAt(x: 5, y: 5)?.usingColorSpace(.deviceRGB))

        XCTAssertEqual(inside.alphaComponent, 0.0, accuracy: 0.05)
        XCTAssertEqual(outside.alphaComponent, 0.3, accuracy: 0.05)
    }

    func testDrawWindowHighlightHidesBackdropForLiveCaptureAndRestoresOnToggleBack() throws {
        let hostWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.appearance = NSAppearance(named: .aqua)
        defer { hostWindow.close() }

        let view = SelectionView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        view.appearance = NSAppearance(named: .aqua)
        view.backdrop = MockScreenCapture.makeImage(width: 100, height: 100, red: 1, green: 0, blue: 0)
        view.pointerLocation = { NSPoint(x: 50, y: 50) }
        hostWindow.contentView = view
        let win = WindowInfo(windowID: 1, frame: CGRect(x: 20, y: 20, width: 60, height: 60), ownerName: "App", layer: 0)
        view.applyMode(.windowCapture, windows: [win])

        let windowModeBitmap = try render(view)
        let insideWindow = try XCTUnwrap(windowModeBitmap.colorAt(x: 50, y: 50)?.usingColorSpace(.deviceRGB))
        let outsideWindow = try XCTUnwrap(windowModeBitmap.colorAt(x: 5, y: 5)?.usingColorSpace(.deviceRGB))
        // 0.3 black dim + 0.2 systemBlue (.sourceOver) -> ~0.44 alpha, no red backdrop beneath.
        XCTAssertEqual(insideWindow.alphaComponent, 0.44, accuracy: 0.05)
        XCTAssertLessThan(insideWindow.redComponent, 0.1)
        XCTAssertGreaterThan(insideWindow.blueComponent, 0.2)
        XCTAssertEqual(outsideWindow.alphaComponent, 0.3, accuracy: 0.05)
        XCTAssertLessThan(outsideWindow.redComponent, 0.05)

        view.applyMode(.selection, windows: [])
        let selectionModeBitmap = try render(view)
        let dimmedBackdrop = try XCTUnwrap(selectionModeBitmap.colorAt(x: 50, y: 50)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(dimmedBackdrop.redComponent, 0.7, accuracy: 0.05)
        XCTAssertEqual(dimmedBackdrop.alphaComponent, 1.0, accuracy: 0.05)
    }

    func testWindowHighlightOffsetsForSecondaryDisplayOriginAndHidesWhenNoWindowMatches() throws {
        // Place off any active screen so hostWindow.screen is nil and frame.origin is used directly.
        let origin = NSPoint(x: 20_000, y: 500)
        let hostWindow = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 100, height: 100)),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.appearance = NSAppearance(named: .aqua)
        defer { hostWindow.close() }

        let view = SelectionView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        view.appearance = NSAppearance(named: .aqua)
        var currentPointer = NSPoint(x: origin.x + 45, y: origin.y + 50)
        view.pointerLocation = { currentPointer }
        hostWindow.contentView = view

        let win = WindowInfo(
            windowID: 12,
            frame: CGRect(x: origin.x + 20, y: origin.y + 30, width: 50, height: 40),
            ownerName: "Notes",
            layer: 0
        )
        view.applyMode(.windowCapture, windows: [win])

        XCTAssertFalse(view.windowHighlightLayer.isHidden)
        XCTAssertEqual(view.windowHighlightLayer.path?.boundingBox, CGRect(x: 20, y: 30, width: 50, height: 40))

        let bitmap = try render(view)
        let inside = try XCTUnwrap(bitmap.colorAt(x: 45, y: 50)?.usingColorSpace(.deviceRGB))
        let outside = try XCTUnwrap(bitmap.colorAt(x: 5, y: 5)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(inside.blueComponent, 0.2)
        XCTAssertLessThan(outside.blueComponent, 0.05)

        currentPointer = NSPoint(x: origin.x + 95, y: origin.y + 95)
        view.refreshWindowHighlight()
        XCTAssertNil(view.highlightedWindow)
        XCTAssertTrue(view.windowHighlightLayer.isHidden)
    }

    func testSizeLabelHasDarkBackingAndClampsInsideBoundsNearBottomLeftEdge() throws {
        let view = SelectionView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        view.backdrop = MockScreenCapture.makeImage(width: 200, height: 120, red: 1, green: 1, blue: 1)
        view.showPreviewSelection(NSRect(x: 2, y: 2, width: 30, height: 40))

        XCTAssertFalse(view.sizeLabelLayer.isHidden)
        let bg = try XCTUnwrap(view.sizeLabelLayer.backgroundColor.flatMap(NSColor.init(cgColor:))?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(bg.alphaComponent, 0.7, accuracy: 0.05)
        XCTAssertLessThan(bg.redComponent, 0.05)

        let labelFrame = view.sizeLabelLayer.frame
        XCTAssertGreaterThanOrEqual(labelFrame.minX, view.bounds.minX)
        XCTAssertLessThanOrEqual(labelFrame.maxX, view.bounds.maxX)
        XCTAssertGreaterThanOrEqual(labelFrame.minY, view.bounds.minY)
        XCTAssertGreaterThan(labelFrame.minY, 2, "label must flip inside selection when there is no room below")
        XCTAssertLessThanOrEqual(labelFrame.maxY, view.bounds.maxY)

        // Verify the dark backing actually composites over the white backdrop inside the padding margin.
        let bitmap = try render(view)
        let sampleX = Int(labelFrame.minX + 1)
        let sampleY = Int(view.bounds.height - labelFrame.midY)
        let backingPixel = try XCTUnwrap(bitmap.colorAt(x: sampleX, y: sampleY)?.usingColorSpace(.deviceRGB))
        XCTAssertLessThan(backingPixel.redComponent, 0.4)
        XCTAssertLessThan(backingPixel.greenComponent, 0.4)
        XCTAssertLessThan(backingPixel.blueComponent, 0.4)
    }

    func testClearingBackdropInWindowCaptureModeReleasesBackdropLayerContents() {
        let view = SelectionView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        view.backdrop = MockScreenCapture.makeImage(width: 20, height: 20)
        XCTAssertNotNil(view.backdropLayer.contents)

        view.applyMode(.windowCapture, windows: [])
        XCTAssertTrue(view.backdropLayer.isHidden)
        XCTAssertNotNil(view.backdropLayer.contents)

        view.backdrop = nil
        XCTAssertNil(view.backdropLayer.contents)
        XCTAssertTrue(view.backdropLayer.isHidden)
    }

    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        let width = Int(view.bounds.width)
        let height = Int(view.bounds.height)
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        view.layoutSubtreeIfNeeded()
        let layer = try XCTUnwrap(view.layer)
        layer.render(in: context.cgContext)
        return rep
    }
}
