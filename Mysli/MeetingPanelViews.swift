import Cocoa

extension MeetingControlsPanel {
    enum Layout {
        static let cornerRadius: CGFloat = 18
        static let pillHeight: CGFloat = 42
        static let recordingWidth: CGFloat = 292
        static let startingWidth: CGFloat = 304
        static let pausedWidth: CGFloat = 360
        static let noticeWidth: CGFloat = 300
        /// The pill and the drawer while the drawer is open.
        static let openWidth: CGFloat = 380

        static let pillLeading: CGFloat = 13
        static let pillTrailing: CGFloat = 7
        static let statusSpacing: CGFloat = 7
        static let markSize: CGFloat = 13
        static let buttonSize: CGFloat = 28
        static let buttonSpacing: CGFloat = 6
        static let titledButtonPadding: CGFloat = 20
        static let noteTop: CGFloat = 36
        static let noteLeading: CGFloat = 33
        static let noteTrailing: CGFloat = 14
        static let noteBottom: CGFloat = 12
        static let noteActionSpacing: CGFloat = 10
        static let microphoneNoticeTop: CGFloat = 43
        static let microphoneNoticeBottom: CGFloat = 12
        static let microphoneNoticeGap: CGFloat = 10
        /// The mark has no fill, so the empty edge of its button already gives most of the space.
        static let microphoneMarkSpacing: CGFloat = 1

        static let headerHeight: CGFloat = 30
        static let gripHeight: CGFloat = 12
        static let rowInset: CGFloat = 14
        static let messageInset: CGFloat = 22
        static let returnToLiveBottom: CGFloat = 10

        static let textSize: CGFloat = 13
        static let fadeDuration: TimeInterval = 0.15
        static let resizeDuration: TimeInterval = 0.2
        /// For a drawer that comes out of the pill or goes back into it on glass.
        static let dropDuration: TimeInterval = 0.32
        /// The part of the motion in which old text fades out, before new text shows.
        static let leavingShare = 1.0 / 3
    }

    enum Colors {
        static let me = dynamic(light: NSColor(srgbRed: 0.04, green: 0.37, blue: 0.77, alpha: 1),
                                dark: NSColor(srgbRed: 0.37, green: 0.66, blue: 1, alpha: 1))
        static let them = dynamic(light: NSColor(srgbRed: 0.18, green: 0.48, blue: 0.39, alpha: 1),
                                  dark: NSColor(srgbRed: 0.39, green: 0.78, blue: 0.65, alpha: 1))
        /// The pill under Reduce Transparency, the Return to live button, and the drawer.
        static let solid = dynamic(light: NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1),
                                   dark: NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1))
        /// Solid background used by the drawer under Reduce Transparency and by notes views.
        static let drawer = solid
        static let button = dynamic(light: NSColor.black.withAlphaComponent(0.06), dark: NSColor.white.withAlphaComponent(0.09))
        static let buttonPressed = dynamic(light: NSColor.black.withAlphaComponent(0.16),
                                           dark: NSColor.white.withAlphaComponent(0.21))

        static func speaker(_ speaker: Speaker) -> NSColor { speaker.track == .microphone ? me : them }

        private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
            NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
        }
    }

    /// `inner` is for a symbol with a sign in a filled shape. With one color, the sign has the color of its shape.
    static func symbol(_ name: String, size: CGFloat, color: NSColor, inner: NSColor? = nil) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .bold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [inner, color].compactMap { $0 })))
    }
}

/// A filled shape, drawn rather than set on the layer so it follows the appearance.
final class MeetingPanelFill: NSView {
    enum Rounded { case all, top, bottom, none }

    var color: NSColor { didSet { needsDisplay = true } }
    var rounded: Rounded { didSet { needsDisplay = true } }
    private let radius: CGFloat

    init(color: NSColor, radius: CGFloat = 0, rounded: Rounded = .all) {
        self.color = color
        self.radius = radius
        self.rounded = rounded
        super.init(frame: .zero)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        // The square corners lie outside the bounds, which clip them.
        let shape: NSRect
        switch rounded {
        case .all: shape = bounds
        case .top: shape = NSRect(x: bounds.minX, y: bounds.minY - radius, width: bounds.width, height: bounds.height + radius)
        case .bottom: shape = NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height + radius)
        case .none: shape = bounds.insetBy(dx: -radius, dy: -radius)
        }
        color.setFill()
        NSBezierPath(roundedRect: shape, xRadius: radius, yRadius: radius).fill()
    }
}

struct MeetingPanelSymbol: Equatable {
    let name: String
    let size: CGFloat
    var color: NSColor = .labelColor
    var inner: NSColor? = nil

    var image: NSImage? { MeetingControlsPanel.symbol(name, size: size, color: color, inner: inner) }
}

/// Lays the symbol out but leaves its drawing to the image view of the button, which can animate a change.
private final class MeetingPanelButtonCell: NSButtonCell {
    override func drawImage(_ image: NSImage, withFrame frame: NSRect, in controlView: NSView) {
        guard (controlView as? MeetingPanelButton)?.symbol == nil else { return }
        super.drawImage(image, withFrame: frame, in: controlView)
    }
}

private final class MeetingPanelSymbolView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class MeetingPanelButton: NSButton {
    enum SymbolChange {
        case atOnce
        /// The new symbol replaces the old one with the system's effect.
        case replaces
        /// For a new symbol that is the old one upside down.
        case turns
    }

    override class var cellClass: AnyClass? {
        get { MeetingPanelButtonCell.self }
        set {}
    }

    /// Nil also for an owner that sets `image` itself.
    private(set) var symbol: MeetingPanelSymbol?
    let symbolView: NSImageView = MeetingPanelSymbolView()
    /// A test cannot see the effect of AppKit.
    var replaceSymbol: (NSImageView, NSImage) -> Void = { $0.setSymbolImage($1, contentTransition: .replace) }
    private let fill: NSColor
    /// For a button that floats over the transcript, whose fill matches the drawer.
    private let floats: Bool

    init(fill: NSColor = MeetingControlsPanel.Colors.button, floats: Bool = false, target: AnyObject, action: Selector) {
        self.fill = fill
        self.floats = floats
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        imageHugsTitle = true
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        if floats {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 10
            shadow.shadowOffset = NSSize(width: 0, height: -3)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
            self.shadow = shadow
        }
        symbolView.wantsLayer = true
        symbolView.imageScaling = .scaleNone
        symbolView.setAccessibilityElement(false)
        symbolView.isHidden = true
        addSubview(symbolView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled ? 1 : 0.4
            symbolView.isEnabled = isEnabled
        }
    }

    func configure(symbol: MeetingPanelSymbol?, copy: MeetingPanelCopy.Button, change: SymbolChange = .atOnce) {
        show(symbol, change)
        imagePosition = symbol == nil ? .noImage : copy.title == nil ? .imageOnly : .imageLeading
        attributedTitle = NSAttributedString(string: copy.title ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ])
        setAccessibilityLabel(copy.label)
        toolTip = copy.tooltip
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// For a button that opens the list of microphones.
    func configureAsMicrophoneSwitch() {
        image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        imagePosition = .imageTrailing
        contentTintColor = .labelColor
        attributedTitle = NSAttributedString(string: "Switch", attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ])
        setAccessibilityLabel("Switch microphone")
        toolTip = "Choose a different microphone for meetings and dictation"
    }

    private func show(_ symbol: MeetingPanelSymbol?, _ change: SymbolChange) {
        if change == .atOnce { symbolView.layer?.removeMotion() }
        guard symbol != self.symbol else { return }
        self.symbol = symbol
        image = symbol?.image
        symbolView.isHidden = symbol == nil
        if change == .replaces, let image {
            return replaceSymbol(symbolView, image)
        }
        symbolView.image = image
        if change == .turns { turnSymbol() }
    }

    /// Turns the new symbol from where the old one points now. Half a turn apart, both look the same.
    private func turnSymbol() {
        guard let layer = symbolView.layer else { return }
        let isTurning = layer.animationKeys()?.isEmpty == false
        let angle = isTurning ? layer.presentation().map { atan2($0.transform.m12, $0.transform.m11) } ?? 0 : 0
        layer.turn(from: angle > 0 ? angle - .pi : angle + .pi, size: symbolView.bounds.size,
                   duration: MeetingControlsPanel.Layout.resizeDuration, timing: Motion.easeInOut)
    }

    override func layout() {
        super.layout()
        guard let cell, let image else { return }
        // The cell puts the alignment rect of the image in this rect, and the image view centers the whole image.
        let rect = cell.imageRect(forBounds: bounds)
        symbolView.frame = NSRect(x: rect.minX - image.alignmentRect.minX, y: rect.minY - (image.size.height - image.alignmentRect.maxY),
                                  width: image.size.width, height: image.size.height)
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        let side = MeetingControlsPanel.Layout.buttonSize
        guard !title.isEmpty else { return NSSize(width: side, height: side) }
        return NSSize(width: super.intrinsicContentSize.width + MeetingControlsPanel.Layout.titledButtonPadding, height: side)
    }

    override func draw(_ dirtyRect: NSRect) {
        (isHighlighted ? MeetingControlsPanel.Colors.buttonPressed : fill).setFill()
        capsule.fill()
        if floats {
            NSColor.separatorColor.setStroke()
            let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25),
                                   xRadius: bounds.height / 2, yRadius: bounds.height / 2)
            rim.lineWidth = 0.5
            rim.stroke()
        }
        super.draw(dirtyRect)
    }

    override func drawFocusRingMask() { capsule.fill() }
    override var focusRingMaskBounds: NSRect { bounds }

    private var capsule: NSBezierPath {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
    }
}

/// Each state has its own shape, so the status does not rely on colour alone.
final class MeetingStatusMark: NSView {
    private static let pulseKey = "meeting.status.pulse"

    var status: MeetingControls.Status = .recording {
        didSet {
            needsDisplay = true
            updatePulse()
        }
    }
    var reduceMotion = false {
        didSet { updatePulse() }
    }

    private let pulseLayer = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false
        pulseLayer.backgroundColor = NSColor.systemRed.withAlphaComponent(0.55).cgColor
        pulseLayer.opacity = 0
        layer?.addSublayer(pulseLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: MeetingControlsPanel.Layout.markSize, height: MeetingControlsPanel.Layout.markSize)
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 11
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pulseLayer.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        pulseLayer.cornerRadius = side / 2
        CATransaction.commit()
    }

    private func updatePulse() {
        let shouldPulse = status == .recording && !reduceMotion
        if shouldPulse {
            if pulseLayer.animation(forKey: Self.pulseKey) == nil {
                let scale = CABasicAnimation(keyPath: "transform.scale")
                scale.fromValue = 1.0
                scale.toValue = 2.0
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.65
                fade.toValue = 0.0
                let group = CAAnimationGroup()
                group.animations = [scale, fade]
                group.duration = 1.8
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                group.isRemovedOnCompletion = false
                pulseLayer.add(group, forKey: Self.pulseKey)
            }
        } else {
            pulseLayer.removeAnimation(forKey: Self.pulseKey)
            pulseLayer.opacity = 0
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: (bounds.width - 13) / 2, y: (bounds.height - 13) / 2, width: 13, height: 13)
        switch status {
        case .starting:
            break
        case .recording:
            // The menu bar icon's mark: a red ring with a white centre.
            let ring = NSBezierPath(ovalIn: box.insetBy(dx: 1.75, dy: 1.75))
            NSColor.white.setFill()
            ring.fill()
            NSColor.systemRed.setStroke()
            ring.lineWidth = 3.5
            ring.stroke()
        case .paused:
            NSColor(srgbRed: 0.96, green: 0.73, blue: 0.26, alpha: 1).setFill()
            for x in [box.minX + 1, box.minX + 8] {
                NSBezierPath(roundedRect: NSRect(x: x, y: box.minY, width: 4, height: 13), xRadius: 1.5, yRadius: 1.5).fill()
            }
        case .saved:
            MeetingControlsPanel.symbol("checkmark", size: 12, color: .systemGreen)?.draw(in: box)
        case .interrupted:
            MeetingControlsPanel.symbol("exclamationmark.triangle.fill", size: 12, color: .systemOrange)?.draw(in: box)
        }
    }
}

/// Why the microphone gives no sound, below the time in the pill.
final class MeetingMicrophoneNotice: NSView {
    private typealias Layout = MeetingControlsPanel.Layout

    private let switchButton: MeetingPanelButton
    private let title = NSTextField.makeWrappingLabel(size: 12, weight: .semibold)
    private let detail = NSTextField.makeLabel(size: 11, color: .secondaryLabelColor)
    private let text = NSStackView()
    private lazy var width = widthAnchor.constraint(equalToConstant: 0)
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)
    private lazy var textWidth = text.widthAnchor.constraint(equalToConstant: 0)

    init(target: AnyObject, switchAction: Selector) {
        switchButton = MeetingPanelButton(target: target, action: switchAction)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        switchButton.configureAsMicrophoneSwitch()
        title.maximumNumberOfLines = 2
        title.cell?.truncatesLastVisibleLine = true
        for label in [title, detail] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.addArrangedSubview(label)
        }
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.translatesAutoresizingMaskIntoConstraints = false
        for view in [text, switchButton] { addSubview(view) }
        NSLayoutConstraint.activate([
            width, height, textWidth,
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Layout.noteLeading),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            switchButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Layout.pillTrailing),
            switchButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ warning: MicrophoneWarning, canSwitch: Bool) {
        title.stringValue = MeetingPanelCopy.noSound(from: warning.microphone)
        detail.show(warning.isLidClosed ? MeetingPanelCopy.closedLid : nil)
        switchButton.isHidden = !canSwitch
    }

    /// Lays the notice out for a pill of this width, and returns the height that it needs.
    func fit(pillWidth: CGFloat) -> CGFloat {
        let trailing = switchButton.isHidden
            ? Layout.noteTrailing
            : Layout.microphoneNoticeGap + switchButton.intrinsicContentSize.width + Layout.pillTrailing
        width.constant = pillWidth
        textWidth.constant = pillWidth - Layout.noteLeading - trailing
        title.preferredMaxLayoutWidth = textWidth.constant
        height.constant = max(ceil(text.fittingSize.height), switchButton.isHidden ? 0 : Layout.buttonSize)
        return height.constant
    }
}

/// The transcript's top edge: rows fade out under the header instead of ending in a cut.
final class MeetingTranscriptFade: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let color = MeetingControlsPanel.Colors.drawer
        NSGradient(starting: color, ending: color.withAlphaComponent(0))?.draw(in: bounds, angle: -90)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The pill's content. A press anywhere but on a button drags the panel, labels included.
final class MeetingPillView: PanelDragView {}

final class MeetingDrawerGrip: PanelDragView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        let handle = NSRect(x: bounds.midX - 17, y: bounds.midY - 2, width: 34, height: 4)
        NSBezierPath(roundedRect: handle, xRadius: 2, yRadius: 2).fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeUpDown)
    }
}
