import XCTest
import ApplicationServices
@testable import Mysli

@MainActor
final class WindowTilingControllerTests: XCTestCase {

    // A stable AXUIElement identity so the controller's saved-frame map sees
    // the "same window" across calls in a test, the same way it would for a
    // single real window being tiled repeatedly.
    private let handleElement = AXUIElementCreateApplication(424_242)

    // Synthetic layout — no real display needed.
    private let screen = ScreenGeometry(
        frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1055)
    )

    private func focusedWindow(frame: CGRect) -> FocusedWindow {
        FocusedWindow(element: handleElement, frame: frame)
    }

    private func makeController(
        _ windowControl: MockWindowControlling,
        screens: [ScreenGeometry]? = nil,
        mainIndex: Int? = 0,
        stageManager: MockStageManagerDetecting? = nil,
        windowList: MockWindowListProvider? = nil,
        snapOutline: TilingSnapOutlining? = nil,
        frameObserver: WindowFrameObserving? = nil,
        now: @escaping () -> Date = Date.init,
        maxTrackedWindows: Int = 64
    ) -> WindowTilingController {
        WindowTilingController(
            windowControl: windowControl,
            stageManager: stageManager ?? MockStageManagerDetecting(),
            windowList: windowList ?? MockWindowListProvider(),
            engine: TilingLayoutEngine(),
            screens: FakeScreens(all: screens ?? [screen], mainIndex: mainIndex),
            snapOutline: snapOutline ?? MockTilingSnapOutlining(),
            frameObserver: frameObserver ?? FakeWindowFrameObserver(),
            now: now,
            maxTrackedWindows: maxTrackedWindows
        )
    }

    // MARK: - Failed move saves nothing

    func testFailedSetFrameDuringMaximizeSavesNothing() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        let idealTarget = screen.visibleFrame
        let originalFrame = CGRect(x: screen.frame.minX + 10, y: screen.frame.minY + 10, width: 300, height: 300)

        // setFrame fails (returns nil, as AccessibilityWindowControl does
        // when the AX call or the re-read fails).
        mock.focusedWindowToReturn = focusedWindow(frame: originalFrame)
        mock.achievedFrameToReturn = nil
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 1)

        // Second press: the window now sits at the ideal target (no restore state
        // was saved on the failed first press), so it must not restore to originalFrame.
        mock.focusedWindowToReturn = focusedWindow(frame: idealTarget)
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 1)
    }

    func testMaximizeThatLeavesTheWindowInPlaceSavesNothing() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        let originalFrame = CGRect(x: screen.frame.minX + 10, y: screen.frame.minY + 10, width: 300, height: 300)

        // The AX writes fail, and the re-read reports the frame that the window never left.
        mock.focusedWindowToReturn = focusedWindow(frame: originalFrame)
        mock.achievedFrameToReturn = originalFrame
        controller.tile(.maximize)
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 2)
        XCTAssertEqual(mock.setFrameCalls[1].frame, screen.visibleFrame)
    }

    // MARK: - Save on success, restore on second press, then clear the entry

    func testEntryIsRemovedAfterRestoreSoThirdPressMaximizesAgain() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        let idealTarget = screen.visibleFrame
        let originalFrame = CGRect(x: screen.frame.minX + 10, y: screen.frame.minY + 10, width: 300, height: 300)
        // Simulates an app that snaps the requested maximize frame to
        // something else (a character-cell grid, say) rather than landing
        // exactly on the ideal target.
        let achievedFrame = CGRect(x: screen.frame.minX + 5, y: screen.frame.minY + 5, width: 400, height: 400)

        mock.focusedWindowToReturn = focusedWindow(frame: originalFrame)
        mock.achievedFrameToReturn = achievedFrame
        controller.tile(.maximize) // move + save

        XCTAssertEqual(mock.setFrameCalls.count, 1)
        XCTAssertEqual(mock.setFrameCalls[0].frame, idealTarget)

        // Second press: the window sits at the achieved frame, not the ideal
        // target, and still restores to the original frame, so the first
        // press recorded both frames. The app keeps a minimum size, so the
        // restore lands larger than asked, and that still counts as a move.
        mock.focusedWindowToReturn = focusedWindow(frame: achievedFrame)
        mock.achievedFrameToReturn = CGRect(origin: originalFrame.origin, size: CGSize(width: 350, height: 350))
        controller.tile(.maximize) // restore, entry removed

        XCTAssertEqual(mock.setFrameCalls.count, 2)
        XCTAssertEqual(mock.setFrameCalls[1].frame, originalFrame)

        // Third press: the window is back at achievedFrame, but the entry
        // was removed by the restore above, so this has to be judged against
        // the ideal target again, not the stale achieved frame, and treated
        // as a fresh maximize.
        mock.focusedWindowToReturn = focusedWindow(frame: achievedFrame)
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 3)
        XCTAssertEqual(mock.setFrameCalls[2].frame, idealTarget)
    }

    // MARK: - Failed restore keeps the entry

    func testFailedRestoreKeepsEntrySoSecondAttemptStillRestores() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        let originalFrame = CGRect(x: screen.frame.minX + 10, y: screen.frame.minY + 10, width: 300, height: 300)
        let achievedFrame = CGRect(x: screen.frame.minX + 5, y: screen.frame.minY + 5, width: 400, height: 400)

        mock.focusedWindowToReturn = focusedWindow(frame: originalFrame)
        mock.achievedFrameToReturn = achievedFrame
        controller.tile(.maximize) // move + save

        // Restore attempt fails (setFrame returns nil, e.g. the AX re-read
        // failed) — the window is still sitting at achievedFrame, unmoved.
        mock.focusedWindowToReturn = focusedWindow(frame: achievedFrame)
        mock.achievedFrameToReturn = nil
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 2)
        XCTAssertEqual(mock.setFrameCalls[1].frame, originalFrame)

        // A second restore attempt, with the window still unmoved and the
        // entry still intact, should try to restore to the same original
        // frame again — not fall back to a fresh maximize, which is what
        // would happen if the failed attempt above had dropped the entry.
        mock.focusedWindowToReturn = focusedWindow(frame: achievedFrame)
        mock.achievedFrameToReturn = originalFrame
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 3)
        XCTAssertEqual(mock.setFrameCalls[2].frame, originalFrame)
    }

    func testRestoreThatLeavesTheWindowInPlaceKeepsEntry() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        let originalFrame = CGRect(x: screen.frame.minX + 10, y: screen.frame.minY + 10, width: 300, height: 300)
        let achievedFrame = CGRect(x: screen.frame.minX + 5, y: screen.frame.minY + 5, width: 400, height: 400)

        mock.focusedWindowToReturn = focusedWindow(frame: originalFrame)
        mock.achievedFrameToReturn = achievedFrame
        controller.tile(.maximize) // move + save

        // The AX writes fail, and the re-read reports the frame that the window never left.
        mock.focusedWindowToReturn = focusedWindow(frame: achievedFrame)
        controller.tile(.maximize)
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 3)
        XCTAssertEqual(mock.setFrameCalls[1].frame, originalFrame)
        XCTAssertEqual(mock.setFrameCalls[2].frame, originalFrame)
    }

    // MARK: - Halves clear maximize restore state

    func testHalfTilingClearsMaximizeRestoreSoSubsequentMaximizeAndCenterWork() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        let original = CGRect(x: 200, y: 200, width: 400, height: 300)
        // Simulate a window whose maximum size is 800x600.
        let cappedMax = CGRect(x: 0, y: 25, width: 800, height: 600)

        mock.focusedWindowToReturn = focusedWindow(frame: original)
        mock.achievedFrameToReturn = cappedMax
        controller.tile(.maximize)

        // Half-tiling clears the saved maximize restore state so returning to the
        // same frame does not trick center into treating the window as maximized.
        mock.focusedWindowToReturn = focusedWindow(frame: cappedMax)
        mock.achievedFrameToReturn = CGRect(x: 960, y: 25, width: 800, height: 600)
        controller.tile(.half(.right))

        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: 960, y: 25, width: 800, height: 600))
        mock.achievedFrameToReturn = cappedMax
        controller.tile(.half(.left))

        mock.focusedWindowToReturn = focusedWindow(frame: cappedMax)
        mock.achievedFrameToReturn = CGRect(x: 560, y: 253, width: 800, height: 600)
        controller.tile(.center)

        XCTAssertEqual(mock.setFrameCalls.count, 4)
        XCTAssertEqual(mock.setFrameCalls[3].frame, CGRect(x: 560, y: 253, width: 800, height: 600))

        // Maximize after half-tiling maximizes fresh rather than restoring.
        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: 560, y: 253, width: 800, height: 600))
        mock.achievedFrameToReturn = screen.visibleFrame
        controller.tile(.maximize)
        XCTAssertEqual(mock.setFrameCalls[4].frame, screen.visibleFrame)
    }

    // MARK: - Multi-display hop wiring

    func testGridSnappingAppHopsAcrossDualMonitorsAndStepsBackCleanly() {
        let left27 = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1415)
        )
        let right27 = ScreenGeometry(
            frame: CGRect(x: 2560, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 2560, y: 0, width: 2560, height: 1415)
        )
        let mock = MockWindowControlling()
        let controller = makeController(mock, screens: [left27, right27])

        let floatingOnLeft = CGRect(x: 200, y: 200, width: 900, height: 700)
        // Terminal snaps 19pt shorter than visibleFrame.height and 8pt narrower.
        let snappedRightOfLeft = CGRect(x: 1280, y: 19, width: 1272, height: 1396)
        let snappedLeftOfRight = CGRect(x: 2560, y: 19, width: 1272, height: 1396)
        let snappedRightOfRight = CGRect(x: 3840, y: 19, width: 1272, height: 1396)

        mock.focusedWindowToReturn = focusedWindow(frame: floatingOnLeft)
        mock.achievedFrameToReturn = snappedRightOfLeft
        controller.tile(.half(.right))

        mock.focusedWindowToReturn = focusedWindow(frame: snappedRightOfLeft)
        mock.achievedFrameToReturn = snappedLeftOfRight
        controller.tile(.half(.right))

        mock.focusedWindowToReturn = focusedWindow(frame: snappedLeftOfRight)
        mock.achievedFrameToReturn = snappedRightOfRight
        controller.tile(.half(.right))

        mock.focusedWindowToReturn = focusedWindow(frame: snappedRightOfRight)
        mock.achievedFrameToReturn = snappedLeftOfRight
        controller.tile(.half(.left))

        mock.focusedWindowToReturn = focusedWindow(frame: snappedLeftOfRight)
        mock.achievedFrameToReturn = snappedRightOfLeft
        controller.tile(.half(.left))

        XCTAssertEqual(mock.setFrameCalls.map(\.frame), [
            CGRect(x: 1280, y: 0, width: 1280, height: 1415),
            CGRect(x: 2560, y: 0, width: 1280, height: 1415),
            CGRect(x: 3840, y: 0, width: 1280, height: 1415),
            CGRect(x: 2560, y: 0, width: 1280, height: 1415),
            CGRect(x: 1280, y: 0, width: 1280, height: 1415)
        ])
    }

    /// A window that keeps a minimum size, so a half tile lands larger than asked.
    private func keepMinimumSize(_ size: CGSize, in mock: MockWindowControlling) {
        mock.onSetFrame = { [unowned mock] in
            guard let asked = mock.setFrameCalls.last?.frame else { return }
            let height = max(asked.height, size.height)
            // Accessibility places the top left corner, so extra height grows down.
            mock.achievedFrameToReturn = CGRect(
                x: asked.minX, y: asked.maxY - height,
                width: max(asked.width, size.width), height: height
            )
        }
    }

    func testHalfTileOfAWindowWithALargeMinimumSizeIsShiftedBackInsideTheWorkArea() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        keepMinimumSize(CGSize(width: 1200, height: 700), in: mock)

        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: 100, y: 100, width: 1200, height: 700))
        controller.tile(.half(.right))
        XCTAssertEqual(mock.achievedFrameToReturn, CGRect(x: 720, y: 25, width: 1200, height: 1055))

        // The shifted frame counts as the right half: a second press has no other screen to go to.
        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: 720, y: 25, width: 1200, height: 1055))
        let calls = mock.setFrameCalls.count
        controller.tile(.half(.right))
        XCTAssertEqual(mock.setFrameCalls.count, calls)

        controller.tile(.half(.down))
        XCTAssertEqual(mock.achievedFrameToReturn, CGRect(x: 0, y: 25, width: 1920, height: 700))
    }

    func testHalfTileLargerThanTheWorkAreaKeepsTheTopLeftCornerVisible() {
        let mock = MockWindowControlling()
        let controller = makeController(mock)
        keepMinimumSize(CGSize(width: 2000, height: 1200), in: mock)

        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: 100, y: 100, width: 2000, height: 1200))
        controller.tile(.half(.right))

        XCTAssertEqual(mock.achievedFrameToReturn, CGRect(x: 0, y: 1080 - 1200, width: 2000, height: 1200))
    }

    func testFailedCrossDisplayHopDoesNotRecordOppositeHalfOnSourceScreen() {
        let left27 = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1415)
        )
        let right27 = ScreenGeometry(
            frame: CGRect(x: 2560, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 2560, y: 0, width: 2560, height: 1415)
        )
        let mock = MockWindowControlling()
        let controller = makeController(mock, screens: [left27, right27])

        // Window is at right half of left27; hop to right27 is rejected by the app, leaving it shifted 20pt on left27.
        let rightOfLeft = CGRect(x: 1280, y: 0, width: 1280, height: 1415)
        let stuckOnLeft = CGRect(x: 1300, y: 0, width: 1260, height: 1415)
        mock.focusedWindowToReturn = focusedWindow(frame: rightOfLeft)
        mock.achievedFrameToReturn = stuckOnLeft
        controller.tile(.half(.right))

        // Pressing Left next must tile to left27's left half rather than hopping to right27.
        mock.focusedWindowToReturn = focusedWindow(frame: stuckOnLeft)
        mock.achievedFrameToReturn = CGRect(x: 0, y: 0, width: 1280, height: 1415)
        controller.tile(.half(.left))

        XCTAssertEqual(mock.setFrameCalls[1].frame, CGRect(x: 0, y: 0, width: 1280, height: 1415))
    }

    func testRestoreAfterDisplayDisconnectClampsOffScreenSavedFrameOntoCurrentDisplay() {
        let laptop = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945)
        )
        let external27 = ScreenGeometry(
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415)
        )
        let screens = MutableFakeScreens(all: [laptop, external27], mainIndex: 0)
        let mock = MockWindowControlling()
        let controller = WindowTilingController(
            windowControl: mock,
            stageManager: MockStageManagerDetecting(),
            windowList: MockWindowListProvider(),
            engine: TilingLayoutEngine(),
            screens: screens,
            snapOutline: MockTilingSnapOutlining(),
            frameObserver: FakeWindowFrameObserver()
        )

        let originalOnExternal = CGRect(x: 2000, y: 200, width: 900, height: 700)
        mock.focusedWindowToReturn = focusedWindow(frame: originalOnExternal)
        mock.achievedFrameToReturn = external27.visibleFrame
        controller.tile(.maximize)

        // Unplug external27 -> restore clamps x from 2000 into [0, 1512 - 900 = 612].
        screens.all = [laptop]
        let expectedClamped = CGRect(x: 612, y: 200, width: 900, height: 700)
        mock.focusedWindowToReturn = focusedWindow(frame: external27.visibleFrame)
        mock.achievedFrameToReturn = expectedClamped
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 2)
        XCTAssertEqual(mock.setFrameCalls[1].frame, expectedClamped)
    }

    func testWindowListIsQueriedOnlyWhenStageManagerIsEnabled() {
        let mock = MockWindowControlling()
        let stageManager = MockStageManagerDetecting()
        let windowList = MockWindowListProvider()
        let controller = makeController(mock, stageManager: stageManager, windowList: windowList)

        let original = CGRect(x: 100, y: 100, width: 400, height: 300)
        mock.focusedWindowToReturn = focusedWindow(frame: original)
        mock.achievedFrameToReturn = CGRect(x: 0, y: 25, width: 960, height: 1055)
        controller.tile(.half(.left))
        mock.achievedFrameToReturn = screen.visibleFrame
        controller.tile(.maximize)
        XCTAssertEqual(windowList.callCount, 0)

        stageManager.isStageManagerEnabled = true
        mock.achievedFrameToReturn = CGRect(x: 960, y: 25, width: 960, height: 1055)
        controller.tile(.half(.right))
        XCTAssertEqual(windowList.callCount, 1)

        mock.achievedFrameToReturn = screen.visibleFrame
        controller.tile(.maximize)
        XCTAssertEqual(windowList.callCount, 2)
    }

    func testSecondMonitorRespectsStageManagerFor5050SplitAndDisplayHop() {
        let primary27 = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1410)
        )
        let secondary27 = ScreenGeometry(
            frame: CGRect(x: -2560, y: 265, width: 2560, height: 1440),
            visibleFrame: CGRect(x: -2560, y: 265, width: 2560, height: 1410)
        )
        let stageManager = MockStageManagerDetecting()
        stageManager.isStageManagerEnabled = true
        let windowList = MockWindowListProvider()
        windowList.windows = [
            WindowInfo(windowID: 1, frame: CGRect(x: -2400, y: 300, width: 1000, height: 1000), ownerName: "AppA", layer: 0),
            WindowInfo(windowID: 2, frame: CGRect(x: -1200, y: 300, width: 1000, height: 1000), ownerName: "AppB", layer: 0),
            WindowInfo(windowID: 3, frame: CGRect(x: 200, y: 100, width: 1200, height: 1000), ownerName: "AppC", layer: 0)
        ]
        let mock = MockWindowControlling()
        let controller = makeController(
            mock,
            screens: [primary27, secondary27],
            stageManager: stageManager,
            windowList: windowList
        )

        // 2560x1410 with Stage Manager: leftInset = 179, edgeInset = 14 -> width = 2367 (1183 + 1184), height = 1382.
        let expectedLeft = CGRect(x: -2381, y: 279, width: 1183, height: 1382)
        let expectedRight = CGRect(x: -1198, y: 279, width: 1184, height: 1382)
        let expectedPrimaryLeft = CGRect(x: 179, y: 14, width: 1183, height: 1382)

        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: -2400, y: 300, width: 1000, height: 1000))
        mock.achievedFrameToReturn = expectedLeft
        controller.tile(.half(.left))

        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: -1200, y: 300, width: 1000, height: 1000))
        mock.achievedFrameToReturn = expectedRight
        controller.tile(.half(.right))

        // Hopping onto primary (1 existing window + 1 arriving = 2) lands in primary's Stage Manager left half.
        mock.focusedWindowToReturn = focusedWindow(frame: expectedRight)
        mock.achievedFrameToReturn = expectedPrimaryLeft
        controller.tile(.half(.right))

        XCTAssertEqual(mock.setFrameCalls.map(\.frame), [expectedLeft, expectedRight, expectedPrimaryLeft])
    }

    func testSideBySideTiledWindowsCoupleForSharedBorderResizeAndStopWhenDisabled() {
        let mock = MockWindowControlling()
        let observer = FakeWindowFrameObserver()
        let leftEl = AXUIElementCreateApplication(2001)
        let rightEl = AXUIElementCreateApplication(2002)
        let leftHandle = WindowHandle(element: leftEl)
        let rightHandle = WindowHandle(element: rightEl)
        let controller = makeController(mock, frameObserver: observer)

        let leftHalf = CGRect(x: 0, y: 25, width: 960, height: 1055)
        let rightHalf = CGRect(x: 960, y: 25, width: 960, height: 1055)

        mock.framesByHandle[leftHandle] = CGRect(x: 50, y: 50, width: 500, height: 400)
        mock.focusedWindowToReturn = FocusedWindow(element: leftEl, frame: mock.framesByHandle[leftHandle]!)
        mock.achievedFrameToReturn = leftHalf
        controller.tile(.half(.left))

        mock.framesByHandle[rightHandle] = CGRect(x: 600, y: 50, width: 500, height: 400)
        mock.focusedWindowToReturn = FocusedWindow(element: rightEl, frame: mock.framesByHandle[rightHandle]!)
        mock.achievedFrameToReturn = rightHalf
        controller.tile(.half(.right))

        let draggedLeft = CGRect(x: 0, y: 25, width: 1080, height: 1055)
        let expectedRight = CGRect(x: 1080, y: 25, width: 840, height: 1055)
        mock.framesByHandle[leftHandle] = draggedLeft
        mock.achievedFrameToReturn = expectedRight
        observer.fireFrameChanged(for: leftHandle)

        XCTAssertEqual(mock.setFrameCalls.last?.handle, rightHandle)
        XCTAssertEqual(mock.setFrameCalls.last?.frame, expectedRight)

        controller.stopObserving()
        XCTAssertTrue(observer.handlers.isEmpty)
    }

    func testTrackedWindowStatesEvictLeastRecentlyUsedBeyondCap() {
        let mock = MockWindowControlling()
        let controller = makeController(mock, maxTrackedWindows: 2)
        let el1 = AXUIElementCreateApplication(1001)
        let el2 = AXUIElementCreateApplication(1002)
        let el3 = AXUIElementCreateApplication(1003)
        let original = CGRect(x: 100, y: 100, width: 400, height: 300)
        let achieved = CGRect(x: 0, y: 25, width: 1900, height: 1040)

        // Track el1, then el2, then re-touch el1 so el2 becomes the least recently used.
        for el in [el1, el2, el1, el3] {
            mock.focusedWindowToReturn = FocusedWindow(element: el, frame: original)
            mock.achievedFrameToReturn = achieved
            controller.tile(.maximize)
        }

        // Check el1 first (before el2's re-maximize takes a slot): el1 was refreshed
        // before el3 arrived, so it survived eviction and restores cleanly.
        mock.focusedWindowToReturn = FocusedWindow(element: el1, frame: achieved)
        mock.achievedFrameToReturn = original
        controller.tile(.maximize)
        XCTAssertEqual(mock.setFrameCalls.last?.frame, original)

        // el2 was evicted (LRU), so pressing maximize on el2 re-maximizes instead of restoring.
        mock.focusedWindowToReturn = FocusedWindow(element: el2, frame: achieved)
        mock.achievedFrameToReturn = screen.visibleFrame
        controller.tile(.maximize)
        XCTAssertEqual(mock.setFrameCalls.last?.frame, screen.visibleFrame)
    }

    func testNoScreensDoesNothing() {
        let mock = MockWindowControlling()
        let outline = MockTilingSnapOutlining()
        let controller = makeController(mock, screens: [], mainIndex: nil, snapOutline: outline)

        mock.focusedWindowToReturn = focusedWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        controller.tile(.maximize)

        XCTAssertTrue(mock.setFrameCalls.isEmpty)
        XCTAssertTrue(outline.flashCalls.isEmpty)
    }

    // MARK: - Snap outline wiring

    func testSuccessfulTileRestoreAndDisplayHopFlashSnapOutlineAfterMove() {
        let lowerScreen = ScreenGeometry(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 850)
        )
        let upperScreen = ScreenGeometry(
            frame: CGRect(x: -560, y: 900, width: 2560, height: 1440),
            visibleFrame: CGRect(x: -560, y: 900, width: 2560, height: 1415)
        )
        let screens = [lowerScreen, upperScreen]
        let mock = MockWindowControlling()
        var setFrameCountsAtFlash: [Int] = []
        let outline = MockTilingSnapOutlining { _, _ in
            setFrameCountsAtFlash.append(mock.setFrameCalls.count)
        }
        let controller = makeController(mock, screens: screens, snapOutline: outline)

        // Maximize flashes destination frame after setFrame completes.
        let original = CGRect(x: 100, y: 100, width: 500, height: 400)
        mock.focusedWindowToReturn = focusedWindow(frame: original)
        mock.achievedFrameToReturn = lowerScreen.visibleFrame
        controller.tile(.maximize)

        XCTAssertEqual(mock.setFrameCalls.count, 1)
        XCTAssertEqual(outline.flashCalls.count, 1)
        XCTAssertEqual(outline.flashCalls[0].targetFrame, lowerScreen.visibleFrame)
        XCTAssertEqual(outline.flashCalls[0].screens, screens)
        XCTAssertEqual(setFrameCountsAtFlash, [1])

        // Restore flashes the saved frame after setFrame completes.
        mock.focusedWindowToReturn = focusedWindow(frame: lowerScreen.visibleFrame)
        mock.achievedFrameToReturn = original
        controller.tile(.maximize)

        XCTAssertEqual(outline.flashCalls.count, 2)
        XCTAssertEqual(outline.flashCalls[1].targetFrame, original)
        XCTAssertEqual(setFrameCountsAtFlash, [1, 2])

        // Vertical display hop flashes the upper display's near (bottom) half after setFrame completes.
        let topHalfOfLower = TilingLayoutEngine.halfFrame(.up, of: lowerScreen.visibleFrame)
        let bottomHalfOfUpper = TilingLayoutEngine.halfFrame(.down, of: upperScreen.visibleFrame)
        mock.focusedWindowToReturn = focusedWindow(frame: topHalfOfLower)
        mock.achievedFrameToReturn = bottomHalfOfUpper
        controller.tile(.half(.up))

        XCTAssertEqual(outline.flashCalls.count, 3)
        XCTAssertEqual(outline.flashCalls[2].targetFrame, bottomHalfOfUpper)
        XCTAssertEqual(setFrameCountsAtFlash, [1, 2, 3])
    }

    func testTileAndRestoreGiveTheSnapOutlineTheFrameBeforeTheMove() {
        let mock = MockWindowControlling()
        let outline = MockTilingSnapOutlining()
        let controller = makeController(mock, snapOutline: outline)
        let original = CGRect(x: 100, y: 100, width: 500, height: 400)

        mock.focusedWindowToReturn = focusedWindow(frame: original)
        mock.achievedFrameToReturn = screen.visibleFrame
        controller.tile(.maximize)

        mock.focusedWindowToReturn = focusedWindow(frame: screen.visibleFrame)
        mock.achievedFrameToReturn = original
        controller.tile(.maximize)

        XCTAssertEqual(outline.flashCalls.map(\.previousFrame), [original, screen.visibleFrame])
    }

    func testFailedMoveAndNoOpCenterNeverFlashSnapOutline() {
        let mock = MockWindowControlling()
        let outline = MockTilingSnapOutlining()
        let controller = makeController(mock, snapOutline: outline)
        let original = CGRect(x: 100, y: 100, width: 400, height: 300)

        // AX move returns nil.
        mock.focusedWindowToReturn = focusedWindow(frame: original)
        mock.achievedFrameToReturn = nil
        controller.tile(.half(.left))
        XCTAssertTrue(outline.flashCalls.isEmpty)

        // AX move leaves window in place.
        mock.achievedFrameToReturn = original
        controller.tile(.half(.left))
        XCTAssertTrue(outline.flashCalls.isEmpty)

        // Center on already maximize-sized window is a no-op.
        mock.focusedWindowToReturn = focusedWindow(frame: screen.visibleFrame)
        mock.achievedFrameToReturn = screen.visibleFrame
        controller.tile(.center)
        XCTAssertTrue(outline.flashCalls.isEmpty)
    }

    func testTilingOwnOrdinaryWindowMaximizesRestoresHalvesAndCenters() {
        let window = LocalTilingTestWindow(
            contentRect: CGRect(x: 120, y: 140, width: 640, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        let originalFrame = window.frame

        let control = AccessibilityWindowControl(
            frontmostPID: { 777 },
            ownPID: 777,
            localFocusedWindow: { window }
        )
        let controller = WindowTilingController(
            windowControl: control,
            stageManager: MockStageManagerDetecting(),
            windowList: MockWindowListProvider(),
            engine: TilingLayoutEngine(),
            screens: FakeScreens(all: [screen], mainIndex: 0),
            snapOutline: MockTilingSnapOutlining(),
            frameObserver: FakeWindowFrameObserver()
        )

        controller.tile(.maximize)
        XCTAssertEqual(window.frame, screen.visibleFrame)

        controller.tile(.maximize)
        XCTAssertEqual(window.frame, originalFrame)

        let leftHalf = TilingLayoutEngine.halfFrame(.left, of: screen.visibleFrame)
        let rightHalf = TilingLayoutEngine.halfFrame(.right, of: screen.visibleFrame)

        controller.tile(.half(.left))
        XCTAssertEqual(window.frame, leftHalf)

        controller.tile(.half(.right))
        XCTAssertEqual(window.frame, rightHalf)

        controller.tile(.center)
        XCTAssertEqual(window.frame, CGRect(x: 480, y: 25, width: 960, height: 1055))
    }
}

@MainActor
private final class MockTilingSnapOutlining: TilingSnapOutlining {
    private(set) var flashCalls: [(targetFrame: CGRect, previousFrame: CGRect?, screens: [ScreenGeometry])] = []
    private let onFlash: ((CGRect, [ScreenGeometry]) -> Void)?

    init(onFlash: ((CGRect, [ScreenGeometry]) -> Void)? = nil) {
        self.onFlash = onFlash
    }

    func flash(targetFrame: CGRect, from previousFrame: CGRect?, screens: [ScreenGeometry]) {
        flashCalls.append((targetFrame, previousFrame, screens))
        onFlash?(targetFrame, screens)
    }
}

private final class MutableFakeScreens: Screens {
    var all: [ScreenGeometry]
    var mainIndex: Int?

    init(all: [ScreenGeometry], mainIndex: Int?) {
        self.all = all
        self.mainIndex = mainIndex
    }
}
