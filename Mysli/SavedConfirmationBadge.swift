import Cocoa

/// Brief floating Liquid Glass confirmation pill ("Saved & Copied") shown after
/// `EditorWindow` saves on Done. Interruptible: showing a new badge closes any prior one.
@MainActor
final class SavedConfirmationBadge: FloatingPanel {
    static let message = "Saved & Copied"
    static let enterScaleKey = "screenshot.savedBadgeScale"

    private static weak var activeBadge: SavedConfirmationBadge?

    private let reduceMotion: () -> Bool
    private let reduceTransparency: () -> Bool
    private var dismissTimer: Timer?
    private var isClosing = false

    let label: NSTextField
    let iconView: NSImageView

    static func show(
        centeredIn anchorFrame: NSRect,
        visibleFrame: CGRect? = NSScreen.main?.visibleFrame,
        reduceMotion: @escaping () -> Bool = { Motion.isReduced },
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    ) {
        activeBadge?.dismissImmediately()
        let badge = SavedConfirmationBadge(
            anchorFrame: anchorFrame,
            visibleFrame: visibleFrame,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency
        )
        activeBadge = badge
        badge.present()
        badge.scheduleDismiss(after: ScreenshotMotion.savedBadgeHoldDuration)
    }

    static func frame(for size: NSSize, anchoredTo anchorFrame: NSRect, in visibleFrame: CGRect?) -> NSRect {
        let origin = NSPoint(
            x: (anchorFrame.midX - size.width / 2).rounded(),
            y: (anchorFrame.midY - size.height / 2).rounded()
        )
        var rect = NSRect(origin: origin, size: size)
        if let visible = visibleFrame, visible.width > 0, visible.height > 0 {
            let margin: CGFloat = 16
            let minX = visible.minX + margin
            let maxX = max(minX, visible.maxX - margin - size.width)
            let minY = visible.minY + margin
            let maxY = max(minY, visible.maxY - margin - size.height)
            rect.origin.x = min(max(rect.origin.x, minX), maxX)
            rect.origin.y = min(max(rect.origin.y, minY), maxY)
        }
        return rect
    }

    init(
        anchorFrame: NSRect,
        visibleFrame: CGRect? = nil,
        reduceMotion: @escaping () -> Bool = { Motion.isReduced },
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
    ) {
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            .applying(.init(hierarchicalColor: .systemGreen))
        let iconView = NSImageView()
        iconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        self.iconView = iconView

        let label = NSTextField(labelWithString: Self.message)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byClipping
        self.label = label

        let stack = NSStackView(views: [iconView, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 18)

        let fitting = stack.fittingSize
        let size = NSSize(width: ceil(fitting.width), height: max(38, ceil(fitting.height)))
        let panelFrame = Self.frame(for: size, anchoredTo: anchorFrame, in: visibleFrame)

        super.init(contentRect: panelFrame)
        ignoresMouseEvents = true

        let background = Self.makeBackground(
            for: stack,
            size: size,
            reducedTransparency: reduceTransparency()
        )
        background.wantsLayer = true
        contentView = background
    }

    func present() {
        let reduced = reduceMotion()
        alphaValue = 0

        if reduced {
            orderFront(nil)
            fadeIn(duration: ScreenshotMotion.savedBadgeReducedDuration, timingFunction: Motion.easeOut)
            return
        }

        let targetFrame = frame
        let startFrame = targetFrame.offsetBy(dx: 0, dy: -8)
        setFrame(startFrame, display: false)
        orderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = ScreenshotMotion.savedBadgeEnterDuration
            ctx.timingFunction = ScreenshotMotion.springCurve
            animator().setFrame(targetFrame, display: true)
            animator().alphaValue = 1
        }

        if let container = contentView, let layer = container.layer {
            let startTransform = layer.scaledAboutCenter(0.88, size: container.bounds.size)
            let spring = ScreenshotMotion.makeSpring(
                keyPath: "transform",
                from: startTransform,
                to: NSValue(caTransform3D: CATransform3DIdentity),
                stiffness: 380,
                damping: 26,
                maxDuration: ScreenshotMotion.savedBadgeEnterDuration
            )
            layer.add(spring, forKey: Self.enterScaleKey)
        }
    }

    func dismissAnimated() {
        guard !isClosing else { return }
        isClosing = true
        dismissTimer?.invalidate()
        dismissTimer = nil

        let reduced = reduceMotion()
        let duration = reduced ? ScreenshotMotion.savedBadgeReducedDuration : ScreenshotMotion.savedBadgeExitDuration
        let exitFrame = reduced ? frame : frame.offsetBy(dx: 0, dy: 6)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = Motion.easeOut
            animator().alphaValue = 0
            if !reduced {
                animator().setFrame(exitFrame, display: true)
            }
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                self?.close()
            }
        })
    }

    func dismissImmediately() {
        isClosing = true
        dismissTimer?.invalidate()
        dismissTimer = nil
        close()
    }

    private func scheduleDismiss(after delay: TimeInterval) {
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.dismissAnimated()
            }
        }
    }

    private static func makeBackground(for content: NSView, size: NSSize, reducedTransparency: Bool) -> NSView {
        let radius = size.height / 2
        if reducedTransparency {
            let fill = NSView(frame: NSRect(origin: .zero, size: size))
            fill.wantsLayer = true
            fill.layer?.cornerRadius = radius
            fill.layer?.masksToBounds = true
            fill.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            content.frame = fill.bounds
            content.autoresizingMask = [.width, .height]
            fill.addSubview(content)
            return fill
        }
        let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
        glass.style = .regular
        glass.cornerRadius = radius
        glass.contentView = content
        return glass
    }
}
