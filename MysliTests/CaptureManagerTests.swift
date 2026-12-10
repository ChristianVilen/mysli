import XCTest
@testable import Mysli

final class SpyScreenCapture: ScreenCapturing {
    var onCapture: ((CGRect, Set<CGWindowID>) -> Void)?

    func captureScreen(rect: CGRect, excludingWindowIDs: Set<CGWindowID>) async -> CGImage? {
        onCapture?(rect, excludingWindowIDs)
        return MockScreenCapture.make1x1Image()
    }

    func captureWindow(windowID: CGWindowID) async -> CGImage? { nil }
}

final class CaptureManagerTests: XCTestCase {
    var fakeStore: FakeImageStore!

    override func setUp() {
        super.setUp()
        fakeStore = FakeImageStore()
    }

    // MARK: - Coordinate Conversion

    func testCaptureFullScreenFlipsAgainstPrimaryHeight() async throws {
        // A 1000x800 secondary at NS (2000, 0) beside a 2000pt-tall primary:
        // CG y = 2000 - 0 - 800 = 1200, x unchanged.
        var capturedRect: CGRect?
        let spy = SpyScreenCapture()
        spy.onCapture = { rect, _ in capturedRect = rect }
        let manager = CaptureManager(screenCapture: spy, store: fakeStore)

        let result = try await manager.captureFullScreen(screenFrame: CGRect(x: 2000, y: 0, width: 1000, height: 800),
                                                         primaryHeight: 2000,
                                                         excludingWindowIDs: [])

        XCTAssertNotNil(result)
        XCTAssertEqual(fakeStore.storedImages.count, 1)
        XCTAssertNotNil(capturedRect)
        XCTAssertEqual(capturedRect!.origin.x, 2000, accuracy: 0.01)
        XCTAssertEqual(capturedRect!.origin.y, 1200, accuracy: 0.01)
    }

    func testCoordinateConversion() async throws {
        // The capture method converts from NSView (bottom-left origin) to CG (top-left origin)
        // For a screen of height 1000, a rect at y=200 with height=100 should become y=700 in CG coords
        // y_cg = screenHeight - rect.y - rect.height = 1000 - 200 - 100 = 700
        let frame = CGRect(x: 100, y: 0, width: 1440, height: 1000)
        let rect = CGRect(x: 50, y: 200, width: 100, height: 100)

        // We can verify by checking what rect the screen capture receives
        var capturedRect: CGRect?
        let spy = SpyScreenCapture()
        spy.onCapture = { rect, _ in capturedRect = rect }
        let manager = CaptureManager(screenCapture: spy, store: fakeStore)

        let result = try await manager.capture(rect: rect, screenFrame: frame, primaryHeight: 1000, excludingWindowIDs: [])

        XCTAssertNotNil(result)
        XCTAssertNotNil(capturedRect)
        XCTAssertEqual(capturedRect!.origin.x, 150, accuracy: 0.01)
        XCTAssertEqual(capturedRect!.origin.y, 700, accuracy: 0.01)
        XCTAssertEqual(capturedRect!.width, 100, accuracy: 0.01)
        XCTAssertEqual(capturedRect!.height, 100, accuracy: 0.01)
    }

    func testCaptureForwardsExcludedWindowIDs() async throws {
        var receivedExcluded: [Set<CGWindowID>] = []
        let spy = SpyScreenCapture()
        spy.onCapture = { _, excluded in receivedExcluded.append(excluded) }
        let manager = CaptureManager(screenCapture: spy, store: fakeStore)

        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        _ = try await manager.capture(rect: CGRect(x: 10, y: 10, width: 100, height: 100),
                                      screenFrame: frame, primaryHeight: 900,
                                      excludingWindowIDs: [11, 22])
        _ = try await manager.captureFullScreen(screenFrame: frame, primaryHeight: 900,
                                                excludingWindowIDs: [33])

        XCTAssertEqual(receivedExcluded, [[11, 22], [33]])
    }
}
