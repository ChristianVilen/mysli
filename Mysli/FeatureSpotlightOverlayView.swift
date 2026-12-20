import Cocoa
import SwiftUI

enum FeatureSpotlightTrigger {
    case automatic
    case suppress
}

/// Hosts a window's root content and isolates VoiceOver to an active modal overlay
/// so dimmed controls underneath are unreachable until the spotlight closes.
@MainActor
final class SpotlightHostContainerView: NSView {
    weak var modalOverlay: NSView?

    override func accessibilityChildren() -> [Any]? {
        if let modalOverlay, modalOverlay.superview === self {
            return [modalOverlay]
        }
        return super.accessibilityChildren()
    }
}

/// Manages spotlight overlay presentation, focus restoration, and key-view-loop wiring inside a host window.
@MainActor
final class FeatureSpotlightPresenter {
    private(set) var overlay: FeatureSpotlightOverlayView?
    private weak var previousResponder: NSResponder?
    private let container: SpotlightHostContainerView

    init(container: SpotlightHostContainerView) {
        self.container = container
    }

    func present(_ spotlight: FeatureSpotlight,
                 canRemindLater: Bool,
                 in window: NSWindow?,
                 onPrimaryAction: @escaping () -> Void,
                 onRemindOrDismiss: @escaping () -> Void,
                 onDismissPermanently: @escaping () -> Void,
                 updateKeyViewLoop: () -> Void) {
        if overlay != nil {
            dismiss(animated: false, restoreFocus: false, in: window, fallbackResponder: nil, updateKeyViewLoop: updateKeyViewLoop)
        }
        previousResponder = window?.firstResponder
        let modal = FeatureSpotlightOverlayView(
            spotlight: spotlight,
            canRemindLater: canRemindLater,
            displayOptions: .current
        )
        modal.onPrimaryAction = onPrimaryAction
        modal.onRemindOrDismiss = onRemindOrDismiss
        modal.onDismissPermanently = onDismissPermanently
        overlay = modal
        container.modalOverlay = modal
        SettingsLayout.fill(modal, in: container)
        if window?.isVisible == true {
            container.layoutSubtreeIfNeeded()
        }
        updateKeyViewLoop()
        modal.animateIn()
        window?.makeFirstResponder(modal.primaryButton)
        NSAccessibility.post(element: modal, notification: .layoutChanged)
    }

    func dismiss(animated: Bool,
                 restoreFocus: Bool,
                 in window: NSWindow?,
                 fallbackResponder: NSView?,
                 updateKeyViewLoop: () -> Void) {
        guard let modal = overlay else { return }
        overlay = nil
        container.modalOverlay = nil
        modal.onPrimaryAction = nil
        modal.onRemindOrDismiss = nil
        modal.onDismissPermanently = nil
        let previous = previousResponder
        previousResponder = nil
        updateKeyViewLoop()
        if restoreFocus, let window {
            if let view = previous as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor {
                window.makeFirstResponder(view)
            } else if let fallbackResponder {
                window.makeFirstResponder(fallbackResponder)
            }
        }
        NSAccessibility.post(element: container, notification: .layoutChanged)
        if animated {
            modal.animateOut {
                modal.removeFromSuperview()
            }
        } else {
            modal.removeFromSuperview()
        }
    }

    func handleCancel() -> Bool {
        guard let overlay else { return false }
        overlay.onRemindOrDismiss?()
        return true
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        overlay?.applyDisplayOptions(options)
    }
}

@MainActor
final class FeatureSpotlightOverlayView: NSView {
    let spotlight: FeatureSpotlight
    let canRemindLater: Bool
    let remindButton: SpotlightButton
    let dismissPermanentlyButton: SpotlightButton
    let primaryButton: SpotlightButton

    var onPrimaryAction: (() -> Void)?
    var onRemindOrDismiss: (() -> Void)?
    var onDismissPermanently: (() -> Void)?

    private let cardView = NSView()
    private let heroContainer = NSView()
    private var heroHosting: NSHostingView<FeatureSpotlightArtworkView>?
    private let headlineLabel: NSTextField
    private let bodyLabel: NSTextField
    private var displayOptions: SettingsDisplayOptions
    private let appName: String
    private var isDismissing = false

    var cardFrame: NSRect { cardView.frame }

    var controls: [NSView] {
        [primaryButton, dismissPermanentlyButton, remindButton].filter { !$0.isHidden }
    }

    init(spotlight: FeatureSpotlight,
         canRemindLater: Bool,
         appName: String = Bundle.main.appName,
         displayOptions: SettingsDisplayOptions = .current) {
        self.spotlight = spotlight
        self.canRemindLater = canRemindLater
        self.appName = appName
        self.displayOptions = displayOptions

        let remindTitle = canRemindLater ? "Remind me later" : "Dismiss"
        remindButton = SpotlightButton(title: remindTitle, style: .scrimPill)
        dismissPermanentlyButton = SpotlightButton(title: "Don’t show again", style: .quiet)
        primaryButton = SpotlightButton(title: spotlight.primaryButtonTitle, style: .primary)
        headlineLabel = NSTextField(wrappingLabelWithString: spotlight.title(appName: appName))
        bodyLabel = NSTextField(wrappingLabelWithString: "")

        super.init(frame: .zero)
        wantsLayer = true

        setAccessibilityElement(true)
        setAccessibilityRole(.sheet)
        setAccessibilityModal(true)
        setAccessibilityLabel(spotlight.title(appName: appName))

        buildLayout()
        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func accessibilityChildren() -> [Any]? {
        [headlineLabel, bodyLabel] + controls
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        applyAppearance()
    }

    func animateIn() {
        guard window?.isVisible == true else { return }
        layer?.removeMotion()
        cardView.layer?.removeMotion()
        if Motion.isReduced {
            layer?.animate("opacity", from: 0, duration: Motion.quick)
            return
        }
        layer?.animate("opacity", from: 0, duration: Motion.standard)
        if let cardLayer = cardView.layer {
            cardLayer.animate("opacity", from: 0, duration: Motion.standard)
            cardLayer.animate("transform",
                              from: cardLayer.scaledAboutCenter(0.96, size: cardView.bounds.size),
                              duration: Motion.standard)
        }
    }

    func animateOut(completion: @escaping @MainActor () -> Void) {
        isDismissing = true
        guard window?.isVisible == true else {
            completion()
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.quick
            context.timingFunction = Motion.easeOut
            animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in completion() }
        })
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    /// Mounts the SwiftUI hero lazily for visible windows and detached preview/snapshot hierarchies,
    /// skipping off-screen test windows so unit tests stay instant.
    override func layout() {
        if window == nil || window?.isVisible == true {
            mountArtworkIfNeeded()
        }
        super.layout()
    }

    private func mountArtworkIfNeeded() {
        guard heroHosting == nil else { return }
        let hosting = NSHostingView(rootView: FeatureSpotlightArtworkView(spotlightID: spotlight.id))
        hosting.sizingOptions = []
        hosting.setAccessibilityElement(false)
        SettingsLayout.fill(hosting, in: heroContainer)
        heroHosting = hosting
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isDismissing, bounds.contains(point) else { return nil }
        return super.hitTest(point) ?? self
    }

    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    private func buildLayout() {
        remindButton.target = self
        remindButton.action = #selector(remindClicked)
        remindButton.setAccessibilityLabel(canRemindLater ? "Remind me later" : "Dismiss spotlight")
        remindButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(remindButton)

        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 20
        cardView.layer?.cornerCurve = .continuous
        cardView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardView)

        heroContainer.wantsLayer = true
        heroContainer.layer?.cornerRadius = 14
        heroContainer.layer?.cornerCurve = .continuous
        heroContainer.layer?.masksToBounds = true
        heroContainer.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(heroContainer)

        headlineLabel.font = .systemFont(ofSize: 20, weight: .bold)
        headlineLabel.textColor = .labelColor
        headlineLabel.maximumNumberOfLines = 2
        headlineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.5
        bodyLabel.attributedStringValue = NSAttributedString(
            string: spotlight.body(appName: appName),
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ]
        )
        bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        dismissPermanentlyButton.target = self
        dismissPermanentlyButton.action = #selector(dismissPermanentlyClicked)
        dismissPermanentlyButton.setAccessibilityLabel("Don’t show this spotlight again")
        // On the final showing the top-right pill already says "Dismiss", so avoid duplicate dismiss actions.
        dismissPermanentlyButton.isHidden = !canRemindLater

        primaryButton.target = self
        primaryButton.action = #selector(primaryClicked)
        primaryButton.setAccessibilityLabel("\(spotlight.primaryButtonTitle) — \(spotlight.title(appName: appName))")

        let footerRow = NSView()
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        dismissPermanentlyButton.translatesAutoresizingMaskIntoConstraints = false
        primaryButton.translatesAutoresizingMaskIntoConstraints = false
        footerRow.addSubview(dismissPermanentlyButton)
        footerRow.addSubview(primaryButton)

        NSLayoutConstraint.activate([
            dismissPermanentlyButton.leadingAnchor.constraint(equalTo: footerRow.leadingAnchor),
            dismissPermanentlyButton.centerYAnchor.constraint(equalTo: footerRow.centerYAnchor),
            dismissPermanentlyButton.topAnchor.constraint(greaterThanOrEqualTo: footerRow.topAnchor),
            dismissPermanentlyButton.bottomAnchor.constraint(lessThanOrEqualTo: footerRow.bottomAnchor),

            primaryButton.trailingAnchor.constraint(equalTo: footerRow.trailingAnchor),
            primaryButton.leadingAnchor.constraint(greaterThanOrEqualTo: dismissPermanentlyButton.trailingAnchor, constant: 12),
            primaryButton.topAnchor.constraint(equalTo: footerRow.topAnchor),
            primaryButton.bottomAnchor.constraint(equalTo: footerRow.bottomAnchor)
        ])

        let textColumn = SettingsLayout.stack(spacing: 8)
        SettingsLayout.add(headlineLabel, to: textColumn)
        SettingsLayout.add(bodyLabel, to: textColumn)
        textColumn.setCustomSpacing(18, after: bodyLabel)
        SettingsLayout.add(footerRow, to: textColumn)
        textColumn.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(textColumn)

        let preferredCardWidth = cardView.widthAnchor.constraint(equalToConstant: 380)
        preferredCardWidth.priority = NSLayoutConstraint.Priority(450)
        let preferredCenterY = cardView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 4)
        preferredCenterY.priority = NSLayoutConstraint.Priority(440)
        let preferredHeroHeight = heroContainer.heightAnchor.constraint(equalToConstant: 192)
        preferredHeroHeight.priority = NSLayoutConstraint.Priority(450)

        NSLayoutConstraint.activate([
            remindButton.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 14),
            remindButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),

            cardView.centerXAnchor.constraint(equalTo: centerXAnchor),
            preferredCenterY,
            preferredCardWidth,
            cardView.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            cardView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            cardView.topAnchor.constraint(greaterThanOrEqualTo: remindButton.bottomAnchor, constant: 12),
            cardView.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -14),

            heroContainer.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 12),
            heroContainer.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 12),
            heroContainer.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -12),
            preferredHeroHeight,
            heroContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 116),

            textColumn.topAnchor.constraint(equalTo: heroContainer.bottomAnchor, constant: 16),
            textColumn.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 20),
            textColumn.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -20),
            textColumn.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -18)
        ])
    }

    private func applyAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let scrimAlpha: CGFloat = displayOptions.reduceTransparency
                ? (isDark ? 0.78 : 0.58)
                : (isDark ? 0.60 : 0.42)
            layer?.backgroundColor = NSColor.black.withAlphaComponent(scrimAlpha).cgColor

            let cardFill = isDark
                ? NSColor(calibratedWhite: 0.155, alpha: 1.0)
                : NSColor(calibratedWhite: 0.99, alpha: 1.0)
            cardView.layer?.backgroundColor = cardFill.cgColor
            cardView.layer?.borderWidth = displayOptions.increaseContrast ? 1.5 : 1.0
            let border = displayOptions.increaseContrast
                ? NSColor.labelColor.withAlphaComponent(0.65)
                : (isDark ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.08))
            cardView.layer?.borderColor = border.cgColor

            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.55 : 0.24)
            shadow.shadowBlurRadius = 28
            shadow.shadowOffset = NSSize(width: 0, height: -10)
            cardView.shadow = shadow

            bodyLabel.needsDisplay = true
            remindButton.applyDisplayOptions(displayOptions)
            primaryButton.applyDisplayOptions(displayOptions)
            dismissPermanentlyButton.applyDisplayOptions(displayOptions)
        }
    }

    @objc private func primaryClicked() { onPrimaryAction?() }
    @objc private func remindClicked() { onRemindOrDismiss?() }
    @objc private func dismissPermanentlyClicked() { onDismissPermanently?() }
}

@MainActor
final class SpotlightButton: NSButton {
    enum Style {
        case primary
        case scrimPill
        case quiet
    }

    private let style: Style
    private var displayOptions: SettingsDisplayOptions
    private var isHovered = false
    private var tracking: NSTrackingArea?

    init(title: String, style: Style, displayOptions: SettingsDisplayOptions = .current) {
        self.style = style
        self.displayOptions = displayOptions
        super.init(frame: .zero)
        self.title = title
        keyEquivalent = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: textFont])
        switch style {
        case .primary:
            return NSSize(width: ceil(size.width) + 34, height: 32)
        case .scrimPill:
            return NSSize(width: ceil(size.width) + 26, height: 28)
        case .quiet:
            return NSSize(width: ceil(size.width) + 4, height: max(24, ceil(size.height) + 6))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let pressed = cell?.isHighlighted == true || isHighlighted
        if let fill = backgroundFill(pressed: pressed) {
            let radius = bounds.height / 2
            let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
            fill.setFill()
            path.fill()
            if let border = borderSpec() {
                let inset = border.width / 2
                let strokePath = NSBezierPath(
                    roundedRect: bounds.insetBy(dx: inset, dy: inset),
                    xRadius: max(0, radius - inset),
                    yRadius: max(0, radius - inset)
                )
                strokePath.lineWidth = border.width
                border.color.setStroke()
                strokePath.stroke()
            }
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: textFont,
            .foregroundColor: foregroundColor(pressed: pressed)
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        let x: CGFloat = style == .quiet ? 2 : round((bounds.width - size.width) / 2)
        let yOffset: CGFloat = style == .quiet ? 0 : -0.5
        let point = NSPoint(x: x, y: round((bounds.height - size.height) / 2) + yOffset)
        (title as NSString).draw(at: point, withAttributes: attrs)
    }

    override func drawFocusRingMask() {
        let radius: CGFloat = style == .quiet ? 6 : bounds.height / 2
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        needsDisplay = true
    }

    private var textFont: NSFont {
        switch style {
        case .primary: .systemFont(ofSize: 13, weight: .semibold)
        case .scrimPill: .systemFont(ofSize: 12, weight: .medium)
        case .quiet: .systemFont(ofSize: 12.5, weight: .medium)
        }
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func foregroundColor(pressed: Bool) -> NSColor {
        switch style {
        case .primary:
            return isDarkAppearance ? NSColor(calibratedWhite: 0.08, alpha: 1.0) : .white
        case .scrimPill:
            return NSColor.white.withAlphaComponent(pressed ? 0.80 : 0.94)
        case .quiet:
            return (pressed || isHovered) ? .labelColor : .secondaryLabelColor
        }
    }

    private func backgroundFill(pressed: Bool) -> NSColor? {
        switch style {
        case .primary:
            if isDarkAppearance {
                let white: CGFloat = pressed ? 0.80 : (isHovered ? 0.98 : 0.93)
                return NSColor(calibratedWhite: white, alpha: 1.0)
            }
            let white: CGFloat = pressed ? 0.24 : (isHovered ? 0.18 : 0.12)
            return NSColor(calibratedWhite: white, alpha: 1.0)
        case .scrimPill:
            let alpha: CGFloat = displayOptions.reduceTransparency
                ? 0.96
                : (pressed ? 0.90 : (isHovered ? 0.82 : 0.72))
            let white: CGFloat = isDarkAppearance ? 0.22 : 0.15
            return NSColor(calibratedWhite: white, alpha: alpha)
        case .quiet:
            return nil
        }
    }

    private func borderSpec() -> (color: NSColor, width: CGFloat)? {
        switch style {
        case .primary:
            return displayOptions.increaseContrast ? (NSColor.labelColor.withAlphaComponent(0.7), 1.5) : nil
        case .scrimPill:
            return (NSColor.white.withAlphaComponent(displayOptions.increaseContrast ? 0.55 : 0.16),
                    displayOptions.increaseContrast ? 1.25 : 1.0)
        case .quiet:
            return nil
        }
    }
}
