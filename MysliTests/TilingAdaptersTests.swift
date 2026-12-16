import XCTest
@testable import Mysli

final class TilingAdaptersTests: XCTestCase {

    // MARK: - TilingScreenRules.windowCount(on:windows:)

    private let screen = CGRect(x: 0, y: 0, width: 1000, height: 1000)

    private func window(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, ownerName: String = "SomeApp") -> WindowInfo {
        WindowInfo(windowID: 1, frame: CGRect(x: x, y: y, width: width, height: height), ownerName: ownerName, layer: 0)
    }

    func testWindowMostlyOnNeighboringScreenDoesNotCount() {
        let windows = [window(x: 800, y: 0, width: 800, height: 1000)]
        XCTAssertEqual(TilingScreenRules.windowCount(on: screen, windows: windows), 0)
    }

    func testWindowAtExactlyFiftyPercentBoundaryCounts() {
        let windows = [window(x: 900, y: 0, width: 200, height: 1000)]
        XCTAssertEqual(TilingScreenRules.windowCount(on: screen, windows: windows), 1)
    }

    func testWindowManagerOwnedWindowIsExcluded() {
        let windows = [window(x: 100, y: 100, width: 200, height: 200, ownerName: "WindowManager")]
        XCTAssertEqual(TilingScreenRules.windowCount(on: screen, windows: windows), 0)
    }

    func testZeroSizeWindowIsExcluded() {
        let windows = [window(x: 100, y: 100, width: 0, height: 0)]
        XCTAssertEqual(TilingScreenRules.windowCount(on: screen, windows: windows), 0)
    }

    // MARK: - TilingScreenRules.adjacentScreenIndex(of:direction:screenFrames:)

    func testAdjacentScreenIndexReturnsNilForSingleScreenOrOutOfRangeIndex() {
        let screenA = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let screenB = CGRect(x: 1000, y: 0, width: 1200, height: 1000)
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .left, screenFrames: [screenA]))
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 5, direction: .left, screenFrames: [screenA, screenB]))
    }

    func testAdjacentScreenIndexOrdersByGeometryNotArrayOrderAndWrapsHorizontally() {
        // Array lists rightmost first: index 0 = right, index 1 = left, index 2 = middle.
        let screens = [
            CGRect(x: 2000, y: 0, width: 1000, height: 1000),
            CGRect(x: 0, y: 0, width: 1000, height: 1000),
            CGRect(x: 1000, y: 0, width: 1000, height: 1000)
        ]
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 2, direction: .right, screenFrames: screens), 0)
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 2, direction: .left, screenFrames: screens), 1)
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .right, screenFrames: screens), 1)
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 1, direction: .left, screenFrames: screens), 0)
    }

    func testAdjacentScreenIndexOrdersByGeometryNotArrayOrderAndWrapsVertically() {
        let screens = [
            CGRect(x: 0, y: 1080, width: 1920, height: 1080),  // top (0)
            CGRect(x: 0, y: -900, width: 1440, height: 900),   // bottom (1)
            CGRect(x: 0, y: 0, width: 1920, height: 1080)      // middle (2)
        ]
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 2, direction: .up, screenFrames: screens), 0)
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 2, direction: .down, screenFrames: screens), 1)
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .up, screenFrames: screens), 1)
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 1, direction: .down, screenFrames: screens), 0)
    }

    func testAdjacentScreenIndexSideBySideMonitorsNeverHopVertically() {
        let left27 = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let right27 = CGRect(x: 2560, y: 0, width: 2560, height: 1440)
        let screens = [left27, right27]

        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .up, screenFrames: screens))
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .down, screenFrames: screens))
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 1, direction: .up, screenFrames: screens))
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 1, direction: .down, screenFrames: screens))
    }

    func testAdjacentScreenIndexVerticallyStackedMonitorsNeverHopHorizontally() {
        let lower = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let upper = CGRect(x: -560, y: 900, width: 2560, height: 1440)
        let screens = [lower, upper]

        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .left, screenFrames: screens))
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .right, screenFrames: screens))
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 1, direction: .left, screenFrames: screens))
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 1, direction: .right, screenFrames: screens))
    }

    func testAdjacentScreenIndexLShapedIgnoresSmallCornerOverlapAndIsolatesRowAndColumn() {
        let left27 = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
        let right27 = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        // 99.3% under right27, overlapping left27 by only 10pt at the corner.
        let laptopUnderRight = CGRect(x: -10, y: -982, width: 1512, height: 982)
        let screens = [left27, right27, laptopUnderRight]

        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .right, screenFrames: screens), 1)
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 2, direction: .right, screenFrames: screens))

        // Tiny 10pt overlap must not connect left27 and laptopUnderRight vertically.
        XCTAssertNil(TilingScreenRules.adjacentScreenIndex(of: 0, direction: .down, screenFrames: screens))
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 2, direction: .up, screenFrames: screens), 1)
        XCTAssertEqual(TilingScreenRules.adjacentScreenIndex(of: 1, direction: .down, screenFrames: screens), 2)
    }

    // MARK: - TilingScreenRules.clampedRestoreFrame(_:screens:fallbackVisibleFrame:)

    func testClampedRestoreFrameHonorsFiftyPercentVisibilityBoundaryAndStraddlingFrames() {
        let left27 = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1415)
        )
        let right27 = ScreenGeometry(
            frame: CGRect(x: 2560, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 2560, y: 0, width: 2560, height: 1415)
        )

        // Straddling two displays is 100% visible -> unchanged.
        let straddling = CGRect(x: 2160, y: 200, width: 800, height: 600)
        XCTAssertEqual(
            TilingScreenRules.clampedRestoreFrame(straddling, screens: [left27, right27], fallbackVisibleFrame: left27.visibleFrame),
            straddling
        )

        // Exactly 50% visible on single screen -> unchanged; 49% visible -> clamped inside screen.
        let halfVisible = CGRect(x: 2160, y: 200, width: 800, height: 600)
        XCTAssertEqual(
            TilingScreenRules.clampedRestoreFrame(halfVisible, screens: [left27], fallbackVisibleFrame: left27.visibleFrame),
            halfVisible
        )
        let mostlyOffScreen = CGRect(x: 2168, y: 200, width: 800, height: 600)
        XCTAssertEqual(
            TilingScreenRules.clampedRestoreFrame(mostlyOffScreen, screens: [left27], fallbackVisibleFrame: left27.visibleFrame),
            CGRect(x: 1760, y: 200, width: 800, height: 600)
        )
    }

    func testClampedRestoreFramePullsDisconnectedMonitorFrameOntoFallbackScreen() {
        let remaining = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945)
        )
        let oversizedOffScreen = CGRect(x: 2800, y: 200, width: 1800, height: 1100)
        XCTAssertEqual(
            TilingScreenRules.clampedRestoreFrame(oversizedOffScreen, screens: [remaining], fallbackVisibleFrame: remaining.visibleFrame),
            CGRect(x: 0, y: 0, width: 1512, height: 945)
        )

        let smallOffScreen = CGRect(x: 2800, y: 200, width: 600, height: 400)
        XCTAssertEqual(
            TilingScreenRules.clampedRestoreFrame(smallOffScreen, screens: [remaining], fallbackVisibleFrame: remaining.visibleFrame),
            CGRect(x: 912, y: 200, width: 600, height: 400)
        )
    }

    // MARK: - AccessibilityWindowControl.applyAXFrame

    @MainActor
    func testApplyAXFramePreShrinksBeforeCrossDisplayMoveThenGrowsOnTargetDisplay() {
        var events: [String] = []
        let current = CGRect(x: 0, y: 37, width: 1512, height: 945)
        let target = CGRect(x: 3840, y: 25, width: 1280, height: 1415)
        var simulated = current

        let ops = AXWindowFrameOps(
            isFullScreen: { false },
            isPositionSettable: { true },
            isSizeSettable: { true },
            setPosition: { point in
                events.append("pos(\(Int(point.x)),\(Int(point.y)))")
                simulated.origin = point
            },
            setSize: { size in
                events.append("size(\(Int(size.width)),\(Int(size.height)))")
                simulated.size = size
            },
            readFrame: { simulated }
        )

        let achieved = AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: ops)

        XCTAssertEqual(achieved, target)
        XCTAssertEqual(events, [
            "size(1280,945)",
            "pos(3840,25)",
            "size(1280,1415)"
        ])
    }

    @MainActor
    func testApplyAXFrameShrinkOnlyAvoidsDuplicateSetSizeAndOddOnePointWidthStillResizes() {
        var events: [String] = []
        // Pure shrink (maximized -> right half on another monitor): pre-shrink reaches target size so setSize is sent once.
        let current = CGRect(x: 0, y: 25, width: 2560, height: 1415)
        let target = CGRect(x: 3840, y: 25, width: 1280, height: 1415)
        var simulated = current

        let ops = AXWindowFrameOps(
            isFullScreen: { false },
            isPositionSettable: { true },
            isSizeSettable: { true },
            setPosition: { point in
                events.append("pos(\(Int(point.x)),\(Int(point.y)))")
                simulated.origin = point
            },
            setSize: { size in
                events.append("size(\(Int(size.width)),\(Int(size.height)))")
                simulated.size = size
            },
            readFrame: { simulated }
        )

        XCTAssertEqual(AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: ops), target)
        XCTAssertEqual(events, ["size(1280,1415)", "pos(3840,25)"])

        // Odd-width 1pt difference (755 -> 756) must still send setSize rather than taking the position-only path.
        events.removeAll()
        simulated = CGRect(x: 0, y: 25, width: 755, height: 982)
        let oddRight = CGRect(x: 755, y: 25, width: 756, height: 982)
        XCTAssertEqual(AccessibilityWindowControl.applyAXFrame(target: oddRight, from: simulated, ops: ops), oddRight)
        XCTAssertEqual(events, ["pos(755,25)", "size(756,982)"])
    }

    @MainActor
    func testApplyAXFrameRunsSingleCorrectivePassWhenBothPositionAndSizeDrift() {
        var events: [String] = []
        let current = CGRect(x: 100, y: 100, width: 600, height: 400)
        let target = CGRect(x: 2560, y: 25, width: 1280, height: 1415)
        var simulated = current
        var readCount = 0

        let ops = AXWindowFrameOps(
            isFullScreen: { false },
            isPositionSettable: { true },
            isSizeSettable: { true },
            setPosition: { point in
                events.append("pos(\(Int(point.x)),\(Int(point.y)))")
                simulated.origin = point
            },
            setSize: { size in
                events.append("size(\(Int(size.width)),\(Int(size.height)))")
                simulated.size = size
                if readCount == 0 {
                    simulated.origin.x -= 20
                    simulated.size.height -= 30
                }
            },
            readFrame: {
                readCount += 1
                return simulated
            }
        )

        XCTAssertEqual(AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: ops), target)
        XCTAssertEqual(events, [
            "pos(2560,25)",
            "size(1280,1415)",
            "pos(2560,25)",
            "size(1280,1415)",
            "pos(2560,25)"
        ])
    }

    @MainActor
    func testApplyAXFrameMoveOnlyWorksOnFixedSizeWindowAndCorrectsPositionDrift() {
        var events: [String] = []
        let current = CGRect(x: 100, y: 100, width: 232, height: 322)
        let target = CGRect(x: 2560, y: 25, width: 232, height: 322)
        var simulated = current
        var moveCount = 0

        let fixedSizeOps = AXWindowFrameOps(
            isFullScreen: { false },
            isPositionSettable: { true },
            isSizeSettable: { false },
            setPosition: { point in
                moveCount += 1
                events.append("pos")
                simulated.origin = moveCount == 1 ? CGPoint(x: point.x - 15, y: point.y) : point
            },
            setSize: { _ in events.append("size") },
            readFrame: { simulated }
        )

        XCTAssertEqual(AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: fixedSizeOps), target)
        XCTAssertEqual(events, ["pos", "pos"])
    }

    @MainActor
    func testApplyAXFrameBailsOutWhenFullScreenUnsettableOrReadFails() {
        let current = CGRect(x: 100, y: 100, width: 400, height: 300)
        let target = CGRect(x: 0, y: 25, width: 800, height: 600)

        func makeOps(
            fullScreen: Bool = false,
            posSettable: Bool = true,
            sizeSettable: Bool = true,
            readFrame: @escaping () -> CGRect? = { current }
        ) -> AXWindowFrameOps {
            AXWindowFrameOps(
                isFullScreen: { fullScreen },
                isPositionSettable: { posSettable },
                isSizeSettable: { sizeSettable },
                setPosition: { _ in if fullScreen || !posSettable || !sizeSettable { XCTFail("Unexpected setPosition") } },
                setSize: { _ in if fullScreen || !posSettable || !sizeSettable { XCTFail("Unexpected setSize") } },
                readFrame: readFrame
            )
        }

        XCTAssertNil(AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: makeOps(fullScreen: true)))
        XCTAssertNil(AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: makeOps(posSettable: false)))
        XCTAssertNil(AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: makeOps(sizeSettable: false)))
        XCTAssertNil(AccessibilityWindowControl.applyAXFrame(target: target, from: current, ops: makeOps(readFrame: { nil })))
    }
}
