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
        let ordered: [Int]
        let step: Int
        switch direction {
        case .left, .right:
            ordered = screenFrames.indices.sorted {
                (screenFrames[$0].midX, screenFrames[$0].midY, $0) < (screenFrames[$1].midX, screenFrames[$1].midY, $1)
            }
            step = direction == .left ? -1 : 1
        case .up, .down:
            ordered = screenFrames.indices.sorted {
                (screenFrames[$0].midY, screenFrames[$0].midX, $0) < (screenFrames[$1].midY, screenFrames[$1].midX, $1)
            }
            step = direction == .down ? -1 : 1
        }
        guard let position = ordered.firstIndex(of: currentIndex) else { return nil }
        return ordered[(position + step + ordered.count) % ordered.count]
    }
}
