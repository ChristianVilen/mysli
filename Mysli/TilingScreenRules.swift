import CoreGraphics

/// Screen-geometry rules the tiling feature needs and the layout engine
/// deliberately doesn't own. Pure `CGRect` math with no AppKit or
/// Accessibility dependency, so they stay easy to unit test.
enum TilingScreenRules {
    /// Owner name of Stage Manager's strip/backdrop process. Its windows
    /// never count toward a screen's window count.
    static let stageManagerOwnerName = "WindowManager"

    /// A window counts for `screenFrame` if at least half its own area
    /// intersects it; zero-area windows never count. `windows` is expected
    /// to already be filtered to on-screen, layer-0, non-Mysli windows.
    /// Accepted v1 limitation: a window wider than twice the screen never
    /// clears the threshold, so it counts on no screen.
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

    /// Index of the screen next to `currentIndex` in `direction`, ordered by
    /// center along that axis with wrap-around — so with two screens, any
    /// direction gives the other one. In NS coordinates (bottom-left origin),
    /// `.up` steps toward higher `midY` and `.down` toward lower `midY`.
    /// Returns nil when there is no other screen to hop to, or `currentIndex`
    /// is out of range.
    static func adjacentScreenIndex(of currentIndex: Int, direction: TilingDirection, screenFrames: [CGRect]) -> Int? {
        guard screenFrames.count >= 2, screenFrames.indices.contains(currentIndex) else { return nil }
        // Explicit secondary-axis and index tie-breaks: Swift's sort is not
        // guaranteed stable, and the wrap-around math needs one total order.
        let isHorizontal = direction == .left || direction == .right
        let ordered = screenFrames.indices.sorted {
            let a = screenFrames[$0], b = screenFrames[$1]
            return isHorizontal
                ? (a.midX, a.midY, $0) < (b.midX, b.midY, $1)
                : (a.midY, a.midX, $0) < (b.midY, b.midX, $1)
        }
        let step = (direction == .left || direction == .down) ? -1 : 1
        guard let position = ordered.firstIndex(of: currentIndex) else { return nil }
        return ordered[(position + step + ordered.count) % ordered.count]
    }
}
