import Cocoa

/// Sliding matched-geometry selection pill drawn behind table rows in floating list panels
/// so arrow-key and pointer moves glide smoothly instead of snapping.
final class SlidingSelectionHighlightView: NSView {
    struct Style: Equatable, Sendable {
        let horizontalInset: CGFloat
        let verticalInset: CGFloat
        let cornerRadius: CGFloat
        let springDuration: CFTimeInterval
        let springBounce: CGFloat
    }

    static let slidePositionKey = "floatingList.selection.position"
    static let slideBoundsKey = "floatingList.selection.bounds"

    private let style: Style

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.selectedContentBackgroundColor.cgColor
        }
        layer?.cornerRadius = style.cornerRadius
    }

    func move(toRowRect rowRect: NSRect, animated: Bool, reduceMotion: Bool) {
        let target = rowRect.insetBy(dx: style.horizontalInset, dy: style.verticalInset)
        let shouldAnimate = animated && !reduceMotion && !isHidden && frame != .zero && frame != target
        guard shouldAnimate, let layer else {
            cancelSlideAnimation()
            Motion.withoutAnimation {
                frame = target
                isHidden = false
            }
            return
        }

        let fromPosition = layer.presentation()?.position ?? layer.position
        let fromBounds = layer.presentation()?.bounds ?? layer.bounds

        Motion.withoutAnimation {
            frame = target
            isHidden = false
        }

        layer.add(
            makeSpring("position", from: NSValue(point: fromPosition), to: NSValue(point: layer.position)),
            forKey: Self.slidePositionKey
        )
        if fromBounds.size != layer.bounds.size {
            layer.add(
                makeSpring("bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: layer.bounds)),
                forKey: Self.slideBoundsKey
            )
        }
    }

    private func makeSpring(_ keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let spring = CASpringAnimation(
            perceptualDuration: style.springDuration,
            bounce: style.springBounce
        )
        spring.keyPath = keyPath
        spring.fromValue = from
        spring.toValue = to
        spring.duration = spring.settlingDuration
        return spring
    }

    func hide() {
        cancelSlideAnimation()
        isHidden = true
    }

    func cancelSlideAnimation() {
        layer?.removeAnimation(forKey: Self.slidePositionKey)
        layer?.removeAnimation(forKey: Self.slideBoundsKey)
    }
}

/// Keeps native AppKit selection emphasis for row text and icons while
/// `SlidingSelectionHighlightView` draws and animates the pill behind rows over glass.
final class TransparentEmphasizedRowView: NSTableRowView {
    /// The glass is the background. Anything AppKit would paint here would
    /// only sit in front of it and mute it.
    override func drawBackground(in dirtyRect: NSRect) {}

    override func drawSelection(in dirtyRect: NSRect) {}

    /// The search field holds first responder, so the table is never
    /// "focused" in AppKit's sense. Reporting `.emphasized` anyway keeps
    /// the selected row vivid.
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        isSelected ? .emphasized : .normal
    }
}
