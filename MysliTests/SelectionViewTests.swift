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

    private func press(keyCode: UInt16) {
        sut.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: 0, context: nil, characters: " ",
                                           charactersIgnoringModifiers: " ", isARepeat: false, keyCode: keyCode)!)
    }

    private func click() {
        sut.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1,
                                             pressure: 0)!)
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
        left.keyDown(with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        )!)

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
        left.keyDown(with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        )!)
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

    func testScreenCaptureClampsSourceRectAndRoundsScaledPixels() {
        let displayFrame = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let overhanging = CGRect(x: 1430, y: -12, width: 310, height: 212)
        XCTAssertEqual(
            SystemScreenCapture.clampedSourceRect(for: overhanging, in: displayFrame),
            CGRect(x: 0, y: 0, width: 300, height: 200)
        )

        let outside = CGRect(x: 100, y: 100, width: 200, height: 200)
        XCTAssertNil(SystemScreenCapture.clampedSourceRect(for: outside, in: displayFrame))

        XCTAssertEqual(SystemScreenCapture.pixelDimension(points: 99.8, scale: 2), 200)
        XCTAssertEqual(SystemScreenCapture.pixelDimension(points: 0.2, scale: 1), 1)
    }
}
