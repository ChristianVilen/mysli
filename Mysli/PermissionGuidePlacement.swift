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
