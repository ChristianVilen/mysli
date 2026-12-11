import Cocoa

/// Timings, spring curves, and pure transition geometry for screenshot capture,
/// the floating thumbnail stack, Combine choreography, and `EditorWindow`.
enum ScreenshotMotion {
    static let springCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.12, 0.36, 1.0)

    static let shutterDuration: CFTimeInterval = 0.24
    static let shutterReducedDuration: CFTimeInterval = 0.18

    static let flyInDuration: CFTimeInterval = 0.28
    static let flyInReducedDuration: CFTimeInterval = 0.16
    static let repositionDuration: CFTimeInterval = 0.24

    static let combineMergeDuration: CFTimeInterval = 0.18
    static let combineSettleDuration: CFTimeInterval = 0.26
    static let combineReducedDuration: CFTimeInterval = 0.16
    static let sheenDuration: CFTimeInterval = 0.30

    static let editorOpenDuration: CFTimeInterval = 0.24
    static let editorOpenReducedDuration: CFTimeInterval = 0.16

    static let savedBadgeEnterDuration: CFTimeInterval = 0.20
    static let savedBadgeExitDuration: CFTimeInterval = 0.18
    static let savedBadgeReducedDuration: CFTimeInterval = 0.14
    static let savedBadgeHoldDuration: TimeInterval = 0.95

    static func makeSpring(
        keyPath: String,
        from fromValue: Any,
        to toValue: Any,
        stiffness: CGFloat = 340,
        damping: CGFloat = 26,
        mass: CGFloat = 1,
        maxDuration: CFTimeInterval = 0.30
    ) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.fromValue = fromValue
        spring.toValue = toValue
        spring.stiffness = stiffness
        spring.damping = damping
        spring.mass = mass
        spring.duration = min(spring.settlingDuration, maxDuration)
        return spring
    }

    /// Starting frame for a new thumbnail flying into the bottom-right stack.
    /// Offset inward toward the screen center and clamped inside `visibleFrame`.
    static func flyInStartFrame(for targetFrame: NSRect, in visibleFrame: CGRect) -> NSRect {
        clamp(targetFrame.offsetBy(dx: -56, dy: 34), inside: visibleFrame)
    }

    /// Midpoint frame where two adjacent thumbnails slide together during Combine,
    /// clamped inside `visibleFrame` so a tall combined card never starts off-screen.
    static func combineMergeFrame(for panelFrame: NSRect, upper: NSRect, lower: NSRect, in visibleFrame: CGRect) -> NSRect {
        let midY = (upper.midY + lower.midY) / 2
        let centered = NSRect(
            x: panelFrame.origin.x,
            y: (midY - panelFrame.height / 2).rounded(),
            width: panelFrame.width,
            height: panelFrame.height
        )
        return clamp(centered, inside: visibleFrame)
    }

    /// Starting origin for `EditorWindow` when opening from a thumbnail.
    /// Keeps the window's final size so fixed-frame subviews never clip or reflow,
    /// while gliding from a short vector toward the clicked thumbnail.
    static func editorOpenStartOrigin(from sourceFrame: NSRect?, to targetFrame: NSRect) -> NSPoint {
        guard let sourceFrame else {
            return NSPoint(x: targetFrame.origin.x, y: targetFrame.origin.y - 12)
        }
        let dx = sourceFrame.midX - targetFrame.midX
        let dy = sourceFrame.midY - targetFrame.midY
        let distance = hypot(dx, dy)
        guard distance > 0.5 else { return targetFrame.origin }

        let maxShift: CGFloat = 48
        let shift = min(distance * 0.22, maxShift)
        let scale = shift / distance
        return NSPoint(
            x: (targetFrame.origin.x + dx * scale).rounded(),
            y: (targetFrame.origin.y + dy * scale).rounded()
        )
    }

    static func clamp(_ rect: NSRect, inside bounds: CGRect) -> NSRect {
        guard bounds.width > 0, bounds.height > 0 else { return rect }
        let minX = bounds.minX
        let maxX = max(minX, bounds.maxX - rect.width)
        let minY = bounds.minY
        let maxY = max(minY, bounds.maxY - rect.height)
        return NSRect(
            x: min(max(rect.origin.x, minX), maxX),
            y: min(max(rect.origin.y, minY), maxY),
            width: rect.width,
            height: rect.height
        )
    }
}

extension CALayer {
    /// Spring-animates `transform` from a centered `scale` back to identity.
    func springScale(
        from scale: CGFloat,
        size: CGSize,
        stiffness: CGFloat = 340,
        damping: CGFloat = 26,
        maxDuration: CFTimeInterval = 0.30,
        key: String
    ) {
        let spring = ScreenshotMotion.makeSpring(
            keyPath: "transform",
            from: scaledAboutCenter(scale, size: size),
            to: NSValue(caTransform3D: CATransform3DIdentity),
            stiffness: stiffness,
            damping: damping,
            maxDuration: maxDuration
        )
        add(spring, forKey: key)
    }
}
