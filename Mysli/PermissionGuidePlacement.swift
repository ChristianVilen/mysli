import CoreGraphics

enum PermissionGuidePlacement {
    static let gap: CGFloat = 12

    /// All rects are in AppKit screen coordinates (origin bottom-left). `offset` is the move by hand from the
    /// default place. The whole panel stays inside `visible`.
    static func frame(settings: CGRect?, panel: CGSize, visible: CGRect, offset: CGVector) -> CGRect {
        let place = defaultOrigin(settings: settings, panel: panel, visible: visible)
        let x = min(max(place.x + offset.dx, visible.minX), visible.maxX - panel.width)
        let y = min(max(place.y + offset.dy, visible.minY), visible.maxY - panel.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: panel)
    }

    private static func defaultOrigin(settings: CGRect?, panel: CGSize, visible: CGRect) -> CGPoint {
        guard let settings, let x = sideX(of: settings, panel: panel, visible: visible) else {
            return CGPoint(x: visible.maxX - gap - panel.width, y: visible.maxY - gap - panel.height)
        }
        return CGPoint(x: x, y: settings.maxY - panel.height)
    }

    private static func sideX(of settings: CGRect, panel: CGSize, visible: CGRect) -> CGFloat? {
        let right = settings.maxX + gap
        if right + panel.width <= visible.maxX { return right }
        let left = settings.minX - gap - panel.width
        return left >= visible.minX ? left : nil
    }
}

/// The move by hand from the default place. It lasts until the guide closes, and Mysli saves nothing.
struct PermissionGuideMove {
    private(set) var offset = CGVector.zero
    private var offsetAtStart: CGVector?
    var isMoving: Bool { offsetAtStart != nil }

    mutating func began() {
        offsetAtStart = offset
    }

    /// `distance` is from where the move began.
    mutating func moved(by distance: CGSize) {
        guard let start = offsetAtStart else { return }
        offset = CGVector(dx: start.dx + distance.width, dy: start.dy + distance.height)
    }

    /// Keeps only the part of the move that the visible area let through. Otherwise a panel pushed past
    /// the screen edge would stay at the edge when System Settings moves away from it. Without a visible
    /// area, which means no screen, the offset stays as it is.
    mutating func ended(settings: CGRect?, panel: CGSize, visible: CGRect?) {
        offsetAtStart = nil
        guard let visible else { return }
        let placed = PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible, offset: offset)
        let unmoved = PermissionGuidePlacement.frame(settings: settings, panel: panel, visible: visible, offset: .zero)
        offset = CGVector(dx: placed.minX - unmoved.minX, dy: placed.minY - unmoved.minY)
    }
}
