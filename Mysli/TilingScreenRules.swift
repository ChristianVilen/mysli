import CoreGraphics

/// Pure `CGRect` screen-geometry helpers for window tiling.
enum TilingScreenRules {
    /// Owner name of Stage Manager's strip/backdrop process. Its windows
    /// never count toward a screen's window count.
    static let stageManagerOwnerName = "WindowManager"

    /// Minimum fraction of the smaller screen's perpendicular span that two
    /// screens must overlap to be considered neighbors along an axis. Keeps a
    /// small corner overlap in an L-shaped layout from causing diagonal hops.
    private static let minimumPerpendicularOverlapFraction: CGFloat = 0.2

    /// A window counts for `screenFrame` if at least half its own area
    /// intersects it; zero-area windows never count. `windows` is expected
    /// to already be filtered to on-screen, layer-0, non-Mysli windows.
    static func windowCount(on screenFrame: CGRect, windows: [WindowInfo]) -> Int {
        windows.filter { window in
            guard window.ownerName != stageManagerOwnerName else { return false }
            let windowArea = window.frame.width * window.frame.height
            guard windowArea > 0 else { return false }
            let intersection = window.frame.intersection(screenFrame)
            guard !intersection.isNull else { return false }
            let intersectionArea = intersection.width * intersection.height
            return intersectionArea >= windowArea * 0.5
        }.count
    }

    /// Index of the screen next to `currentIndex` in `direction`, restricted to
    /// displays with meaningful overlap along the perpendicular axis and
    /// ordered by center along the movement axis with wrap-around.
    ///
    /// Restricting to perpendicular overlap keeps side-by-side monitors from
    /// hopping sideways on `.up`/`.down`, vertically stacked monitors from
    /// hopping vertically on `.left`/`.right`, and L-shaped corner overlaps
    /// from hopping diagonally. Returns nil when no other screen lies along
    /// that axis, or `currentIndex` is out of range.
    static func adjacentScreenIndex(of currentIndex: Int, direction: TilingDirection, screenFrames: [CGRect]) -> Int? {
        guard screenFrames.count >= 2, screenFrames.indices.contains(currentIndex) else { return nil }
        let current = screenFrames[currentIndex]
        let isHorizontal = direction == .left || direction == .right
        let candidates = screenFrames.indices.filter { index in
            if index == currentIndex { return true }
            let candidate = screenFrames[index]
            let overlap: CGFloat
            let minSpan: CGFloat
            if isHorizontal {
                overlap = min(current.maxY, candidate.maxY) - max(current.minY, candidate.minY)
                minSpan = min(current.height, candidate.height)
            } else {
                overlap = min(current.maxX, candidate.maxX) - max(current.minX, candidate.minX)
                minSpan = min(current.width, candidate.width)
            }
            return minSpan > 0 && overlap >= minSpan * minimumPerpendicularOverlapFraction
        }
        guard candidates.count >= 2 else { return nil }
        // Explicit tie-breaks (prefer closest alignment on the secondary axis,
        // then index) so the wrap-around math has one deterministic total order.
        let ordered = candidates.sorted {
            let a = screenFrames[$0], b = screenFrames[$1]
            if isHorizontal {
                return (a.midX, abs(a.midY - current.midY), $0) < (b.midX, abs(b.midY - current.midY), $1)
            } else {
                return (a.midY, abs(a.midX - current.midX), $0) < (b.midY, abs(b.midX - current.midX), $1)
            }
        }
        let step = (direction == .left || direction == .down) ? -1 : 1
        guard let position = ordered.firstIndex(of: currentIndex) else { return nil }
        return ordered[(position + step + ordered.count) % ordered.count]
    }

    /// Returns `frame` unchanged when at least half its area lies inside the
    /// visible frames of `screens` (including windows straddling side-by-side
    /// monitors). Otherwise clamps size and origin into `fallbackVisibleFrame`
    /// so restoring after unplugging or rearranging a display never moves a
    /// window off-screen.
    static func clampedRestoreFrame(
        _ frame: CGRect,
        screens: [ScreenGeometry],
        fallbackVisibleFrame: CGRect
    ) -> CGRect {
        let frameArea = frame.width * frame.height
        if frameArea > 0 {
            let visibleArea = screens.reduce(CGFloat.zero) { total, screen in
                let intersection = frame.intersection(screen.visibleFrame)
                guard !intersection.isNull else { return total }
                return total + intersection.width * intersection.height
            }
            if visibleArea >= frameArea * 0.5 {
                return frame
            }
        }
        let width = min(frame.width, fallbackVisibleFrame.width)
        let height = min(frame.height, fallbackVisibleFrame.height)
        let x = min(max(frame.minX, fallbackVisibleFrame.minX), fallbackVisibleFrame.maxX - width)
        let y = min(max(frame.minY, fallbackVisibleFrame.minY), fallbackVisibleFrame.maxY - height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }
}
