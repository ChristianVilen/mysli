import CoreGraphics

enum TilingAction: Equatable {
    case half(TilingDirection)
    case maximize
    case center

    var direction: TilingDirection? {
        if case .half(let direction) = self { return direction }
        return nil
    }
}

enum TilingDirection: Equatable {
    case left
    case right
    case up
    case down

    var opposite: TilingDirection {
        switch self {
        case .left: .right
        case .right: .left
        case .up: .down
        case .down: .up
        }
    }
}

/// Destination screen metadata for a cross-display half hop.
struct TilingAdjacentScreen: Equatable {
    let visibleFrame: CGRect
    /// Visible normal windows that will be on this screen once the hopping
    /// window arrives (existing count + 1).
    let windowCount: Int
}

/// All rectangles the engine takes and returns are in the same coordinate
/// space as `NSScreen.visibleFrame` (global, bottom-left origin). Converting
/// to/from Accessibility (top-left origin) coordinates is the caller's job.
struct TilingContext {
    let visibleFrame: CGRect
    /// Visible normal windows on that screen, including the window being tiled.
    let windowCount: Int
    let stageManagerEnabled: Bool
    /// Next screen along the pressed axis, wrapping. Nil when there is no other
    /// screen along that axis or the action has no direction.
    let adjacent: TilingAdjacentScreen?

    /// With a single window Stage Manager hides its strip, so tiling can use
    /// the full visible frame even when Stage Manager is on.
    var stageStripTakesSpace: Bool {
        stageManagerEnabled && windowCount >= 2
    }
}

/// Kind of move produced by `TilingLayoutEngine`, telling the controller what
/// per-window bookkeeping to update once the move actually lands.
enum TilingMoveKind: Equatable {
    /// Landed on `direction`'s half of the destination screen (for a cross-bezel
    /// hop, this is the opposite of the pressed direction).
    case half(TilingDirection, hopped: Bool)
    case maximize
    case center
}

/// What the caller should do to a window in response to a tiling action.
/// The engine decides; the caller owns per-window bookkeeping.
enum TilingResolution: Equatable {
    case move(to: CGRect, kind: TilingMoveKind)
    case restore(to: CGRect)
}

/// Per-window state kept between a maximize press and whatever press
/// restores it: the frame the window had right before maximizing, and the
/// frame it actually landed on. The two can differ — some apps snap sizes
/// (Terminal's character grid) — so "already maximized" has to be judged
/// against what's really on screen, not the frame Mysli requested.
struct TilingRestoreState: Equatable {
    let previousFrame: CGRect
    let achievedFrame: CGRect
}

/// Per-window state kept after a half-tile: which half the window landed on,
/// the ideal target that produced it, and the actual frame it achieved. Lets
/// grid-snapping or min-size apps step across displays on a repeat press while
/// still refitting on the current display when the work area changes (for
/// example, when the Stage Manager strip appears or the Dock moves).
struct TilingHalfState: Equatable {
    let direction: TilingDirection
    let requestedTarget: CGRect
    let achievedFrame: CGRect
}

/// Pure, stateless window-tiling layout math and per-action decisions.
struct TilingLayoutEngine {
    /// Fraction of `visibleFrame.width` reserved on the left for the Stage
    /// Manager strip when the strip is active.
    private static let stageManagerLeftInsetFraction: CGFloat = 0.07
    /// Fraction of `visibleFrame.height` reserved at the top, bottom, and
    /// right (each) when the Stage Manager strip is active. Height-based
    /// for all three so the gaps come out equal in points.
    private static let stageManagerEdgeInsetFraction: CGFloat = 0.01

    /// Tolerance, in points, for judging whether a window "is" at some
    /// target frame. The Accessibility API doesn't position windows with
    /// exact precision, so an exact equality check would never match.
    private static let frameMatchTolerance: CGFloat = 2.0

    func workArea(in context: TilingContext) -> CGRect {
        Self.workArea(for: context.visibleFrame, stageStripTakesSpace: context.stageStripTakesSpace)
    }

    func adjacentWorkArea(in context: TilingContext) -> CGRect? {
        context.adjacent.map {
            Self.workArea(for: $0.visibleFrame,
                          stageStripTakesSpace: context.stageManagerEnabled && $0.windowCount >= 2)
        }
    }

    /// Moves `frame` inside `area` without a resize. The top left corner of a
    /// frame that is larger than `area` stays visible, because the title bar is there.
    static func shifted(_ frame: CGRect, inside area: CGRect) -> CGRect {
        CGRect(
            x: max(min(frame.minX, area.maxX - frame.width), area.minX),
            y: min(max(frame.minY, area.minY), area.maxY - frame.height),
            width: frame.width,
            height: frame.height
        )
    }

    static func workArea(for visibleFrame: CGRect, stageStripTakesSpace: Bool) -> CGRect {
        guard stageStripTakesSpace else { return visibleFrame }
        let leftInset = (stageManagerLeftInsetFraction * visibleFrame.width).rounded()
        let edgeInset = (stageManagerEdgeInsetFraction * visibleFrame.height).rounded()
        return CGRect(
            x: visibleFrame.minX + leftInset,
            y: visibleFrame.minY + edgeInset,
            width: visibleFrame.width - leftInset - edgeInset,
            height: visibleFrame.height - 2 * edgeInset
        )
    }

    /// Nil means do nothing (already at destination with nowhere to hop, or
    /// center on an already maximize-sized window).
    func resolve(
        action: TilingAction,
        currentFrame: CGRect,
        restoreState: TilingRestoreState?,
        lastHalf: TilingHalfState?,
        context: TilingContext
    ) -> TilingResolution? {
        switch action {
        case .half(let direction):
            return resolveHalf(direction, currentFrame: currentFrame, lastHalf: lastHalf, context: context)
        case .maximize:
            if let restoreState, Self.isWithinTolerance(currentFrame, restoreState.achievedFrame) {
                return .restore(to: restoreState.previousFrame)
            }
            let target = workArea(in: context)
            if Self.isWithinTolerance(currentFrame, target) {
                return nil
            }
            return .move(to: target, kind: .maximize)
        case .center:
            let area = workArea(in: context)
            if Self.isWithinTolerance(currentFrame.size, area.size) {
                return nil
            }
            if let restoreState, Self.isWithinTolerance(currentFrame, restoreState.achievedFrame) {
                return nil
            }
            let idealX = (area.midX - currentFrame.width / 2).rounded()
            let idealY = (area.midY - currentFrame.height / 2).rounded()
            // Keep the title bar below the menu bar when centering a window taller than the area.
            let clampedY = min(idealY, area.maxY - currentFrame.height)
            let centered = CGRect(
                x: idealX,
                y: clampedY,
                width: currentFrame.width,
                height: currentFrame.height
            )
            if Self.isWithinTolerance(currentFrame, centered) {
                return nil
            }
            return .move(to: centered, kind: .center)
        }
    }

    private func resolveHalf(
        _ direction: TilingDirection,
        currentFrame: CGRect,
        lastHalf: TilingHalfState?,
        context: TilingContext
    ) -> TilingResolution? {
        let target = Self.halfFrame(direction, of: workArea(in: context))
        let matchesLastHalf: Bool
        if let lastHalf,
           lastHalf.direction == direction,
           Self.isWithinTolerance(target, lastHalf.requestedTarget),
           Self.isWithinTolerance(currentFrame, lastHalf.achievedFrame) {
            matchesLastHalf = true
        } else {
            matchesLastHalf = false
        }
        let alreadyAtTarget = Self.isWithinTolerance(currentFrame, target) || matchesLastHalf
        if alreadyAtTarget {
            guard let adjacentArea = adjacentWorkArea(in: context) else { return nil }
            // Step across the shared bezel onto the adjacent screen's near half
            // (e.g. L-right + Right -> R-left, L-left + Left -> R-right).
            let landedDirection = direction.opposite
            return .move(to: Self.halfFrame(landedDirection, of: adjacentArea), kind: .half(landedDirection, hopped: true))
        }
        return .move(to: target, kind: .half(direction, hopped: false))
    }

    static func halfFrame(_ direction: TilingDirection, of visibleFrame: CGRect) -> CGRect {
        switch direction {
        case .left:
            let width = floor(visibleFrame.width / 2)
            return CGRect(
                x: visibleFrame.minX,
                y: visibleFrame.minY,
                width: width,
                height: visibleFrame.height
            )
        case .right:
            let leftWidth = floor(visibleFrame.width / 2)
            let x = visibleFrame.minX + leftWidth
            return CGRect(
                x: x,
                y: visibleFrame.minY,
                width: visibleFrame.maxX - x,
                height: visibleFrame.height
            )
        case .down:
            let height = floor(visibleFrame.height / 2)
            return CGRect(
                x: visibleFrame.minX,
                y: visibleFrame.minY,
                width: visibleFrame.width,
                height: height
            )
        case .up:
            let bottomHeight = floor(visibleFrame.height / 2)
            let y = visibleFrame.minY + bottomHeight
            return CGRect(
                x: visibleFrame.minX,
                y: y,
                width: visibleFrame.width,
                height: visibleFrame.maxY - y
            )
        }
    }

    static func isWithinTolerance(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= frameMatchTolerance
            && abs(lhs.origin.y - rhs.origin.y) <= frameMatchTolerance
            && isWithinTolerance(lhs.size, rhs.size)
    }

    static func isWithinTolerance(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width - rhs.width) <= frameMatchTolerance
            && abs(lhs.height - rhs.height) <= frameMatchTolerance
    }

    static func isWithinTolerance(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
        abs(lhs.x - rhs.x) <= frameMatchTolerance
            && abs(lhs.y - rhs.y) <= frameMatchTolerance
    }
}
