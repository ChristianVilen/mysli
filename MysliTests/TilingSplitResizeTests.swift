import AppKit
import ApplicationServices
import XCTest
@testable import Mysli

final class TilingSplitResizeTests: XCTestCase {
    private let screen = CGRect(x: -2560, y: 265, width: 2560, height: 1440)
    private let leftHandle = WindowHandle(element: AXUIElementCreateApplication(3001))
    private let rightHandle = WindowHandle(element: AXUIElementCreateApplication(3002))
    private let thirdHandle = WindowHandle(element: AXUIElementCreateApplication(3003))

    // Stage Manager 50/50 split on a 27" secondary monitor.
    private let leftFrame = CGRect(x: -2381, y: 279, width: 1183, height: 1382)
    private let rightFrame = CGRect(x: -1198, y: 279, width: 1184, height: 1382)

    private func makePair(
        left: CGRect? = nil,
        right: CGRect? = nil,
        outerMinX: CGFloat? = nil,
        outerMaxX: CGFloat? = nil,
        gap: CGFloat? = nil
    ) -> TiledSplitPair {
        TiledSplitPair(
            screenFrame: screen,
            left: leftHandle,
            right: rightHandle,
            leftFrame: left ?? leftFrame,
            rightFrame: right ?? rightFrame,
            outerMinX: outerMinX,
            outerMaxX: outerMaxX,
            gap: gap
        )
    }

    // MARK: - TilingSplitResize.canPair

    func testCanPairValidatesGapOverlapVerticalAlignmentAndZeroSize() {
        XCTAssertTrue(TilingSplitResize.canPair(left: leftFrame, right: rightFrame))
        // Character-grid 12pt gap within 24pt pairTolerance still pairs.
        XCTAssertTrue(TilingSplitResize.canPair(
            left: CGRect(x: -2381, y: 279, width: 1171, height: 1382),
            right: rightFrame
        ))
        // Gap > 24pt rejected.
        XCTAssertFalse(TilingSplitResize.canPair(
            left: CGRect(x: -2381, y: 279, width: 1150, height: 1382),
            right: rightFrame
        ))
        // Overlapping negative gap > 24pt rejected.
        XCTAssertFalse(TilingSplitResize.canPair(
            left: CGRect(x: -2381, y: 279, width: 1220, height: 1382),
            right: rightFrame
        ))
        // Vertical Y or height mismatch > 24pt rejected.
        XCTAssertFalse(TilingSplitResize.canPair(
            left: CGRect(x: -2381, y: 310, width: 1183, height: 1382),
            right: rightFrame
        ))
        XCTAssertFalse(TilingSplitResize.canPair(
            left: CGRect(x: -2381, y: 279, width: 1183, height: 1300),
            right: rightFrame
        ))
        // Zero-size window rejected.
        XCTAssertFalse(TilingSplitResize.canPair(left: .zero, right: rightFrame))
    }

    // MARK: - Pure geometry decisions

    func testDraggingSharedEdgeFromLeftOrRightResizesPartnerKeepingOuterAnchorsAndGap() {
        let pair = makePair()

        // Dragging left's right edge 200pt right shrinks right while keeping outerMaxX (-14) anchored.
        let widerLeft = CGRect(x: -2381, y: 279, width: 1383, height: 1382)
        XCTAssertEqual(
            TilingSplitResize.resolveChange(side: .left, newFrame: widerLeft, pair: pair),
            .resizePartner(side: .right, target: CGRect(x: -998, y: 279, width: 984, height: 1382))
        )

        // Dragging right's left edge 150pt left shrinks left while keeping Stage Manager outerMinX (-2381) anchored.
        let widerRight = CGRect(x: -1348, y: 279, width: 1334, height: 1382)
        XCTAssertEqual(
            TilingSplitResize.resolveChange(side: .right, newFrame: widerRight, pair: pair),
            .resizePartner(side: .left, target: CGRect(x: -2381, y: 279, width: 1033, height: 1382))
        )

        // Non-zero initial gap (8pt) is preserved from both sides.
        let gappedPair = makePair(
            left: CGRect(x: -2381, y: 279, width: 1175, height: 1382),
            right: rightFrame,
            gap: 8
        )
        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .left,
                newFrame: CGRect(x: -2381, y: 279, width: 1275, height: 1382),
                pair: gappedPair
            ),
            .resizePartner(side: .right, target: CGRect(x: -1098, y: 279, width: 1084, height: 1382))
        )
        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .right,
                newFrame: CGRect(x: -1298, y: 279, width: 1284, height: 1382),
                pair: gappedPair
            ),
            .resizePartner(side: .left, target: CGRect(x: -2381, y: 279, width: 1075, height: 1382))
        )
    }

    func testSmallOuterEdgeShiftJitterAndPartnerBelowMinWidthAreIgnored() {
        let pair = makePair()

        // Moderate outer-edge shift (10pt <= 40pt unlink threshold, > 4pt edgeTolerance) is ignored.
        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .left,
                newFrame: CGRect(x: -2391, y: 279, width: 1193, height: 1382),
                pair: pair
            ),
            .ignore
        )
        // Sub-threshold jitter (<= 1pt) is ignored.
        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .left,
                newFrame: CGRect(x: -2381, y: 279, width: 1184, height: 1382),
                pair: pair
            ),
            .ignore
        )
        // Dragging past partner's minimum width (100pt) is ignored rather than crushing it.
        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .left,
                newFrame: CGRect(x: -2381, y: 279, width: 2300, height: 1382),
                pair: pair
            ),
            .ignore
        )
    }

    func testLargeVerticalOrHorizontalOuterDragUnlinksPair() {
        let pair = makePair()

        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .left,
                newFrame: CGRect(x: -2381, y: 360, width: 1183, height: 1382),
                pair: pair
            ),
            .unlink
        )
        // Horizontal title-bar drag (outerMinX shifted > 40pt at same Y) unlinks cleanly.
        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .left,
                newFrame: CGRect(x: -2200, y: 279, width: 1183, height: 1382),
                pair: pair
            ),
            .unlink
        )
        XCTAssertEqual(
            TilingSplitResize.resolveChange(
                side: .right,
                newFrame: CGRect(x: -1100, y: 279, width: 1184, height: 1382),
                pair: pair
            ),
            .unlink
        )
    }

    // MARK: - Coordinator behavior

    @MainActor
    func testCoordinatorSuppressesDelayedEchoAfterSlowWriteAndAllowsReverseDrag() {
        let mock = MockWindowControlling()
        let observer = FakeWindowFrameObserver()
        var clock = Date(timeIntervalSince1970: 1_000)
        let coordinator = SplitResizeCoordinator(windowControl: mock, observer: observer, now: { clock })

        mock.framesByHandle[leftHandle] = leftFrame
        mock.framesByHandle[rightHandle] = rightFrame
        coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
        coordinator.recordHalfTile(rightHandle, direction: .right, achievedFrame: rightFrame, screenFrame: screen)

        // Simulate a slow synchronous AX setFrame taking 200ms (> 150ms suppression window).
        mock.onSetFrame = { clock = clock.addingTimeInterval(0.2) }
        let leftStep1 = CGRect(x: -2381, y: 279, width: 1283, height: 1382)
        let rightStep1 = CGRect(x: -1098, y: 279, width: 1084, height: 1382)
        mock.framesByHandle[leftHandle] = leftStep1
        mock.achievedFrameToReturn = rightStep1
        observer.fireFrameChanged(for: leftHandle)

        XCTAssertEqual(mock.setFrameCalls.count, 1)
        XCTAssertEqual(mock.setFrameCalls[0].handle, rightHandle)
        XCTAssertEqual(mock.setFrameCalls[0].frame, rightStep1)

        // Async AX echo 50ms AFTER setFrame returned is still suppressed (because suppression was stamped post-write).
        clock = clock.addingTimeInterval(0.05)
        mock.framesByHandle[rightHandle] = CGRect(x: -1090, y: 279, width: 1076, height: 1382)
        observer.fireFrameChanged(for: rightHandle)
        XCTAssertEqual(mock.setFrameCalls.count, 1)

        // After suppression expires, dragging right's left edge resizes left cleanly.
        mock.onSetFrame = nil
        clock = clock.addingTimeInterval(0.2)
        mock.framesByHandle[rightHandle] = CGRect(x: -1148, y: 279, width: 1134, height: 1382)
        mock.achievedFrameToReturn = CGRect(x: -2381, y: 279, width: 1233, height: 1382)
        observer.fireFrameChanged(for: rightHandle)

        XCTAssertEqual(mock.setFrameCalls.count, 2)
        XCTAssertEqual(mock.setFrameCalls[1].handle, leftHandle)
        XCTAssertEqual(mock.setFrameCalls[1].frame, CGRect(x: -2381, y: 279, width: 1233, height: 1382))
    }

    @MainActor
    func testImmutableOuterAnchorPreventsGridRatchetingAndMinWidthBezelOverflow() {
        let mock = MockWindowControlling()
        let observer = FakeWindowFrameObserver()
        let coordinator = SplitResizeCoordinator(windowControl: mock, observer: observer)

        let gridRight = CGRect(x: -1198, y: 279, width: 1180, height: 1382) // outerMaxX = -18
        mock.framesByHandle[leftHandle] = leftFrame
        mock.framesByHandle[rightHandle] = gridRight
        coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
        coordinator.recordHalfTile(rightHandle, direction: .right, achievedFrame: gridRight, screenFrame: screen)

        // Tick 1: drag left +10pt -> target right width = 1170, grid app snaps down 6pt to 1164 (maxX = -24).
        mock.framesByHandle[leftHandle] = CGRect(x: -2381, y: 279, width: 1193, height: 1382)
        mock.achievedFrameToReturn = CGRect(x: -1188, y: 279, width: 1164, height: 1382)
        observer.fireFrameChanged(for: leftHandle)

        // Tick 2: drag left another +10pt -> target width must still compute from immutable outerMaxX (-18), NOT -24!
        mock.framesByHandle[leftHandle] = CGRect(x: -2381, y: 279, width: 1203, height: 1382)
        mock.achievedFrameToReturn = CGRect(x: -1178, y: 279, width: 1156, height: 1382)
        observer.fireFrameChanged(for: leftHandle)
        XCTAssertEqual(mock.setFrameCalls[1].frame, CGRect(x: -1178, y: 279, width: 1160, height: 1382))

        // Tick 3: partner hits app min-width (600pt) and overflows past outerMaxX (-18 -> maxX = +102 onto neighboring display);
        // coordinator must pull it back so maxX stays at -18.
        var setCallsInTick3 = 0
        mock.onSetFrame = {
            setCallsInTick3 += 1
            if setCallsInTick3 == 1 {
                mock.achievedFrameToReturn = CGRect(x: -498, y: 279, width: 600, height: 1382)
            } else {
                mock.achievedFrameToReturn = CGRect(x: -618, y: 279, width: 600, height: 1382)
            }
        }
        mock.framesByHandle[leftHandle] = CGRect(x: -2381, y: 279, width: 1883, height: 1382)
        observer.fireFrameChanged(for: leftHandle)

        XCTAssertEqual(mock.setFrameCalls.last?.frame, CGRect(x: -618, y: 279, width: 600, height: 1382))
    }

    @MainActor
    func testReplacingSlotWithUnpairableWindowTopBottomTileSetFrameFailureAndDestroyAllUnlink() {
        let mock = MockWindowControlling()
        let observer = FakeWindowFrameObserver()
        let coordinator = SplitResizeCoordinator(windowControl: mock, observer: observer)

        func pairInitial() {
            mock.framesByHandle[leftHandle] = leftFrame
            mock.framesByHandle[rightHandle] = rightFrame
            coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
            coordinator.recordHalfTile(rightHandle, direction: .right, achievedFrame: rightFrame, screenFrame: screen)
            XCTAssertEqual(observer.handlers.count, 2)
        }

        // 1. Third window tiled to right half that fails canPair must deactivate old (left, right) pair.
        pairInitial()
        let shortThird = CGRect(x: -1198, y: 279, width: 1184, height: 600)
        mock.framesByHandle[thirdHandle] = shortThird
        coordinator.recordHalfTile(thirdHandle, direction: .right, achievedFrame: shortThird, screenFrame: screen)
        XCTAssertTrue(observer.handlers.isEmpty)

        // 2. Tiling a top/bottom half on the same screen deactivates the horizontal pair.
        pairInitial()
        coordinator.recordHalfTile(thirdHandle, direction: .up, achievedFrame: CGRect(x: -2381, y: 970, width: 2367, height: 691), screenFrame: screen)
        XCTAssertTrue(observer.handlers.isEmpty)

        // 3. setFrame returning nil during coupled resize unlinks the broken pair.
        pairInitial()
        mock.framesByHandle[leftHandle] = CGRect(x: -2381, y: 279, width: 1283, height: 1382)
        mock.achievedFrameToReturn = nil
        observer.fireFrameChanged(for: leftHandle)
        XCTAssertTrue(observer.handlers.isEmpty)

        // 4. Destroy notification unlinks both handles cleanly.
        pairInitial()
        observer.fireDestroyed(for: rightHandle)
        XCTAssertTrue(observer.handlers.isEmpty)

        // 5. Detached partner unlinks without resizing it.
        pairInitial()
        let callsBefore = mock.setFrameCalls.count
        mock.framesByHandle[rightHandle] = CGRect(x: 200, y: 200, width: 800, height: 600)
        mock.framesByHandle[leftHandle] = CGRect(x: -2381, y: 279, width: 1300, height: 1382)
        observer.fireFrameChanged(for: leftHandle)
        XCTAssertEqual(mock.setFrameCalls.count, callsBefore)
        XCTAssertTrue(observer.handlers.isEmpty)
    }

    @MainActor
    func testWindowsAcrossDifferentMissionControlSpacesNeverPairAndEvictOffSpaceSlots() {
        let mock = MockWindowControlling()
        let observer = FakeWindowFrameObserver()
        let workspaceCenter = NotificationCenter()
        var activeSpaceHandles: Set<WindowHandle> = [leftHandle]
        let coordinator = SplitResizeCoordinator(
            windowControl: mock,
            observer: observer,
            isOnActiveSpace: { handle, _ in activeSpaceHandles.contains(handle) },
            workspaceNotificationCenter: workspaceCenter
        )

        // Space 1: tile leftHandle to the left half; AX continues reporting leftFrame even after switching Spaces.
        mock.framesByHandle[leftHandle] = leftFrame
        mock.framesByHandle[rightHandle] = rightFrame
        coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
        XCTAssertEqual(coordinator.trackedHandles(on: screen).left, leftHandle)

        // Switch to Space 2 without posting notification yet: tiling rightHandle must still reject off-Space leftHandle
        // and evict it from the left slot instead of pairing across Spaces.
        activeSpaceHandles = [rightHandle]
        coordinator.recordHalfTile(rightHandle, direction: .right, achievedFrame: rightFrame, screenFrame: screen)
        XCTAssertTrue(observer.handlers.isEmpty)
        XCTAssertNil(coordinator.trackedHandles(on: screen).left)
        XCTAssertEqual(coordinator.trackedHandles(on: screen).right, rightHandle)
        XCTAssertFalse(coordinator.trackedHandles(on: screen).isPaired)

        // Tiling thirdHandle to the left half on Space 2 now pairs cleanly with rightHandle on Space 2.
        activeSpaceHandles = [thirdHandle, rightHandle]
        mock.framesByHandle[thirdHandle] = leftFrame
        coordinator.recordHalfTile(thirdHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
        XCTAssertTrue(coordinator.trackedHandles(on: screen).isPaired)
        XCTAssertEqual(Set(observer.handlers.keys), [thirdHandle, rightHandle])

        // If a partner later moves to another Space, dragging the remaining window unlinks instead of resizing off-Space.
        activeSpaceHandles = [thirdHandle]
        mock.framesByHandle[thirdHandle] = CGRect(x: -2381, y: 279, width: 1283, height: 1382)
        observer.fireFrameChanged(for: thirdHandle)
        XCTAssertTrue(mock.setFrameCalls.isEmpty)
        XCTAssertTrue(observer.handlers.isEmpty)
        XCTAssertNil(coordinator.trackedHandles(on: screen).left)
        XCTAssertNil(coordinator.trackedHandles(on: screen).right)

        // Active-Space change notification also prunes unpaired off-Space slots immediately.
        activeSpaceHandles = [leftHandle]
        coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
        XCTAssertEqual(coordinator.trackedHandles(on: screen).left, leftHandle)
        activeSpaceHandles = []
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertNil(coordinator.trackedHandles(on: screen).left)
    }

    @MainActor
    func testRecordHalfTileClearsDeadMovedOrUnpairableOppositeSlot() {
        let mock = MockWindowControlling()
        let observer = FakeWindowFrameObserver()
        let coordinator = SplitResizeCoordinator(windowControl: mock, observer: observer)

        // 1. Dead/closed opposite window (`frame(of:)` returns nil) is evicted when tiling the other side.
        mock.framesByHandle[leftHandle] = leftFrame
        coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
        mock.framesByHandle.removeValue(forKey: leftHandle)
        mock.framesByHandle[rightHandle] = rightFrame
        coordinator.recordHalfTile(rightHandle, direction: .right, achievedFrame: rightFrame, screenFrame: screen)
        XCTAssertNil(coordinator.trackedHandles(on: screen).left)
        XCTAssertEqual(coordinator.trackedHandles(on: screen).right, rightHandle)
        XCTAssertFalse(coordinator.trackedHandles(on: screen).isPaired)

        // 2. Moved opposite window (`matchesFrame` fails) is evicted instead of staying pinned in stateByScreen.
        mock.framesByHandle[rightHandle] = CGRect(x: -900, y: 400, width: 700, height: 700)
        mock.framesByHandle[leftHandle] = leftFrame
        coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftFrame, screenFrame: screen)
        XCTAssertEqual(coordinator.trackedHandles(on: screen).left, leftHandle)
        XCTAssertNil(coordinator.trackedHandles(on: screen).right)

        // 3. Geometrically unpairable opposite window (`canPair` fails) is evicted too.
        let shortRight = CGRect(x: -1198, y: 279, width: 1184, height: 600)
        mock.framesByHandle[thirdHandle] = shortRight
        coordinator.recordHalfTile(thirdHandle, direction: .right, achievedFrame: shortRight, screenFrame: screen)
        XCTAssertNil(coordinator.trackedHandles(on: screen).left)
        XCTAssertEqual(coordinator.trackedHandles(on: screen).right, thirdHandle)
        XCTAssertFalse(coordinator.trackedHandles(on: screen).isPaired)
    }

    func testMatchesOnScreenWindowChecksPIDLayerAlphaAndFlippedBounds() {
        let primaryHeight: CGFloat = 1440
        // NS frame (-2381, 279, 1183, 1382) flips around primaryHeight 1440 to CG Y = 1440 - (279 + 1382) = -221.
        let cgBounds = CGRect(x: -2381, y: -221, width: 1183, height: 1382).dictionaryRepresentation

        let matching: [CFString: Any] = [
            kCGWindowOwnerPID: pid_t(3001),
            kCGWindowLayer: 0,
            kCGWindowAlpha: 1.0,
            kCGWindowBounds: cgBounds,
        ]
        XCTAssertTrue(SplitResizeCoordinator.matchesOnScreenWindow(
            pid: 3001,
            expectedNSFrame: leftFrame,
            primaryScreenHeight: primaryHeight,
            windowList: [matching]
        ))

        // Different PID, non-zero layer, zero alpha, or non-matching bounds must not match.
        XCTAssertFalse(SplitResizeCoordinator.matchesOnScreenWindow(
            pid: 3002,
            expectedNSFrame: leftFrame,
            primaryScreenHeight: primaryHeight,
            windowList: [matching]
        ))
        let overlayLayer: [CFString: Any] = [
            kCGWindowOwnerPID: pid_t(3001),
            kCGWindowLayer: 3,
            kCGWindowAlpha: 1.0,
            kCGWindowBounds: cgBounds,
        ]
        XCTAssertFalse(SplitResizeCoordinator.matchesOnScreenWindow(
            pid: 3001,
            expectedNSFrame: leftFrame,
            primaryScreenHeight: primaryHeight,
            windowList: [overlayLayer]
        ))
        let transparent: [CFString: Any] = [
            kCGWindowOwnerPID: pid_t(3001),
            kCGWindowLayer: 0,
            kCGWindowAlpha: 0.0,
            kCGWindowBounds: cgBounds,
        ]
        XCTAssertFalse(SplitResizeCoordinator.matchesOnScreenWindow(
            pid: 3001,
            expectedNSFrame: leftFrame,
            primaryScreenHeight: primaryHeight,
            windowList: [transparent]
        ))
    }

    @MainActor
    func testWindowIsOnActiveSpaceForLocalHandleChecksSpaceVisibilityMiniaturizedAndDeallocation() {
        var handle: WindowHandle!
        autoreleasepool {
            let window = ActiveSpaceStubWindow(
                contentRect: CGRect(x: 100, y: 100, width: 500, height: 400),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: true
            )
            handle = WindowHandle(localWindow: window)

            window.stubOnActiveSpace = true
            window.stubVisible = true
            window.stubMiniaturized = false
            XCTAssertTrue(SplitResizeCoordinator.windowIsOnActiveSpace(handle, expectedNSFrame: window.frame))

            window.stubOnActiveSpace = false
            XCTAssertFalse(SplitResizeCoordinator.windowIsOnActiveSpace(handle, expectedNSFrame: window.frame))
            window.stubOnActiveSpace = true

            window.stubVisible = false
            XCTAssertFalse(SplitResizeCoordinator.windowIsOnActiveSpace(handle, expectedNSFrame: window.frame))
            window.stubVisible = true

            window.stubMiniaturized = true
            XCTAssertFalse(SplitResizeCoordinator.windowIsOnActiveSpace(handle, expectedNSFrame: window.frame))
        }

        XCTAssertFalse(SplitResizeCoordinator.windowIsOnActiveSpace(handle, expectedNSFrame: .zero))
    }

    @MainActor
    func testLocalCoupledSplitResizeTracksSharedEdgeAndRefusesResizeWithAttachedSheet() {
        let center = NotificationCenter()
        let leftWindow = LocalTilingTestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        let rightWindow = LocalTilingTestWindow(
            contentRect: CGRect(x: 600, y: 0, width: 600, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        let leftInitial = CGRect(x: 0, y: 0, width: 600, height: 800)
        let rightInitial = CGRect(x: 600, y: 0, width: 600, height: 800)
        leftWindow.setFrame(leftInitial, display: false)
        rightWindow.setFrame(rightInitial, display: false)

        let leftHandle = WindowHandle(localWindow: leftWindow)
        let rightHandle = WindowHandle(localWindow: rightWindow)
        let screenRect = CGRect(x: 0, y: 0, width: 1200, height: 800)

        let control = AccessibilityWindowControl(
            frontmostPID: { 777 },
            ownPID: 777,
            localFocusedWindow: { leftWindow }
        )
        let observer = AccessibilityWindowFrameObserver(notificationCenter: center) { _, action in
            action()
            return {}
        }
        let coordinator = SplitResizeCoordinator(
            windowControl: control,
            observer: observer,
            isOnActiveSpace: { _, _ in true },
            workspaceNotificationCenter: NotificationCenter()
        )
        defer { coordinator.stopAll() }

        coordinator.recordHalfTile(leftHandle, direction: .left, achievedFrame: leftInitial, screenFrame: screenRect)
        coordinator.recordHalfTile(rightHandle, direction: .right, achievedFrame: rightInitial, screenFrame: screenRect)

        // Drag left window's shared edge 120pt right -> right window shrinks and shifts right.
        let resizedLeft = CGRect(x: 0, y: 0, width: 720, height: 800)
        leftWindow.setFrame(resizedLeft, display: false)
        center.post(name: NSWindow.didResizeNotification, object: leftWindow)
        XCTAssertEqual(rightWindow.frame, CGRect(x: 720, y: 0, width: 480, height: 800))

        // If right window now presents a sheet, dragging left must leave right untouched and unlink.
        let sheet = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        rightWindow.stubAttachedSheet = sheet
        let beforeSheetDrag = rightWindow.frame
        leftWindow.setFrame(CGRect(x: 0, y: 0, width: 800, height: 800), display: false)
        center.post(name: NSWindow.didResizeNotification, object: leftWindow)
        XCTAssertEqual(rightWindow.frame, beforeSheetDrag)
        rightWindow.stubAttachedSheet = nil
    }
}

@MainActor
private final class ActiveSpaceStubWindow: NSWindow {
    var stubOnActiveSpace = true
    var stubVisible = true
    var stubMiniaturized = false

    override var isOnActiveSpace: Bool { stubOnActiveSpace }
    override var isVisible: Bool { stubVisible }
    override var isMiniaturized: Bool { stubMiniaturized }
}
