import XCTest
@testable import Mysli

final class TilingLayoutEngineTests: XCTestCase {
    private let engine = TilingLayoutEngine()

    // Non-zero origin mimicking a secondary display to the right of primary.
    private let screen = CGRect(x: 1920, y: 25, width: 1600, height: 975)
    private let otherScreen = CGRect(x: 0, y: 0, width: 1920, height: 955)

    private func makeContext(
        windows: Int,
        stageManager: Bool,
        visibleFrame: CGRect? = nil,
        adjacent: TilingAdjacentScreen? = nil
    ) -> TilingContext {
        TilingContext(
            visibleFrame: visibleFrame ?? screen,
            windowCount: windows,
            stageManagerEnabled: stageManager,
            adjacent: adjacent
        )
    }

    // MARK: - Left / right / vertical half integral math

    func testHalvesOnOddWidthScreenSplitIntegrallyWithNoGapOrOverlap() {
        let oddScreen = CGRect(x: 0, y: 0, width: 1511, height: 982)

        let left = TilingLayoutEngine.halfFrame(.left, of: oddScreen)
        let right = TilingLayoutEngine.halfFrame(.right, of: oddScreen)

        XCTAssertEqual(left, CGRect(x: 0, y: 0, width: 755, height: 982))
        XCTAssertEqual(right, CGRect(x: 755, y: 0, width: 756, height: 982))
    }

    func testVerticalHalvesOnOddHeightScreenSplitIntegrallyWithNoGapOrOverlap() {
        let oddScreen = CGRect(x: 100, y: 25, width: 1511, height: 981)

        let top = TilingLayoutEngine.halfFrame(.up, of: oddScreen)
        let bottom = TilingLayoutEngine.halfFrame(.down, of: oddScreen)

        XCTAssertEqual(bottom, CGRect(x: 100, y: 25, width: 1511, height: 490))
        XCTAssertEqual(top, CGRect(x: 100, y: 515, width: 1511, height: 491))
    }

    // MARK: - Work area / Stage Manager math

    func testWorkAreaStageLayoutIntegralMathWhenStageManagerOnWithMultipleWindows() {
        let context = makeContext(windows: 2, stageManager: true)

        // screen = (x:1920, y:25, w:1600, h:975):
        // leftInset = round(0.07 * 1600) = 112 -> x = 2032
        // edgeInset = round(0.01 * 975) = 10 -> y = 35
        // width = 1600 - 112 - 10 = 1478, height = 975 - 20 = 955
        XCTAssertEqual(engine.workArea(in: context), CGRect(x: 2032, y: 35, width: 1478, height: 955))
    }

    func testWorkAreaFillsScreenWithOneWindowOrStageManagerOff() {
        XCTAssertEqual(engine.workArea(in: makeContext(windows: 1, stageManager: true)), screen)
        XCTAssertEqual(engine.workArea(in: makeContext(windows: 5, stageManager: false)), screen)
    }

    // MARK: - resolve()

    func testResolveLeftAndRightHalvesMoveWithoutStageManager() {
        let context = makeContext(windows: 2, stageManager: false)
        let current = CGRect(x: 0, y: 0, width: 100, height: 100)

        XCTAssertEqual(
            engine.resolve(action: .half(.left), currentFrame: current, restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 1920, y: 25, width: 800, height: 975), kind: .half(.left, hopped: false))
        )
        XCTAssertEqual(
            engine.resolve(
                action: .half(.right),
                currentFrame: current,
                restoreState: TilingRestoreState(previousFrame: CGRect(x: 1, y: 1, width: 1, height: 1), achievedFrame: current),
                lastHalf: nil,
                context: context
            ),
            .move(to: CGRect(x: 2720, y: 25, width: 800, height: 975), kind: .half(.right, hopped: false))
        )
    }

    func testResolveHalvesRespectStageManagerWorkspaceWithTouchingEdges() {
        let context = makeContext(windows: 2, stageManager: true)
        let current = CGRect(x: 0, y: 0, width: 100, height: 100)

        // Stage Manager work area for screen = (2032, 35, 1478, 955).
        XCTAssertEqual(
            engine.resolve(action: .half(.left), currentFrame: current, restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 2032, y: 35, width: 739, height: 955), kind: .half(.left, hopped: false))
        )
        XCTAssertEqual(
            engine.resolve(action: .half(.right), currentFrame: current, restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 2771, y: 35, width: 739, height: 955), kind: .half(.right, hopped: false))
        )
        XCTAssertEqual(
            engine.resolve(action: .half(.down), currentFrame: current, restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 2032, y: 35, width: 1478, height: 477), kind: .half(.down, hopped: false))
        )
        XCTAssertEqual(
            engine.resolve(action: .half(.up), currentFrame: current, restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 2032, y: 512, width: 1478, height: 478), kind: .half(.up, hopped: false))
        )
    }

    func testResolveHopUsesAdjacentScreenStageManagerWorkspace() {
        let context = makeContext(
            windows: 2,
            stageManager: true,
            adjacent: TilingAdjacentScreen(visibleFrame: otherScreen, windowCount: 2)
        )
        // Current window is on screen's Stage Manager right half: (2771, 35, 739, 955).
        let currentRight = CGRect(x: 2771, y: 35, width: 739, height: 955)

        // otherScreen = (0, 0, 1920, 955):
        // leftInset = round(0.07 * 1920) = 134, edgeInset = round(0.01 * 955) = 10
        // workArea = (134, 10, 1776, 935) -> left half = (134, 10, 888, 935).
        let result = engine.resolve(action: .half(.right), currentFrame: currentRight, restoreState: nil, lastHalf: nil, context: context)
        XCTAssertEqual(result, .move(to: CGRect(x: 134, y: 10, width: 888, height: 935), kind: .half(.left, hopped: true)))
    }

    func testResolveMaximizeWithinToleranceRestoresAndToleranceBoundaryIsTwoPoints() {
        let context = makeContext(windows: 1, stageManager: false)
        let target = screen
        let saved = CGRect(x: 500, y: 500, width: 400, height: 400)

        func resolve(offBy offset: CGFloat, restoreState: TilingRestoreState?) -> TilingResolution? {
            engine.resolve(
                action: .maximize,
                currentFrame: CGRect(x: target.minX + offset, y: target.minY, width: target.width, height: target.height),
                restoreState: restoreState,
                lastHalf: nil,
                context: context
            )
        }

        let restore = TilingRestoreState(previousFrame: saved, achievedFrame: target)
        XCTAssertEqual(resolve(offBy: 2.0, restoreState: restore), .restore(to: saved))
        XCTAssertEqual(resolve(offBy: 2.1, restoreState: restore), .move(to: target, kind: .maximize))
        XCTAssertNil(resolve(offBy: 1.0, restoreState: nil))
    }

    // MARK: - resolve() cross-bezel screen hop

    func testResolveRightAndLeftHalfStepAcrossBezelWithinTwoPointTolerance() {
        let context = makeContext(
            windows: 2,
            stageManager: false,
            adjacent: TilingAdjacentScreen(visibleFrame: otherScreen, windowCount: 2)
        )

        XCTAssertEqual(
            engine.resolve(action: .half(.right), currentFrame: CGRect(x: 2720, y: 25, width: 800, height: 975), restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 0, y: 0, width: 960, height: 955), kind: .half(.left, hopped: true))
        )
        // Off by 2pt on each component -> still hops.
        XCTAssertEqual(
            engine.resolve(action: .half(.left), currentFrame: CGRect(x: 1921, y: 24, width: 802, height: 973), restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 960, y: 0, width: 960, height: 955), kind: .half(.right, hopped: true))
        )
        // Just over 2pt -> tiles on current screen instead of hopping.
        XCTAssertEqual(
            engine.resolve(action: .half(.left), currentFrame: CGRect(x: 1922.1, y: 25, width: 800, height: 975), restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 1920, y: 25, width: 800, height: 975), kind: .half(.left, hopped: false))
        )
    }

    func testResolveLeftHalfWhenAlreadyAtLeftHalfWithoutAdjacentScreenIsNoOp() {
        let context = makeContext(windows: 2, stageManager: false)
        let current = CGRect(x: 1920, y: 25, width: 800, height: 975)

        XCTAssertNil(engine.resolve(action: .half(.left), currentFrame: current, restoreState: nil, lastHalf: nil, context: context))
    }

    func testResolveHalfHopsUsingLastHalfForGridAppAndRefitsWhenWorkAreaChanges() {
        let noStageContext = makeContext(
            windows: 1,
            stageManager: true,
            adjacent: TilingAdjacentScreen(visibleFrame: otherScreen, windowCount: 2)
        )
        let idealRight = CGRect(x: 2720, y: 25, width: 800, height: 975)
        let snapped = CGRect(x: 2720, y: 43, width: 792, height: 957)
        let lastHalf = TilingHalfState(direction: .right, requestedTarget: idealRight, achievedFrame: snapped)

        // Same work area -> hops to adjacent screen's left half.
        XCTAssertEqual(
            engine.resolve(action: .half(.right), currentFrame: snapped, restoreState: nil, lastHalf: lastHalf, context: noStageContext),
            .move(to: CGRect(x: 134, y: 10, width: 888, height: 935), kind: .half(.left, hopped: true))
        )

        // Pressing the opposite direction tiles left on the same screen instead of hopping.
        XCTAssertEqual(
            engine.resolve(action: .half(.left), currentFrame: snapped, restoreState: nil, lastHalf: lastHalf, context: noStageContext),
            .move(to: CGRect(x: 1920, y: 25, width: 800, height: 975), kind: .half(.left, hopped: false))
        )

        // A second app opens so Stage Manager's strip appears -> work area changed, so pressing Right
        // refits onto the current screen's Stage Manager right half instead of hopping away.
        let stageContext = makeContext(
            windows: 2,
            stageManager: true,
            adjacent: TilingAdjacentScreen(visibleFrame: otherScreen, windowCount: 2)
        )
        XCTAssertEqual(
            engine.resolve(action: .half(.right), currentFrame: snapped, restoreState: nil, lastHalf: lastHalf, context: stageContext),
            .move(to: CGRect(x: 2771, y: 35, width: 739, height: 955), kind: .half(.right, hopped: false))
        )
    }

    func testResolveVerticalHalvesStepAcrossBezelToOppositeHalf() {
        let upperContext = makeContext(
            windows: 2,
            stageManager: false,
            adjacent: TilingAdjacentScreen(visibleFrame: CGRect(x: 1920, y: 1000, width: 1600, height: 1000), windowCount: 2)
        )
        XCTAssertEqual(
            engine.resolve(action: .half(.up), currentFrame: CGRect(x: 1920, y: 512, width: 1600, height: 488), restoreState: nil, lastHalf: nil, context: upperContext),
            .move(to: CGRect(x: 1920, y: 1000, width: 1600, height: 500), kind: .half(.down, hopped: true))
        )

        let lowerContext = makeContext(
            windows: 2,
            stageManager: false,
            adjacent: TilingAdjacentScreen(visibleFrame: CGRect(x: 1920, y: -900, width: 1600, height: 875), windowCount: 2)
        )
        XCTAssertEqual(
            engine.resolve(action: .half(.down), currentFrame: CGRect(x: 1920, y: 25, width: 1600, height: 487), restoreState: nil, lastHalf: nil, context: lowerContext),
            .move(to: CGRect(x: 1920, y: -463, width: 1600, height: 438), kind: .half(.up, hopped: true))
        )
    }

    // MARK: - resolve() center

    func testResolveCenterCentersWithinWorkAreaSkipsNoOpAndKeepsTitleBarBelowMenuBar() {
        let context = makeContext(windows: 1, stageManager: false)
        // screen = (x:1920, y:25, w:1600, h:975) -> midX 2720, midY 512.5 -> round(362.5) = 363.
        let centered = CGRect(x: 2520, y: 363, width: 400, height: 300)
        XCTAssertEqual(
            engine.resolve(action: .center, currentFrame: CGRect(x: 2000, y: 100, width: 400, height: 300), restoreState: nil, lastHalf: nil, context: context),
            .move(to: centered, kind: .center)
        )
        XCTAssertNil(engine.resolve(action: .center, currentFrame: centered, restoreState: nil, lastHalf: nil, context: context))

        // Oversized window keeps top edge at <= screen.maxY (1000).
        XCTAssertEqual(
            engine.resolve(action: .center, currentFrame: CGRect(x: 2000, y: 100, width: 800, height: 1200), restoreState: nil, lastHalf: nil, context: context),
            .move(to: CGRect(x: 2320, y: -200, width: 800, height: 1200), kind: .center)
        )
    }

    func testResolveCenterSkipsMaximizeSizedStageManagerAndSnappedMaximizedWindows() {
        let context = makeContext(windows: 1, stageManager: false)
        XCTAssertNil(
            engine.resolve(
                action: .center,
                currentFrame: CGRect(x: 2000, y: 100, width: screen.width - 2, height: screen.height + 1.5),
                restoreState: nil,
                lastHalf: nil,
                context: context
            )
        )

        let stageContext = makeContext(windows: 2, stageManager: true)
        XCTAssertNil(
            engine.resolve(
                action: .center,
                currentFrame: CGRect(x: 100, y: 100, width: 1478, height: 955),
                restoreState: nil,
                lastHalf: nil,
                context: stageContext
            )
        )

        let snappedMax = CGRect(x: screen.minX, y: screen.minY + 18, width: screen.width - 10, height: screen.height - 18)
        let restore = TilingRestoreState(previousFrame: CGRect(x: 2100, y: 200, width: 600, height: 500), achievedFrame: snappedMax)
        XCTAssertNil(engine.resolve(action: .center, currentFrame: snappedMax, restoreState: restore, lastHalf: nil, context: context))
    }

    func testResolveMaximizeWithinToleranceOfSnappedAchievedFrameRestores() {
        let context = makeContext(windows: 1, stageManager: false)
        let achieved = CGRect(x: screen.minX + 20, y: screen.minY, width: screen.width - 20, height: screen.height)
        let saved = CGRect(x: 500, y: 500, width: 400, height: 400)

        let result = engine.resolve(
            action: .maximize,
            currentFrame: achieved,
            restoreState: TilingRestoreState(previousFrame: saved, achievedFrame: achieved),
            lastHalf: nil,
            context: context
        )
        XCTAssertEqual(result, .restore(to: saved))
    }
}
