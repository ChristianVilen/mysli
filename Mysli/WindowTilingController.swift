import Cocoa

/// Ties the tiling feature together: reads the focused window, picks its
/// screen, asks `TilingLayoutEngine` what to do, and carries that out
/// through `WindowControlling`. Owns the bounded per-window state the engine
/// is kept free of (pre-maximize restore frames and achieved half frames).
@MainActor
final class WindowTilingController {
    private struct WindowTilingState {
        var maximizeRestore: TilingRestoreState?
        var lastHalf: TilingHalfState?

        var isEmpty: Bool { maximizeRestore == nil && lastHalf == nil }
    }

    private let windowControl: WindowControlling
    private let stageManager: StageManagerDetecting
    private let windowList: WindowListProvider
    private let engine: TilingLayoutEngine
    private let screens: Screens
    private let snapOutline: TilingSnapOutlining
    private let splitResize: SplitResizeCoordinator
    private let maxTrackedWindows: Int

    private var windowStates: [WindowHandle: WindowTilingState] = [:]
    private var recencyOrder: [WindowHandle] = []

    // These defaults construct @MainActor types. In Swift 5 mode that compiles only with
    // the Mysli target's `-enable-upcoming-feature IsolatedDefaultValues` flag.
    init(
        windowControl: WindowControlling = AccessibilityWindowControl(),
        stageManager: StageManagerDetecting = StageManagerDetector(),
        windowList: WindowListProvider = CGWindowListProvider(),
        engine: TilingLayoutEngine = TilingLayoutEngine(),
        screens: Screens = SystemScreens(),
        snapOutline: TilingSnapOutlining = TilingSnapOutlinePanel(),
        frameObserver: WindowFrameObserving = AccessibilityWindowFrameObserver(),
        now: @escaping () -> Date = Date.init,
        maxTrackedWindows: Int = 64
    ) {
        self.windowControl = windowControl
        self.stageManager = stageManager
        self.windowList = windowList
        self.engine = engine
        self.screens = screens
        self.snapOutline = snapOutline
        self.splitResize = SplitResizeCoordinator(windowControl: windowControl, observer: frameObserver, now: now)
        self.maxTrackedWindows = max(1, maxTrackedWindows)
    }

    func stopObserving() {
        splitResize.stopAll()
    }

    func tile(_ action: TilingAction) {
        guard let focused = windowControl.focusedWindow() else { return }
        let screens = self.screens.all
        guard let screenIndex = targetScreenIndex(for: focused.frame, screens: screens) else { return }
        let screen = screens[screenIndex]
        let adjacentIndex = adjacentScreenIndex(for: action, screenIndex: screenIndex, screens: screens)

        let stageManagerEnabled = stageManager.isStageManagerEnabled
        let allWindows = stageManagerEnabled ? windowList.windowsOnScreen() : []
        let windowCount = stageManagerEnabled
            ? TilingScreenRules.windowCount(on: screen.frame, windows: allWindows)
            : 0
        let adjacent: TilingAdjacentScreen?
        if let adjacentIndex {
            // Count the window being hopped onto the destination screen too.
            let adjacentWindowCount = stageManagerEnabled
                ? TilingScreenRules.windowCount(on: screens[adjacentIndex].frame, windows: allWindows) + 1
                : 0
            adjacent = TilingAdjacentScreen(
                visibleFrame: screens[adjacentIndex].visibleFrame,
                windowCount: adjacentWindowCount
            )
        } else {
            adjacent = nil
        }

        let context = TilingContext(
            visibleFrame: screen.visibleFrame,
            windowCount: windowCount,
            stageManagerEnabled: stageManagerEnabled,
            adjacent: adjacent
        )

        let handle = focused.handle
        let state = windowStates[handle]
        guard let resolution = engine.resolve(
            action: action,
            currentFrame: focused.frame,
            restoreState: state?.maximizeRestore,
            lastHalf: state?.lastHalf,
            context: context
        ) else { return }

        switch resolution {
        case .move(let target, let kind):
            // Only record state when the move actually landed; otherwise a
            // later restore or hop could misread a frame the window never reached.
            guard var achievedFrame = move(focused, to: target) else { return }
            if case .half(_, let hopped) = kind,
               let area = hopped ? engine.adjacentWorkArea(in: context) : engine.workArea(in: context) {
                achievedFrame = shiftInside(area, achievedFrame, of: handle)
            }
            let destinationIndex = targetScreenIndex(for: achievedFrame, screens: screens) ?? screenIndex
            switch kind {
            case .half(let landedDirection, let hopped):
                let reachedExpectedScreen = !hopped || destinationIndex == adjacentIndex
                updateState(for: handle) { state in
                    state.maximizeRestore = nil
                    state.lastHalf = reachedExpectedScreen
                        ? TilingHalfState(direction: landedDirection, requestedTarget: target, achievedFrame: achievedFrame)
                        : nil
                }
                if reachedExpectedScreen {
                    splitResize.recordHalfTile(
                        handle,
                        direction: landedDirection,
                        achievedFrame: achievedFrame,
                        screenFrame: screens[destinationIndex].frame
                    )
                } else {
                    splitResize.removeWindow(handle)
                }
            case .maximize:
                updateState(for: handle) { state in
                    state.maximizeRestore = TilingRestoreState(previousFrame: focused.frame, achievedFrame: achievedFrame)
                    state.lastHalf = nil
                }
                splitResize.removeWindow(handle)
            case .center:
                updateState(for: handle) { state in
                    state.maximizeRestore = nil
                    state.lastHalf = nil
                }
                splitResize.removeWindow(handle)
            }
            snapOutline.flash(targetFrame: achievedFrame, from: focused.frame, screens: screens)
        case .restore(let saved):
            let restoreTarget = TilingScreenRules.clampedRestoreFrame(
                saved,
                screens: screens,
                fallbackVisibleFrame: screen.visibleFrame
            )
            // Only drop the saved entry once the restore actually landed, so
            // a failed restore can be retried instead of starting over as a
            // fresh maximize.
            guard let achievedFrame = move(focused, to: restoreTarget) else { return }
            updateState(for: handle) { state in
                state.maximizeRestore = nil
                state.lastHalf = nil
            }
            splitResize.removeWindow(handle)
            snapOutline.flash(targetFrame: achievedFrame, from: focused.frame, screens: screens)
        }
    }

    /// The frame the window landed on, or nil when the move failed. The adapter
    /// re-reads the frame even after a failed AX write, so a window that is
    /// still where it was counts as a failed move. A frame that the app
    /// adjusted, for example to keep a minimum size, still counts as a move.
    private func move(_ window: FocusedWindow, to target: CGRect) -> CGRect? {
        guard let achievedFrame = windowControl.setFrame(target, of: window.handle, from: window.frame),
              !TilingLayoutEngine.isWithinTolerance(achievedFrame, window.frame) else {
            Log.tiling.info("Tiling refused: the window did not move")
            return nil
        }
        return achievedFrame
    }

    /// A window with a minimum size larger than its half can reach past the screen edge.
    private func shiftInside(_ area: CGRect, _ frame: CGRect, of handle: WindowHandle) -> CGRect {
        let shifted = TilingLayoutEngine.shifted(frame, inside: area)
        // A failed move to the other screen leaves the window outside `area`. That is not a size problem.
        guard frame.intersects(area), !TilingLayoutEngine.isWithinTolerance(shifted, frame) else { return frame }
        return windowControl.setFrame(shifted, of: handle, from: frame) ?? frame
    }

    private func updateState(for handle: WindowHandle, _ mutate: (inout WindowTilingState) -> Void) {
        var state = windowStates[handle] ?? WindowTilingState()
        mutate(&state)
        if state.isEmpty {
            windowStates.removeValue(forKey: handle)
            recencyOrder.removeAll { $0 == handle }
            return
        }
        windowStates[handle] = state
        recencyOrder.removeAll { $0 == handle }
        recencyOrder.append(handle)
        while recencyOrder.count > maxTrackedWindows {
            let evicted = recencyOrder.removeFirst()
            windowStates.removeValue(forKey: evicted)
        }
    }

    /// Index (into `screens`) of the screen `windowFrame` overlaps the most,
    /// with main-screen and first-screen fallbacks. Nil only when there are
    /// no screens.
    private func targetScreenIndex(for windowFrame: CGRect, screens: [ScreenGeometry]) -> Int? {
        if let index = ScreenCoordinates.bestScreenIndex(for: windowFrame, screenFrames: screens.map(\.frame)) {
            return index
        }
        if let mainIndex = self.screens.mainIndex, screens.indices.contains(mainIndex) {
            return mainIndex
        }
        return screens.isEmpty ? nil : 0
    }

    /// Index of the screen a second half-press should hop to, or nil
    /// for actions without a direction and when there's no other screen
    /// along that axis.
    private func adjacentScreenIndex(for action: TilingAction, screenIndex: Int, screens: [ScreenGeometry]) -> Int? {
        guard let direction = action.direction else { return nil }
        return TilingScreenRules.adjacentScreenIndex(
            of: screenIndex,
            direction: direction,
            screenFrames: screens.map(\.frame)
        )
    }
}
