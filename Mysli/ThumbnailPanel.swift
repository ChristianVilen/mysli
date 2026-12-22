import Cocoa

class ThumbnailPanel: FloatingPanel {
    var onEdit: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onDelete: (() -> Void)?
    var onAttachToMeeting: (() -> Void)?
    var showsAttachToMeeting: Bool {
        didSet { attachButton.isHidden = !showsAttachToMeeting }
    }
    private(set) var attachButton: NSButton
    private var dismissTimer: Timer?
    private weak var sheenContainerLayer: CALayer?

    static let entranceScaleKey = "screenshot.entranceScale"
    static let combineScaleKey = "screenshot.combineScale"
    static let sheenSweepKey = "screenshot.combineSheen"

    static let thumbWidth: CGFloat = 200
    static let padding: CGFloat = 16
    static let gap: CGFloat = 36

    static let maxImageHeight: CGFloat = 300
    /// Room for the close and delete buttons.
    static let minPanelSize = NSSize(width: 64, height: 48)

    struct Layout: Equatable {
        let image: NSSize
        let panel: NSSize
    }

    /// Fits the image into a box without enlarging it. A panel that is
    /// smaller than the minimum is padded, and the image is centered in it.
    static func layout(for imageSize: NSSize, in visibleFrame: CGRect,
                       heightLimit: CGFloat = maxImageHeight) -> Layout {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return Layout(image: .zero, panel: minPanelSize)
        }
        let maxHeight = max(1, min(heightLimit, visibleFrame.height - 2 * padding))
        let scale = min(1, thumbWidth / imageSize.width, maxHeight / imageSize.height)
        let fitted = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let panel = NSSize(width: max(fitted.width, minPanelSize.width),
                           height: max(fitted.height, minPanelSize.height))
        return Layout(image: fitted, panel: panel)
    }

    /// Produce a small bitmap-backed copy of `image` at `size` (rendered at 2×
    /// for Retina crispness) so the panel doesn't hold the full capture.
    static func downscaled(_ image: NSImage, to size: NSSize) -> NSImage {
        let scale: CGFloat = 2
        let pixelsWide = Int((size.width * scale).rounded())
        let pixelsHigh = Int((size.height * scale).rounded())
        guard pixelsWide > 0, pixelsHigh > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            return image
        }
        rep.size = size

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: size),
                   from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        let thumb = NSImage(size: size)
        thumb.addRepresentation(rep)
        return thumb
    }

    private static let cornerButtonSize: CGFloat = 20
    private static let buttonSymbolConfig = NSImage.SymbolConfiguration(pointSize: cornerButtonSize - 4, weight: .regular)
        .applying(.init(paletteColors: [.white, NSColor.black.withAlphaComponent(0.55)]))

    /// Frame-based init for use by ThumbnailStackManager
    init(image: NSImage, frame: NSRect, imageSize: NSSize, showsAttachToMeeting: Bool = false) {
        self.showsAttachToMeeting = showsAttachToMeeting
        self.attachButton = Self.makeAttachButton(in: frame.size)
        super.init(contentRect: frame)
        setupPanel(image: image, size: frame.size, imageSize: imageSize)
    }

    /// Draws the panel again at a new size. The bottom right corner stays in place.
    func resize(to layout: Layout, image: NSImage) {
        attachButton = Self.makeAttachButton(in: layout.panel)
        setFrame(NSRect(x: frame.maxX - layout.panel.width, y: frame.minY,
                        width: layout.panel.width, height: layout.panel.height), display: false)
        setupPanel(image: image, size: layout.panel, imageSize: layout.image)
    }

    private func setupPanel(image: NSImage, size: NSSize, imageSize: NSSize) {
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.wantsLayer = true

        var clickTargets: [NSView] = []
        if imageSize != size {
            let backdrop = NSVisualEffectView(frame: container.bounds)
            backdrop.material = .hudWindow
            backdrop.blendingMode = .behindWindow
            backdrop.state = .active
            backdrop.wantsLayer = true
            backdrop.layer?.cornerRadius = 8
            backdrop.layer?.masksToBounds = true
            container.addSubview(backdrop)
            clickTargets.append(backdrop)
        }

        let imageFrame = NSRect(x: (size.width - imageSize.width) / 2,
                                y: (size.height - imageSize.height) / 2,
                                width: imageSize.width, height: imageSize.height)
        let imageView = NSImageView(frame: imageFrame)
        // Render a small bitmap for display so the panel doesn't retain the
        // full-resolution capture (those are kept by the thumbnail stack only).
        imageView.image = Self.downscaled(image, to: imageSize)
        imageView.imageScaling = .scaleProportionallyDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 8
        imageView.layer?.masksToBounds = true
        container.addSubview(imageView)
        clickTargets.append(imageView)

        let closeSize = Self.cornerButtonSize
        // White glyph on a dark translucent circle so the buttons stay visible
        // over light screenshot content.
        let symbolConfig = Self.buttonSymbolConfig

        let closeButton = NSButton(frame: NSRect(x: 4, y: size.height - closeSize - 4, width: closeSize, height: closeSize))
        closeButton.bezelStyle = .circular
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")?
            .withSymbolConfiguration(symbolConfig)
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(dismissThumbnail)
        container.addSubview(closeButton)

        let trash = NSImage(systemSymbolName: "trash.circle.fill", accessibilityDescription: "Delete")
        let deleteButton = HoverButton(
            frame: NSRect(x: size.width - closeSize - 4, y: size.height - closeSize - 4, width: closeSize, height: closeSize),
            resting: trash?.withSymbolConfiguration(symbolConfig),
            hover: trash?.withSymbolConfiguration(symbolConfig.applying(.init(paletteColors: [.white, .systemRed]))))
        deleteButton.bezelStyle = .circular
        deleteButton.isBordered = false
        deleteButton.target = self
        deleteButton.action = #selector(deleteThumbnail)
        container.addSubview(deleteButton)

        attachButton.target = self
        attachButton.action = #selector(attachToMeeting)
        attachButton.toolTip = "Attach to Meeting"
        attachButton.setAccessibilityLabel("Attach to Meeting")
        attachButton.isHidden = !showsAttachToMeeting
        container.addSubview(attachButton)

        contentView = container

        // Not on the container: a recognizer there also sees clicks on the close and delete buttons.
        for view in clickTargets {
            view.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(thumbnailClicked)))
        }
    }

    func startDismissTimer(duration: TimeInterval) {
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            self?.dismissThumbnail()
        }
    }

    func cancelDismissTimer() {
        dismissTimer?.invalidate()
        dismissTimer = nil
    }

    func animateEntrance(reducedMotion: Bool) {
        if reducedMotion {
            fadeIn(duration: ScreenshotMotion.flyInReducedDuration, timingFunction: Motion.easeOut)
            return
        }
        fadeIn(duration: 0.14, timingFunction: Motion.easeOut)
        guard let container = contentView, let layer = container.layer else { return }
        layer.springScale(
            from: 0.86,
            size: container.bounds.size,
            maxDuration: ScreenshotMotion.flyInDuration,
            key: Self.entranceScaleKey
        )
    }

    func playCombineSheen(reducedMotion: Bool) {
        guard !reducedMotion, let container = contentView, let rootLayer = container.layer else { return }

        rootLayer.springScale(
            from: 0.94,
            size: container.bounds.size,
            stiffness: 380,
            damping: 28,
            maxDuration: ScreenshotMotion.combineSettleDuration,
            key: Self.combineScaleKey
        )

        sheenContainerLayer?.removeFromSuperlayer()
        let clipLayer = CALayer()
        clipLayer.frame = container.bounds
        clipLayer.cornerRadius = 8
        clipLayer.masksToBounds = true

        let sheenWidth = max(container.bounds.width * 0.65, 64)
        let sheen = CAGradientLayer()
        sheen.frame = CGRect(x: -sheenWidth, y: 0, width: sheenWidth, height: container.bounds.height)
        sheen.colors = [
            NSColor.white.withAlphaComponent(0).cgColor,
            NSColor.white.withAlphaComponent(0.55).cgColor,
            NSColor.white.withAlphaComponent(0).cgColor,
        ]
        sheen.locations = [0, 0.5, 1]
        sheen.startPoint = CGPoint(x: 0, y: 0.25)
        sheen.endPoint = CGPoint(x: 1, y: 0.75)
        clipLayer.addSublayer(sheen)
        rootLayer.addSublayer(clipLayer)
        sheenContainerLayer = clipLayer

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak clipLayer] in
            clipLayer?.removeFromSuperlayer()
        }
        let sweep = CABasicAnimation(keyPath: "transform.translation.x")
        sweep.fromValue = 0
        sweep.toValue = container.bounds.width + sheenWidth
        sweep.duration = ScreenshotMotion.sheenDuration
        sweep.timingFunction = Motion.easeInOut
        sweep.fillMode = .forwards
        sweep.isRemovedOnCompletion = false
        sheen.add(sweep, forKey: Self.sheenSweepKey)
        CATransaction.commit()
    }

    var hasActiveSheen: Bool {
        sheenContainerLayer?.superlayer != nil
    }

    private static func makeAttachButton(in size: NSSize) -> NSButton {
        let pillMinWidth: CGFloat = 140
        if size.width >= pillMinWidth {
            let pillHeight: CGFloat = 22
            let pillWidth = min(size.width - 12, 134)
            let frame = NSRect(x: (size.width - pillWidth) / 2, y: 6, width: pillWidth, height: pillHeight)
            return AttachPillButton(frame: frame)
        }
        let icon = NSImage(systemSymbolName: "paperclip.circle.fill", accessibilityDescription: "Attach to Meeting")
        let button = HoverButton(
            frame: NSRect(x: size.width - cornerButtonSize - 4, y: 4, width: cornerButtonSize, height: cornerButtonSize),
            resting: icon?.withSymbolConfiguration(buttonSymbolConfig),
            hover: icon?.withSymbolConfiguration(buttonSymbolConfig.applying(.init(paletteColors: [.white, .controlAccentColor]))))
        button.bezelStyle = .circular
        button.isBordered = false
        return button
    }

    // Notify only — ThumbnailStackManager.remove(panel:) owns timer cancellation,
    // closing, and removal from the stack.
    @objc private func thumbnailClicked() { onEdit?() }
    @objc private func dismissThumbnail() { onDismiss?() }
    @objc private func deleteThumbnail() { onDelete?() }
    @objc func attachToMeeting() { onAttachToMeeting?() }
}

/// Shows `hoverImage` while the pointer is over the button, and `restingImage` otherwise.
private final class HoverButton: NSButton {
    private let restingImage: NSImage?
    private let hoverImage: NSImage?

    init(frame: NSRect, resting: NSImage?, hover: NSImage?) {
        restingImage = resting
        hoverImage = hover
        super.init(frame: frame)
        image = resting
        // Always active: the thumbnail is a non-activating panel, and Mysli is
        // usually not the active app while the pointer is over it.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func mouseEntered(with event: NSEvent) {
        image = hoverImage
    }

    override func mouseExited(with event: NSEvent) {
        image = restingImage
    }
}

/// Translucent pill button shown on the bottom edge of a thumbnail while a meeting is active.
private final class AttachPillButton: NSButton {
    private var isHovered = false {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        imagePosition = .imageLeading
        imageHugsTitle = true
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(.init(paletteColors: [.white]))
        image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        attributedTitle = NSAttributedString(
            string: "Attach to Meeting",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
        )
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        let fill = isHovered ? NSColor.controlAccentColor.withAlphaComponent(0.92) : NSColor.black.withAlphaComponent(0.68)
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        super.draw(dirtyRect)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }
}
