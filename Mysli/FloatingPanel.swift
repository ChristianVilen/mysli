import Cocoa

/// Keeps `isReleasedWhenClosed` false so callers can close panels and let ARC release them.
class FloatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
    }

    /// Writes alpha through a zero-duration animation, which also replaces
    /// any fade still in flight. A plain `alphaValue =` would be overwritten
    /// by the running animation on its next tick.
    func setAlphaImmediately(_ value: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            animator().alphaValue = value
        }
    }

    func fadeIn(duration: TimeInterval, timingFunction: CAMediaTimingFunction? = nil) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = timingFunction
            animator().alphaValue = 1
        }
    }

    func animateEntranceScale(
        key: String,
        fromScale: CGFloat,
        fallbackSize: NSSize,
        duration: CFTimeInterval,
        bounce: CGFloat
    ) {
        clearEntranceAnimation(key: key)
        guard let layer = contentView?.layer else { return }
        let size = layer.bounds.size == .zero ? fallbackSize : layer.bounds.size
        let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
        spring.keyPath = "transform"
        spring.fromValue = layer.scaledAboutCenter(fromScale, size: size)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: key)
    }

    func clearEntranceAnimation(key: String) {
        guard let layer = contentView?.layer else { return }
        layer.removeAnimation(forKey: key)
        Motion.withoutAnimation {
            layer.transform = CATransform3DIdentity
        }
    }
}
