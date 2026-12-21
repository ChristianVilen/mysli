import XCTest
@testable import Mysli

/// ScreenCoordinates owns the app's NS/CG coordinate conversions — the math
/// shared by CG (window list), AX (window control), and screen capture is
/// pinned here.
final class ScreenCoordinatesTests: XCTestCase {

    // MARK: - flipVertical

    func testFlipVerticalHandComputed() {
        // Top-left origin -> bottom-left origin.
        // For primary screen height 1440, a rect at (100, 200, 800, 600)
        // should become (100, 1440-200-600, 800, 600) = (100, 640, 800, 600)
        let rect = CGRect(x: 100, y: 200, width: 800, height: 600)
        let flipped = ScreenCoordinates.flipVertical(rect, primaryScreenHeight: 1440)
        XCTAssertEqual(flipped, CGRect(x: 100, y: 640, width: 800, height: 600))
    }

    func testFlipVerticalIsItsOwnInverse() {
        let rect = CGRect(x: 123, y: 456, width: 789, height: 321)
        let there = ScreenCoordinates.flipVertical(rect, primaryScreenHeight: 1600)
        let back = ScreenCoordinates.flipVertical(there, primaryScreenHeight: 1600)
        XCTAssertEqual(back, rect)
    }

    // MARK: - cgRect(forSelection:)

    func testSelectionRectOnVerticallyOffsetSecondaryFlipsAgainstPrimaryHeight() {
        // Secondary at NS (1920, 100), 600pt tall, beside a 900pt primary.
        // Selection local (100, 50, 200, 100) → global NS y = 150,
        // CG y = 900 - 150 - 100 = 650. Flipping against the screen's own
        // height (the old bug) would give 450.
        let cg = ScreenCoordinates.cgRect(
            forSelection: CGRect(x: 100, y: 50, width: 200, height: 100),
            inScreenFrame: CGRect(x: 1920, y: 100, width: 1600, height: 600),
            primaryHeight: 900
        )
        XCTAssertEqual(cg, CGRect(x: 2020, y: 650, width: 200, height: 100))
    }

    // MARK: - bestScreenIndex(for:screenFrames:)

    private let screenA = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    private let screenB = CGRect(x: 1000, y: 0, width: 1200, height: 1000)

    func testBestScreenIndexPicksScreenWindowIsClearlyOn() {
        let window = CGRect(x: 1100, y: 100, width: 200, height: 200) // fully within screenB
        XCTAssertEqual(ScreenCoordinates.bestScreenIndex(for: window, screenFrames: [screenA, screenB]), 1)
    }

    func testBestScreenIndexPicksScreenWithLargerShareWhenStraddling() {
        // Straddles the x=1000 boundary: 700pt of width on screenA, 100pt on screenB.
        let window = CGRect(x: 700, y: 100, width: 400, height: 200)
        XCTAssertEqual(ScreenCoordinates.bestScreenIndex(for: window, screenFrames: [screenA, screenB]), 0)
    }

    func testBestScreenIndexReturnsNilWhenNoScreenIntersects() {
        let window = CGRect(x: 5000, y: 5000, width: 100, height: 100)
        XCTAssertNil(ScreenCoordinates.bestScreenIndex(for: window, screenFrames: [screenA, screenB]))
    }

    func testBestScreenIndexTiesBreakTowardLowestIndex() {
        let screens = [
            CGRect(x: 0, y: 0, width: 200, height: 200),
            CGRect(x: 200, y: 0, width: 200, height: 200)
        ]
        // Straddles exactly in the middle: 100pt of overlap with each screen.
        let window = CGRect(x: 100, y: 0, width: 200, height: 200)
        XCTAssertEqual(ScreenCoordinates.bestScreenIndex(for: window, screenFrames: screens), 0)
    }

    // MARK: - clampedPixelRect(for:in:imagePixelSize:)

    func testClampedPixelRect1xFlipsVerticalAgainstBoundsHeight() {
        XCTAssertEqual(
            ScreenCoordinates.clampedPixelRect(
                for: CGRect(x: 10, y: 0, width: 100, height: 50),
                in: CGSize(width: 1440, height: 900),
                imagePixelSize: CGSize(width: 1440, height: 900)
            ),
            CGRect(x: 10, y: 850, width: 100, height: 50)
        )

        XCTAssertEqual(
            ScreenCoordinates.clampedPixelRect(
                for: CGRect(x: 20, y: 875, width: 200, height: 25),
                in: CGSize(width: 1440, height: 900),
                imagePixelSize: CGSize(width: 1440, height: 900)
            ),
            CGRect(x: 20, y: 0, width: 200, height: 25)
        )
    }

    func testClampedPixelRect2xAndNonIntegerScaleMapsToImagePixels() {
        // rect: minX=10.2, maxX=110.8, minY=20.4, maxY=70.7 on 1440x900 -> 2880x1800 (@2x)
        // x0=round(20.4)=20, x1=round(221.6)=222 -> width=202
        // yTop=round((900-70.7)*2)=1659, yBottom=round((900-20.4)*2)=1759 -> height=100
        XCTAssertEqual(
            ScreenCoordinates.clampedPixelRect(
                for: CGRect(x: 10.2, y: 20.4, width: 100.6, height: 50.3),
                in: CGSize(width: 1440, height: 900),
                imagePixelSize: CGSize(width: 2880, height: 1800)
            ),
            CGRect(x: 20, y: 1659, width: 202, height: 100)
        )

        // When backing image dimensions differ from an integer scale (e.g. 1.5x scaled display),
        // crop scales by imagePixelSize / boundsSize so it matches what SelectionView displays.
        XCTAssertEqual(
            ScreenCoordinates.clampedPixelRect(
                for: CGRect(x: 100, y: 200, width: 200, height: 100),
                in: CGSize(width: 1000, height: 500),
                imagePixelSize: CGSize(width: 1500, height: 750)
            ),
            CGRect(x: 150, y: 300, width: 300, height: 150)
        )
    }

    func testClampedPixelRectClampsToImageBoundsAndRejectsEmptyOrDegenerateInputs() {
        XCTAssertEqual(
            ScreenCoordinates.clampedPixelRect(
                for: CGRect(x: -10, y: -5, width: 1460, height: 910),
                in: CGSize(width: 1440, height: 900),
                imagePixelSize: CGSize(width: 2880, height: 1800)
            ),
            CGRect(x: 0, y: 0, width: 2880, height: 1800)
        )

        XCTAssertEqual(
            ScreenCoordinates.clampedPixelRect(
                for: CGRect(x: 1400, y: 880, width: 100, height: 50),
                in: CGSize(width: 1440, height: 900),
                imagePixelSize: CGSize(width: 1440, height: 900)
            ),
            CGRect(x: 1400, y: 0, width: 40, height: 20)
        )

        XCTAssertNil(ScreenCoordinates.clampedPixelRect(
            for: CGRect(x: 1500, y: 100, width: 50, height: 50),
            in: CGSize(width: 1440, height: 900),
            imagePixelSize: CGSize(width: 1440, height: 900)
        ))
        XCTAssertNil(ScreenCoordinates.clampedPixelRect(
            for: CGRect(x: 10, y: 10, width: 0, height: 50),
            in: CGSize(width: 1440, height: 900),
            imagePixelSize: CGSize(width: 1440, height: 900)
        ))
        XCTAssertNil(ScreenCoordinates.clampedPixelRect(
            for: CGRect(x: 10.1, y: 10.1, width: 0.2, height: 0.2),
            in: CGSize(width: 1440, height: 900),
            imagePixelSize: CGSize(width: 1440, height: 900)
        ))
        XCTAssertNil(ScreenCoordinates.clampedPixelRect(
            for: CGRect(x: 10, y: 10, width: 50, height: 50),
            in: CGSize(width: 0, height: 900),
            imagePixelSize: CGSize(width: 1440, height: 900)
        ))
    }
}
