import CoreGraphics
import Foundation

enum TiledSplitSide: Equatable {
    case left
    case right
}

/// Two windows tiled side-by-side on one screen whose shared middle border
/// resizes both windows together when dragged.
///
/// `outerMinX` and `outerMaxX` are immutable anchors captured when the pair is
/// formed so character-grid rounding never ratchets a window inward and a
/// partner hitting its minimum width never stretches past the display edge.
struct TiledSplitPair: Equatable {
    let screenFrame: CGRect
    let left: WindowHandle
    let right: WindowHandle
    var leftFrame: CGRect
    var rightFrame: CGRect
    let outerMinX: CGFloat
    let outerMaxX: CGFloat
    /// Non-negative gap between `left.maxX` and `right.minX` when paired
    /// (typically 0; may be a few points for character-grid apps).
    let gap: CGFloat

    init(
        screenFrame: CGRect,
        left: WindowHandle,
        right: WindowHandle,
        leftFrame: CGRect,
        rightFrame: CGRect,
        outerMinX: CGFloat? = nil,
        outerMaxX: CGFloat? = nil,
        gap: CGFloat? = nil
    ) {
        self.screenFrame = screenFrame
        self.left = left
        self.right = right
        self.leftFrame = leftFrame
        self.rightFrame = rightFrame
        self.outerMinX = outerMinX ?? leftFrame.minX
        self.outerMaxX = outerMaxX ?? rightFrame.maxX
        self.gap = gap ?? max(0, rightFrame.minX - leftFrame.maxX)
    }
}

enum SplitResizeDecision: Equatable {
    case resizePartner(side: TiledSplitSide, target: CGRect)
    case ignore
    case unlink
}

/// Pure geometry rules for coupled side-by-side window resizing.
enum TilingSplitResize {
    /// Maximum initial horizontal/vertical mismatch when pairing two halves
    /// (accommodates character-grid snapping such as Terminal).
    static let pairTolerance: CGFloat = 24
    /// Tolerance for treating an outer edge, vertical span, or live partner
    /// frame as unchanged during a drag.
    static let edgeTolerance: CGFloat = 4
    /// Minimum shared-edge movement required before resizing the partner.
    static let minimumDividerDelta: CGFloat = 1
    /// Minimum width to preserve on the partner window during coupled resizing.
    static let minimumPartnerWidth: CGFloat = 100
    /// Shift on an outer edge or vertical span large enough to treat the
    /// window as dragged or resized out of the side-by-side split.
    static let unlinkThreshold: CGFloat = 40

    static func canPair(left: CGRect, right: CGRect) -> Bool {
        guard left.width > 0, left.height > 0, right.width > 0, right.height > 0 else { return false }
        let horizontalGap = right.minX - left.maxX
        guard abs(horizontalGap) <= pairTolerance else { return false }
        guard abs(left.minY - right.minY) <= pairTolerance,
              abs(left.height - right.height) <= pairTolerance else { return false }
        return min(left.maxY, right.maxY) > max(left.minY, right.minY)
    }

    static func matchesFrame(_ frame: CGRect, expected: CGRect, tolerance: CGFloat) -> Bool {
        abs(frame.minX - expected.minX) <= tolerance
            && abs(frame.maxX - expected.maxX) <= tolerance
            && abs(frame.minY - expected.minY) <= tolerance
            && abs(frame.height - expected.height) <= tolerance
    }

    static func resolveChange(
        side: TiledSplitSide,
        newFrame: CGRect,
        pair: TiledSplitPair
    ) -> SplitResizeDecision {
        let oldFrame = side == .left ? pair.leftFrame : pair.rightFrame
        let outerDelta = side == .left
            ? abs(newFrame.minX - pair.outerMinX)
            : abs(newFrame.maxX - pair.outerMaxX)

        if abs(newFrame.minY - oldFrame.minY) > unlinkThreshold
            || abs(newFrame.height - oldFrame.height) > unlinkThreshold
            || outerDelta > unlinkThreshold {
            return .unlink
        }

        let verticalStable = abs(newFrame.minY - oldFrame.minY) <= edgeTolerance
            && abs(newFrame.height - oldFrame.height) <= edgeTolerance
        guard verticalStable, outerDelta <= edgeTolerance else { return .ignore }

        switch side {
        case .left:
            guard abs(newFrame.maxX - oldFrame.maxX) > minimumDividerDelta else {
                return .ignore
            }
            let targetMinX = (newFrame.maxX + pair.gap).rounded()
            let targetWidth = (pair.outerMaxX - targetMinX).rounded()
            guard targetWidth >= minimumPartnerWidth else { return .ignore }
            let target = CGRect(
                x: targetMinX,
                y: pair.rightFrame.minY,
                width: targetWidth,
                height: pair.rightFrame.height
            )
            return .resizePartner(side: .right, target: target)

        case .right:
            guard abs(newFrame.minX - oldFrame.minX) > minimumDividerDelta else {
                return .ignore
            }
            let targetMaxX = (newFrame.minX - pair.gap).rounded()
            let targetWidth = (targetMaxX - pair.outerMinX).rounded()
            guard targetWidth >= minimumPartnerWidth else { return .ignore }
            let target = CGRect(
                x: pair.outerMinX,
                y: pair.leftFrame.minY,
                width: targetWidth,
                height: pair.leftFrame.height
            )
            return .resizePartner(side: .left, target: target)
        }
    }
}

/// Tracks tiled left/right half slots per screen and couples their shared
/// divider via `WindowFrameObserving` so dragging the middle border resizes
/// both windows together.
@MainActor
final class SplitResizeCoordinator {
    private struct ScreenState {
        var left: (handle: WindowHandle, frame: CGRect)?
        var right: (handle: WindowHandle, frame: CGRect)?
        var pair: TiledSplitPair?

        var isEmpty: Bool { left == nil && right == nil && pair == nil }
    }

    private static let echoSuppressionDuration: TimeInterval = 0.15

    private let windowControl: WindowControlling
    private let observer: WindowFrameObserving
    private let now: () -> Date

    private var stateByScreen: [CGRect: ScreenState] = [:]
    private var suppressedUntil: [WindowHandle: Date] = [:]

    init(
        windowControl: WindowControlling,
        observer: WindowFrameObserving,
        now: @escaping () -> Date = Date.init
    ) {
        self.windowControl = windowControl
        self.observer = observer
        self.now = now
    }

    func recordHalfTile(
        _ handle: WindowHandle,
        direction: TilingDirection,
        achievedFrame: CGRect,
        screenFrame: CGRect
    ) {
        removeWindow(handle)

        guard direction == .left || direction == .right else {
            // Tiling a top/bottom half on this screen breaks any horizontal split on it.
            deactivatePair(on: screenFrame, clearSlots: true)
            return
        }

        // Deactivate any prior pair on this screen before updating a slot so a
        // failed pairing attempt never leaves an old pair observed behind the new window.
        deactivatePair(on: screenFrame, clearSlots: false)

        var screenState = stateByScreen[screenFrame] ?? ScreenState()
        if direction == .left {
            screenState.left = (handle, achievedFrame)
        } else {
            screenState.right = (handle, achievedFrame)
        }
        stateByScreen[screenFrame] = screenState

        guard let left = screenState.left,
              let right = screenState.right,
              left.handle != right.handle else { return }

        let partnerHandle = direction == .left ? right.handle : left.handle
        let partnerExpected = direction == .left ? right.frame : left.frame
        guard let partnerLive = windowControl.frame(of: partnerHandle),
              TilingSplitResize.matchesFrame(partnerLive, expected: partnerExpected, tolerance: TilingSplitResize.pairTolerance) else {
            return
        }

        let leftFrame = direction == .left ? achievedFrame : partnerLive
        let rightFrame = direction == .right ? achievedFrame : partnerLive
        guard TilingSplitResize.canPair(left: leftFrame, right: rightFrame) else { return }

        let pair = TiledSplitPair(
            screenFrame: screenFrame,
            left: left.handle,
            right: right.handle,
            leftFrame: leftFrame,
            rightFrame: rightFrame
        )
        activatePair(pair)
    }

    func removeWindow(_ handle: WindowHandle) {
        for (screenFrame, state) in stateByScreen {
            if let pair = state.pair, pair.left == handle || pair.right == handle {
                deactivatePair(on: screenFrame, clearSlots: false)
            }
        }
        for (screenFrame, var state) in stateByScreen {
            var changed = false
            if state.left?.handle == handle {
                state.left = nil
                changed = true
            }
            if state.right?.handle == handle {
                state.right = nil
                changed = true
            }
            if changed {
                if state.isEmpty {
                    stateByScreen.removeValue(forKey: screenFrame)
                } else {
                    stateByScreen[screenFrame] = state
                }
            }
        }
        suppressedUntil.removeValue(forKey: handle)
    }

    func stopAll() {
        observer.stopAll()
        stateByScreen.removeAll()
        suppressedUntil.removeAll()
    }

    private func activatePair(_ pair: TiledSplitPair) {
        var screenState = stateByScreen[pair.screenFrame] ?? ScreenState()
        screenState.left = (pair.left, pair.leftFrame)
        screenState.right = (pair.right, pair.rightFrame)
        screenState.pair = pair
        stateByScreen[pair.screenFrame] = screenState

        for handle in [pair.left, pair.right] {
            observer.observe(
                handle,
                onFrameChanged: { [weak self] in
                    self?.handleFrameChanged(for: handle)
                },
                onDestroyed: { [weak self] in
                    self?.removeWindow(handle)
                }
            )
        }
    }

    private func deactivatePair(on screenFrame: CGRect, clearSlots: Bool) {
        guard var screenState = stateByScreen[screenFrame] else { return }
        if let pair = screenState.pair {
            screenState.pair = nil
            observer.stopObserving(pair.left)
            observer.stopObserving(pair.right)
            suppressedUntil.removeValue(forKey: pair.left)
            suppressedUntil.removeValue(forKey: pair.right)
        }
        if clearSlots {
            screenState.left = nil
            screenState.right = nil
        }
        if screenState.isEmpty {
            stateByScreen.removeValue(forKey: screenFrame)
        } else {
            stateByScreen[screenFrame] = screenState
        }
    }

    private func handleFrameChanged(for handle: WindowHandle) {
        if let suppressed = suppressedUntil[handle], now() < suppressed {
            return
        }
        guard let (screenFrame, pair, side) = activePair(containing: handle) else { return }
        guard let newFrame = windowControl.frame(of: handle) else {
            removeWindow(handle)
            return
        }

        switch TilingSplitResize.resolveChange(side: side, newFrame: newFrame, pair: pair) {
        case .ignore:
            return
        case .unlink:
            deactivatePair(on: screenFrame, clearSlots: true)
        case .resizePartner(let partnerSide, let target):
            let partnerHandle = partnerSide == .left ? pair.left : pair.right
            let expectedPartner = partnerSide == .left ? pair.leftFrame : pair.rightFrame

            guard let livePartner = windowControl.frame(of: partnerHandle),
                  TilingSplitResize.matchesFrame(livePartner, expected: expectedPartner, tolerance: TilingSplitResize.edgeTolerance) else {
                deactivatePair(on: screenFrame, clearSlots: true)
                return
            }

            // Stamp before and after the synchronous AX write so neither a
            // re-entrant callback nor a delayed async echo triggers ping-pong.
            suppressedUntil[partnerHandle] = now().addingTimeInterval(Self.echoSuppressionDuration)
            guard var achievedPartner = windowControl.setFrame(target, of: partnerHandle, from: livePartner) else {
                deactivatePair(on: screenFrame, clearSlots: true)
                return
            }

            // If the right partner hit its app minimum width and spilled past
            // the outer display edge, pull it back inside `outerMaxX` so it
            // does not bleed onto an adjacent monitor.
            if partnerSide == .right, achievedPartner.maxX > pair.outerMaxX + TilingSplitResize.edgeTolerance {
                let clampedOriginX = (pair.outerMaxX - achievedPartner.width).rounded()
                let clampedTarget = CGRect(
                    x: clampedOriginX,
                    y: achievedPartner.minY,
                    width: achievedPartner.width,
                    height: achievedPartner.height
                )
                if let clampedAchieved = windowControl.setFrame(clampedTarget, of: partnerHandle, from: achievedPartner) {
                    achievedPartner = clampedAchieved
                }
            }

            suppressedUntil[partnerHandle] = now().addingTimeInterval(Self.echoSuppressionDuration)

            var updated = pair
            if side == .left {
                updated.leftFrame = newFrame
                updated.rightFrame = achievedPartner
            } else {
                updated.rightFrame = newFrame
                updated.leftFrame = achievedPartner
            }
            stateByScreen[screenFrame] = ScreenState(
                left: (updated.left, updated.leftFrame),
                right: (updated.right, updated.rightFrame),
                pair: updated
            )
        }
    }

    private func activePair(containing handle: WindowHandle) -> (CGRect, TiledSplitPair, TiledSplitSide)? {
        for (screenFrame, state) in stateByScreen {
            guard let pair = state.pair else { continue }
            if pair.left == handle { return (screenFrame, pair, .left) }
            if pair.right == handle { return (screenFrame, pair, .right) }
        }
        return nil
    }
}
