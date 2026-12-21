import CoreGraphics

/// The screen math shared across features, kept as a neutral,
/// dependency-free namespace so window tiling, selection, and the CG/AX
/// adapters can call it without depending on each other. Owns the vertical
/// flip every top-left/bottom-left conversion uses — CG (window server) and
/// AX (Accessibility) have a top-left global origin; NS (AppKit) bottom-left
/// — and the "which screen owns this rect" rule.
enum ScreenCoordinates {
    static func flipVertical(_ frame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: frame.origin.x,
            y: primaryScreenHeight - frame.origin.y - frame.height,
            width: frame.width,
            height: frame.height
        )
    }

    /// CG capture rect for a selection made on `screenFrame` (`rect` is
    /// view-local, bottom-left origin): offset to global NS coordinates, then
    /// flip against the primary screen's height.
    static func cgRect(forSelection rect: CGRect, inScreenFrame screenFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
        let globalNS = CGRect(
            x: screenFrame.origin.x + rect.origin.x,
            y: screenFrame.origin.y + rect.origin.y,
            width: rect.width,
            height: rect.height
        )
        return flipVertical(globalNS, primaryScreenHeight: primaryHeight)
    }

    /// Maps a rect in view-local points (origin bottom-left, inside `boundsSize`)
    /// to top-left image pixel coordinates clamped to `imagePixelSize`. Edges
    /// are rounded rather than origin and size so the far edge cannot drift a
    /// pixel. Returns nil when inputs are degenerate or the clamped crop is empty.
    static func clampedPixelRect(for rect: CGRect, in boundsSize: CGSize, imagePixelSize: CGSize) -> CGRect? {
        guard !rect.isNull, rect.width > 0, rect.height > 0,
              boundsSize.width > 0, boundsSize.height > 0,
              imagePixelSize.width > 0, imagePixelSize.height > 0 else { return nil }
        let scaleX = imagePixelSize.width / boundsSize.width
        let scaleY = imagePixelSize.height / boundsSize.height

        let left = min(max((rect.minX * scaleX).rounded(), 0), imagePixelSize.width)
        let right = min(max((rect.maxX * scaleX).rounded(), 0), imagePixelSize.width)
        let top = min(max(((boundsSize.height - rect.maxY) * scaleY).rounded(), 0), imagePixelSize.height)
        let bottom = min(max(((boundsSize.height - rect.minY) * scaleY).rounded(), 0), imagePixelSize.height)

        let width = right - left
        let height = bottom - top
        guard width > 0, height > 0 else { return nil }
        return CGRect(x: left, y: top, width: width, height: height)
    }

    /// Index of the screen `rect` overlaps the most; ties break toward the
    /// lowest index. Nil when there's no overlap at all — the caller falls
    /// back to a default screen. Even a sliver of overlap makes that screen
    /// the answer: a window has to be tiled somewhere, and a selected
    /// window's capture has to be attributed to some screen.
    static func bestScreenIndex(for rect: CGRect, screenFrames: [CGRect]) -> Int? {
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, screenFrame) in screenFrames.enumerated() {
            let intersection = screenFrame.intersection(rect)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            guard area > 0 else { continue }
            if bestIndex == nil || area > bestArea {
                bestIndex = index
                bestArea = area
            }
        }
        return bestIndex
    }
}
