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

    // MARK: - Local own-window tiling support

    @MainActor
    func testLocalWindowHandleStaysStableAfterDeallocationAndDistinguishesWindows() {
        var handleA: WindowHandle?
        var handleB: WindowHandle?
        weak var weakWindow: NSWindow?

        autoreleasepool {
            let window = NSWindow(
                contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: true
            )
            let other = NSWindow(
                contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: true
            )
            weakWindow = window
            handleA = WindowHandle(localWindow: window)
            handleB = WindowHandle(localWindow: window)
            let otherHandle = WindowHandle(localWindow: other)
            XCTAssertNil(handleA?.axElement)
            XCTAssertTrue(handleA?.localWindow === window)
            XCTAssertEqual(handleA, handleB)
            XCTAssertEqual(handleA?.hashValue, handleB?.hashValue)
            XCTAssertNotEqual(handleA, otherHandle)
        }

        XCTAssertNil(weakWindow)
        XCTAssertNil(handleA?.localWindow)
        XCTAssertEqual(handleA, handleB)
        XCTAssertEqual(handleA?.hashValue, handleB?.hashValue)

        let fresh = NSWindow(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: true
        )
        let freshHandle = WindowHandle(localWindow: fresh)
        XCTAssertNotEqual(handleA, freshHandle)

        let dict: [WindowHandle: String] = [handleA!: "saved"]
        XCTAssertEqual(dict[handleB!], "saved")
        XCTAssertNil(dict[freshHandle])
    }

    @MainActor
    func testIsTilableOwnWindowAcceptsOrdinaryTitledWindowAndRejectsPanelsSheetsAndSpecialStates() {
        let ordinary = LocalTilingTestWindow(
            contentRect: CGRect(x: 100, y: 100, width: 600, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        XCTAssertTrue(AccessibilityWindowControl.isTilableOwnWindow(ordinary))

        let fixedOrdinary = LocalTilingTestWindow(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        XCTAssertTrue(AccessibilityWindowControl.isTilableOwnWindow(fixedOrdinary))

        let panel = NSPanel(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .normal
        XCTAssertFalse(AccessibilityWindowControl.isTilableOwnWindow(panel))

        let floating = LocalTilingTestWindow(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: true
        )
        floating.level = .floating
        XCTAssertFalse(AccessibilityWindowControl.isTilableOwnWindow(floating))

        let borderless = LocalTilingTestWindow(
            contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        XCTAssertFalse(AccessibilityWindowControl.isTilableOwnWindow(borderless))

        ordinary.stubIsMiniaturized = true
        XCTAssertFalse(AccessibilityWindowControl.isTilableOwnWindow(ordinary))
        ordinary.stubIsMiniaturized = false

        ordinary.stubIsSheet = true
        XCTAssertFalse(AccessibilityWindowControl.isTilableOwnWindow(ordinary))
        ordinary.stubIsSheet = false

        ordinary.stubAttachedSheet = fixedOrdinary
        XCTAssertFalse(AccessibilityWindowControl.isTilableOwnWindow(ordinary))
        ordinary.stubAttachedSheet = nil
    }

    @MainActor
    func testLocalWindowControlReadsFrameAndRespectsFixedSizeMiniaturizedAndFullScreen() {
        let initial = CGRect(x: 100, y: 120, width: 420, height: 320)
        let fixedWindow = LocalTilingTestWindow(
            contentRect: initial,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        let actualInitial = fixedWindow.frame

        var focused: NSWindow? = fixedWindow
        let control = AccessibilityWindowControl(
            frontmostPID: { 999 },
            ownPID: 999,
            localFocusedWindow: { focused }
        )

        let resolved = control.focusedWindow()
        XCTAssertEqual(resolved?.frame, actualInitial)
        XCTAssertTrue(resolved?.handle.localWindow === fixedWindow)
        XCTAssertEqual(control.frame(of: resolved!.handle), actualInitial)

        let movedTarget = CGRect(x: 300, y: 240, width: actualInitial.width, height: actualInitial.height)
        let movedAchieved = control.setFrame(movedTarget, of: resolved!.handle, from: actualInitial)
        XCTAssertEqual(movedAchieved, movedTarget)
        XCTAssertEqual(fixedWindow.frame, movedTarget)

        let resizeTarget = CGRect(x: 0, y: 25, width: 960, height: 1055)
        XCTAssertNil(control.setFrame(resizeTarget, of: resolved!.handle, from: movedTarget))
        XCTAssertEqual(fixedWindow.frame, movedTarget)

        let resizable = LocalTilingTestWindow(
            contentRect: CGRect(x: 100, y: 100, width: 500, height: 400),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: true
        )
        let resizableBefore = resizable.frame
        let resizableHandle = WindowHandle(localWindow: resizable)
        resizable.extraStyleMask = [.fullScreen]
        XCTAssertNil(control.setFrame(resizeTarget, of: resizableHandle, from: resizableBefore))
        XCTAssertEqual(resizable.frame, resizableBefore)
        resizable.extraStyleMask = []

        resizable.stubAttachedSheet = fixedWindow
        XCTAssertNil(control.setFrame(resizeTarget, of: resizableHandle, from: resizableBefore))
        XCTAssertEqual(resizable.frame, resizableBefore)
        resizable.stubAttachedSheet = nil

        fixedWindow.stubIsMiniaturized = true
        XCTAssertNil(control.frame(of: resolved!.handle))
        XCTAssertNil(control.focusedWindow())
        fixedWindow.stubIsMiniaturized = false

        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        focused = panel
        XCTAssertNil(control.focusedWindow())
    }

    @MainActor
    func testLocalFrameObserverCoalescesMoveResizeHandlesDestroyAndCleansUp() {
        let center = NotificationCenter()
        let window = NSWindow(
            contentRect: CGRect(x: 100, y: 100, width: 500, height: 400),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: true
        )
        let handle = WindowHandle(localWindow: window)

        var pendingActions: [@MainActor () -> Void] = []
        var cancelledCount = 0
        let observer = AccessibilityWindowFrameObserver(notificationCenter: center) { _, action in
            pendingActions.append(action)
            return { cancelledCount += 1 }
        }

        var frameChangedCount = 0
        var destroyedCount = 0
        observer.observe(
            handle,
            onFrameChanged: { frameChangedCount += 1 },
            onDestroyed: { destroyedCount += 1 }
        )

        center.post(name: NSWindow.didResizeNotification, object: window)
        center.post(name: NSWindow.didMoveNotification, object: window)
        XCTAssertEqual(pendingActions.count, 1)
        XCTAssertEqual(frameChangedCount, 0)

        pendingActions.removeFirst()()
        XCTAssertEqual(frameChangedCount, 1)

        center.post(name: NSWindow.didResizeNotification, object: window)
        XCTAssertEqual(pendingActions.count, 1)
        center.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertEqual(cancelledCount, 1)
        XCTAssertEqual(destroyedCount, 1)
        pendingActions.removeAll()

        center.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(destroyedCount, 2)

        center.post(name: NSWindow.didMoveNotification, object: window)
        XCTAssertEqual(pendingActions.count, 1)
        observer.stopObserving(handle)
        XCTAssertEqual(cancelledCount, 2)
        pendingActions.removeAll()

        center.post(name: NSWindow.didResizeNotification, object: window)
        center.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertTrue(pendingActions.isEmpty)
        XCTAssertEqual(frameChangedCount, 1)
        XCTAssertEqual(destroyedCount, 2)

        let immediateObserver = AccessibilityWindowFrameObserver(notificationCenter: center) { _, action in
            action()
            return {}
        }
        var immediateCount = 0
        immediateObserver.observe(
            handle,
            onFrameChanged: { immediateCount += 1 },
            onDestroyed: {}
        )
        center.post(name: NSWindow.didResizeNotification, object: window)
        center.post(name: NSWindow.didMoveNotification, object: window)
        XCTAssertEqual(immediateCount, 2)

        immediateObserver.stopAll()
        center.post(name: NSWindow.didResizeNotification, object: window)
        XCTAssertEqual(immediateCount, 2)
    }
}

@MainActor
final class LocalTilingTestWindow: NSWindow {
    var extraStyleMask: NSWindow.StyleMask = []
    var stubIsMiniaturized = false
    var stubIsSheet = false
    var stubAttachedSheet: NSWindow?

    override var styleMask: NSWindow.StyleMask {
        get { super.styleMask.union(extraStyleMask) }
        set { super.styleMask = newValue }
    }

    override var isMiniaturized: Bool { stubIsMiniaturized }
    override var isSheet: Bool { stubIsSheet }
    override var attachedSheet: NSWindow? { stubAttachedSheet }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}
