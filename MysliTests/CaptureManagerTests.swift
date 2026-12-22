import XCTest
@testable import Mysli

final class SpyScreenCapture: ScreenCapturing {
    var onCapture: ((CGRect, Set<CGWindowID>) -> Void)?

    func captureScreenImages(rects: [CGRect], excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?] {
        rects.map { rect in
            onCapture?(rect, excludingWindowIDs)
            return CapturedImage(cgImage: MockScreenCapture.make1x1Image())
        }
    }

    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage? { nil }
}

final class BatchSpyScreenCapture: ScreenCapturing {
    var onCaptureBatch: (([CGRect], Set<CGWindowID>) -> [CapturedImage?])?

    func captureScreenImages(rects: [CGRect], excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?] {
        onCaptureBatch?(rects, excludingWindowIDs) ?? []
    }

    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage? { nil }
}

/// Holds each request until the test finishes `requests`.
final class UnansweredScreenCapture: ScreenCapturing {
    let requests = AsyncStream.makeStream(of: Void.self)

    func captureScreenImages(rects: [CGRect], excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?] {
        for await _ in requests.stream {}
        return []
    }

    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage? {
        for await _ in requests.stream {}
        return nil
    }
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

    // MARK: - Freeze and Crop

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

    func testACaptureThatMacOSNeverAnswersThrowsAtTheTimeLimit() async {
        let unanswered = UnansweredScreenCapture()
        defer { unanswered.requests.continuation.finish() }
        let manager = CaptureManager(screenCapture: unanswered, store: fakeStore, waitForTimeLimit: {})

        do {
            _ = try await manager.captureWindow(windowID: 1)
            XCTFail("The capture returned without an answer from macOS")
        } catch {
            XCTAssertTrue(error is CaptureTimedOut)
        }
    }

    func testFreezeFlipsAllScreenFramesAndDoesNotStore() async throws {
        var batchCalls = 0
        var capturedRects: [CGRect] = []
        var capturedExcluded: Set<CGWindowID>?
        let spy = BatchSpyScreenCapture()
        let firstImage = CapturedImage(cgImage: MockScreenCapture.makeImage(width: 10, height: 10), pointScale: 2)
        spy.onCaptureBatch = { rects, excluded in
            batchCalls += 1
            capturedRects = rects
            capturedExcluded = excluded
            return [firstImage, nil]
        }
        let manager = CaptureManager(screenCapture: spy, store: fakeStore)
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)

        let frozen = try await manager.freeze(
            screenFrames: [primary, secondary],
            primaryHeight: 900,
            excludingWindowIDs: [77, 88]
        )

        XCTAssertEqual(batchCalls, 1)
        XCTAssertEqual(capturedRects, [
            CGRect(x: 0, y: 0, width: 1440, height: 900),
            CGRect(x: 1440, y: -180, width: 1920, height: 1080),
        ])
        XCTAssertEqual(capturedExcluded, [77, 88])
        XCTAssertEqual(frozen.count, 2)
        XCTAssertTrue(frozen[0]?.cgImage === firstImage.cgImage)
        XCTAssertNil(frozen[1])
        XCTAssertTrue(fakeStore.storedImages.isEmpty)
    }

    func testCaptureFromFrozenCropsQuadrantOnSecondaryOriginAndPreservesPointScale() async throws {
        let frozen = CapturedImage(cgImage: MockScreenCapture.makeQuadrantImage(width: 200, height: 100), pointScale: 2)

        let manager = CaptureManager(screenCapture: SpyScreenCapture(), store: fakeStore)
        // Select the top-right green quadrant in view-local coords on a secondary display.
        let result = try await manager.capture(
            rect: CGRect(x: 50, y: 25, width: 50, height: 25),
            from: frozen,
            screenFrame: CGRect(x: 1440, y: -180, width: 100, height: 50)
        )

        XCTAssertNotNil(result)
        XCTAssertEqual(fakeStore.storedPointScales, [2])
        let storedCG = try XCTUnwrap(fakeStore.storedImages.first)
        XCTAssertEqual(storedCG.width, 100)
        XCTAssertEqual(storedCG.height, 50)

        let rep = NSBitmapImageRep(cgImage: storedCG)
        let pixel = try XCTUnwrap(rep.colorAt(x: 50, y: 25)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(pixel.redComponent, 0.0, accuracy: 0.02)
        XCTAssertEqual(pixel.greenComponent, 1.0, accuracy: 0.02)
        XCTAssertEqual(pixel.blueComponent, 0.0, accuracy: 0.02)
    }

    func testCaptureFromFrozenReturnsNilWithoutStoringWhenRectIsOutOfBounds() async throws {
        let frozen = CapturedImage(cgImage: MockScreenCapture.makeImage(width: 200, height: 100), pointScale: 2)
        let manager = CaptureManager(screenCapture: SpyScreenCapture(), store: fakeStore)

        let result = try await manager.capture(
            rect: CGRect(x: 500, y: 500, width: 50, height: 25),
            from: frozen,
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 50)
        )

        XCTAssertNil(result)
        XCTAssertTrue(fakeStore.storedImages.isEmpty)
    }
}
