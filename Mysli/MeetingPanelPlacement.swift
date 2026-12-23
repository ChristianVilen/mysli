import CoreGraphics

/// Where the window and the pill in it are.
struct MeetingPanelPlace {
    let frame: CGRect
    let pillHeight: CGFloat
    /// Between the pill and an open drawer. Also set while the drawer is closed, because it can still be on its way in.
    let gap: CGFloat
    let pillTopRight: CGPoint
    /// Where the drawer is, or would be when it opens.
    var drawerAbove: Bool

    var drawerHeight: CGFloat { max(0, frame.height - pillHeight - gap) }

    /// Only the pill, where it is now.
    var closed: MeetingPanelPlace {
        MeetingPanelPlace(frame: CGRect(x: frame.minX, y: pillTopRight.y - pillHeight, width: frame.width, height: pillHeight),
                          pillHeight: pillHeight, gap: gap, pillTopRight: pillTopRight, drawerAbove: drawerAbove)
    }
}

/// Pure geometry for the pill and its drawer, in NS coordinates (bottom-left origin).
enum MeetingPanelPlacement {
    static let inset: CGFloat = 16
    /// Only a panel with notes goes through `fitted(…)`. The upper limit keeps a panel with only
    /// the transcript, pill included, inside a 13-inch MacBook Air's visible height (about 860 points).
    static let drawerHeights: ClosedRange<CGFloat> = 140...800
    static let defaultDrawerHeight: CGFloat = 280
    /// Between the two pieces of glass. The solid panel is one shape and has no gap.
    static let drawerGap: CGFloat = 8

    /// The pill's top-right corner: the saved corner, moved so the whole pill lies in the
    /// visible frame of the screen it is on. With no saved corner, or one on no screen (a
    /// display was unplugged), the top-right of the primary screen's visible frame, `inset` in.
    /// Anchored top-right, so the pill grows to the left when a state makes it wider.
    /// AppKit keeps only titled windows on screen, so this borderless panel clamps itself.
    static func pillTopRight(saved: CGPoint?, pillSize: CGSize, screens: [ScreenGeometry]) -> CGPoint? {
        if let saved, let screen = screen(of: pillRect(topRight: saved, size: pillSize), in: screens) {
            let visible = screen.visibleFrame
            return CGPoint(x: min(max(saved.x, visible.minX + pillSize.width), visible.maxX),
                           y: min(max(saved.y, visible.minY + pillSize.height), visible.maxY))
        }
        guard let primary = screens.first?.visibleFrame else { return nil }
        return CGPoint(x: primary.maxX - inset, y: primary.maxY - inset)
    }

    /// The window frame for the pill plus, when open, the drawer. The drawer opens below the
    /// pill, or above it when it would not fit below on the pill's screen.
    static func frame(pillTopRight: CGPoint, pillSize: CGSize, drawerHeight: CGFloat?, gap: CGFloat,
                      screens: [ScreenGeometry]) -> (frame: CGRect, drawerAbove: Bool) {
        let pill = pillRect(topRight: pillTopRight, size: pillSize)
        guard let drawerHeight else { return (pill, false) }
        let bottom = screen(of: pill, in: screens)?.visibleFrame.minY ?? -.infinity
        let extent = gap + drawerHeight
        let drawerAbove = pill.minY - extent < bottom
        let frame = CGRect(x: pill.minX, y: drawerAbove ? pill.minY : pill.minY - extent,
                           width: pill.width, height: pill.height + extent)
        return (frame, drawerAbove)
    }

    /// The drawer on its way out of the pill, while the window reaches `extent` beyond the inner edge of the pill.
    /// `start` is the distance from that edge to the drawer, and less than 0 is inside the pill. The drawer ends at the
    /// edge of the window. A drawer without a gap does not come out as a drop: it always starts at the pill.
    static func drop(extent: CGFloat, gap: CGFloat) -> (start: CGFloat, openness: CGFloat) {
        guard gap > 0 else { return (0, 1) }
        let openness = min(max(extent / drawerHeights.lowerBound, 0), 1)
        // A shorter piece has smaller corners, and they would stick out of the corners of the pill.
        let inside = 2 * MeetingControlsPanel.Layout.cornerRadius
        return ((gap + inside) * openness - inside, openness)
    }

    static func clampedDrawerHeight(_ height: CGFloat) -> CGFloat {
        min(max(height, drawerHeights.lowerBound), drawerHeights.upperBound)
    }

    static let notesWidths: ClosedRange<CGFloat> = 460...900
    /// The notes and the transcript share the drawer, so it is never shorter than this with notes.
    static let minimumNotesDrawerHeight: CGFloat = 380

    static func clampedNotesWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, notesWidths.lowerBound), notesWidths.upperBound)
    }

    /// Moves and shrinks a frame with notes into the visible frame of the screen it is on, and
    /// moves the pill's corner by the same amount, so a drag starts and saves where the pill is.
    static func fitted(_ frame: CGRect, pillTopRight: CGPoint, drawerAbove: Bool,
                       screens: [ScreenGeometry]) -> (frame: CGRect, pillTopRight: CGPoint) {
        guard let visible = screen(of: frame, in: screens)?.visibleFrame else { return (frame, pillTopRight) }
        let width = min(frame.width, visible.width)
        let height = min(frame.height, visible.height)
        let fitted = CGRect(x: min(max(frame.minX, visible.minX), visible.maxX - width),
                            y: min(max(frame.minY, visible.minY), visible.maxY - height),
                            width: width, height: height)
        let pillMoved = drawerAbove ? fitted.minY - frame.minY : fitted.maxY - frame.maxY
        return (fitted, CGPoint(x: pillTopRight.x + fitted.maxX - frame.maxX, y: pillTopRight.y + pillMoved))
    }

    private static func pillRect(topRight: CGPoint, size: CGSize) -> CGRect {
        CGRect(x: topRight.x - size.width, y: topRight.y - size.height, width: size.width, height: size.height)
    }

    private static func screen(of rect: CGRect, in screens: [ScreenGeometry]) -> ScreenGeometry? {
        let overlaps = screens.map { (screen: $0, area: area($0.frame.intersection(rect))) }
        return overlaps.filter { $0.area > 0 }.max { $0.area < $1.area }?.screen
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }
}

struct TranscriptFollow: Equatable {
    private(set) var isFollowing = true
    private(set) var unseenRows = 0

    mutating func scrolled(lastRowVisible: Bool) {
        isFollowing = lastRowVisible
        if lastRowVisible { unseenRows = 0 }
    }

    mutating func rowsChanged(from old: Int, to new: Int) {
        guard !isFollowing else { return }
        unseenRows += max(0, new - old)
    }

    mutating func returnToLive() {
        isFollowing = true
        unseenRows = 0
    }

    var returnToLiveTitle: String? {
        isFollowing ? nil : MeetingPanelCopy.returnToLive(newRows: unseenRows)
    }
}
