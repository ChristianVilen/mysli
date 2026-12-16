import Cocoa

/// Layout metrics shared by `LauncherPanel` and its row/surface subviews (Direction B:
/// detached floating search capsule + morphing Liquid Glass drawer).
enum LauncherMetrics {
    static let width: CGFloat = 660
    static let capsuleHeight: CGFloat = 54
    static let capsuleCornerRadius: CGFloat = 26
    static let modeRailHeight: CGFloat = 34
    static let modeRailCornerRadius: CGFloat = 15
    static let drawerCornerRadius: CGFloat = 18
    static let emojiDrawerHeight: CGFloat = 368
    static let filesDrawerHeight: CGFloat = 384
    static let filePreviewPaneWidth: CGFloat = 284
    static let expandedPreviewDrawerHeight: CGFloat = 520
    static let expandedPreviewMinDrawerHeight: CGFloat = 384
    static let surfaceGap: CGFloat = 8
    static let capsuleHorizontalInset: CGFloat = 18
    static let searchGlyphSize: CGFloat = 18
    static let searchIconGap: CGFloat = 10
    static let searchFontSize: CGFloat = 17
    static let tableHorizontalInset: CGFloat = 8
    static let tableVerticalInset: CGFloat = 8
    static let sectionHeaderHeight: CGFloat = 24
    static let itemRowHeight: CGFloat = 44
    static let emptyRowHeight: CGFloat = 48
    static let maxDrawerHeight: CGFloat = 372
    static let actionMenuMinDrawerHeight: CGFloat = 196
    static let iconSize: CGFloat = 28
    static let cellHorizontalInset: CGFloat = 10
    static let selectionInset: CGFloat = 4
    static let selectionVerticalInset: CGFloat = 2
    static let selectionRadius: CGFloat = 10
    /// Top edge sits in the upper third of the screen under the pointer.
    static let topFraction: CGFloat = 0.22
    static let entranceScale: CGFloat = 0.98
    static let entranceDuration: CFTimeInterval = 0.16
    static let entranceBounce: CGFloat = 0.06
    static let entranceFadeDuration: TimeInterval = 0.12
    static let selectionSpringDuration: CFTimeInterval = 0.16
    static let selectionSpringBounce: CGFloat = 0.06
    static let actionMenuWidth: CGFloat = 244
    static let actionMenuRowHeight: CGFloat = 30
    static let actionMenuMaxHeight: CGFloat = 230
}

// MARK: - Detached Liquid Glass Surface

/// Native `NSGlassEffectView` container with Reduce Transparency & Increase Contrast support.
final class LauncherGlassSurface: NSView {
    let content = NSView()
    private let glass = NSGlassEffectView()
    private let cornerRadius: CGFloat
    private let reduceTransparency: () -> Bool
    private let increaseContrast: () -> Bool

    init(
        cornerRadius: CGFloat,
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.cornerRadius = cornerRadius
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true

        glass.style = .regular
        glass.cornerRadius = cornerRadius
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        applyDisplayOptions()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyDisplayOptions() {
        let solid = reduceTransparency()
        let highContrast = increaseContrast()
        glass.isHidden = solid

        let parent: NSView = solid ? self : glass
        let inPlace = solid ? content.superview === self : glass.contentView === content
        if !inPlace {
            glass.contentView = nil
            content.removeFromSuperview()
            if solid {
                addSubview(content)
            } else {
                glass.contentView = content
            }
            content.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
                content.topAnchor.constraint(equalTo: parent.topAnchor),
                content.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
            ])
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = solid ? NSColor.windowBackgroundColor.cgColor : nil
            // Let native `NSGlassEffectView` draw its own specular rim in regular glass mode.
            if solid || highContrast {
                layer?.borderWidth = highContrast ? 1.5 : 0.5
                layer?.borderColor = (highContrast ? NSColor.labelColor : NSColor.labelColor.withAlphaComponent(0.14)).cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions()
    }
}

// MARK: - Interactive Pill / Tile Base

/// Shared base for non-activating Launcher controls with hover, press-inside,
/// VoiceOver press, and appearance-change handling.
@MainActor
class LauncherInteractiveView: NSView {
    private let tracksHover: Bool
    private var isTrackingPress = false
    private(set) var isHovered = false
    private(set) var isPressedInside = false

    var onPress: (() -> Void)?

    init(frame: NSRect = .zero, tracksHover: Bool = true) {
        self.tracksHover = tracksHover
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func resetInteractionState() {
        isHovered = false
        isTrackingPress = false
        isPressedInside = false
    }

    func applyColors() {}

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard tracksHover else { return }
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard tracksHover else { return }
        isHovered = true
        applyColors()
    }

    override func mouseExited(with event: NSEvent) {
        guard tracksHover else { return }
        isHovered = false
        applyColors()
    }

    override func mouseDown(with event: NSEvent) {
        isTrackingPress = true
        isPressedInside = true
        applyColors()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != isPressedInside {
            isPressedInside = inside
            applyColors()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isTrackingPress = false
        isPressedInside = false
        applyColors()
        if inside {
            onPress?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// Applies shared dark/light and Increase Contrast fill/border for selectable pills and tiles,
    /// returning `true` when foreground content should render in high-contrast white.
    @discardableResult
    func applySelectablePillLayerStyle(
        selected: Bool,
        highContrast: Bool,
        selectedBorderWidth: CGFloat = 0.5,
        highContrastBorderWidth: CGFloat = 1,
        selectedDarkFillAlpha: CGFloat = 0.28,
        selectedDarkBorderAlpha: CGFloat = 0.58,
        selectedLightBorderAlpha: CGFloat = 0.36
    ) -> Bool {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if selected {
            if highContrast {
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                layer?.borderWidth = highContrastBorderWidth
                layer?.borderColor = NSColor.labelColor.cgColor
                return true
            }
            layer?.backgroundColor = NSColor.controlAccentColor
                .withAlphaComponent(isDark ? selectedDarkFillAlpha : 0.16).cgColor
            layer?.borderWidth = selectedBorderWidth
            layer?.borderColor = NSColor.controlAccentColor
                .withAlphaComponent(isDark ? selectedDarkBorderAlpha : selectedLightBorderAlpha).cgColor
            return false
        }
        let alpha: CGFloat = isPressedInside ? 0.14 : (isHovered ? 0.08 : 0)
        layer?.backgroundColor = alpha > 0 ? NSColor.labelColor.withAlphaComponent(alpha).cgColor : nil
        layer?.borderWidth = 0
        layer?.borderColor = nil
        return false
    }
}

// MARK: - Inline Calculator Answer Pill

/// Right-aligned inline answer pill (`= 558 ↵`) rendered inside the Direction B search capsule.
final class LauncherCalcPillButton: LauncherInteractiveView {
    private let valueLabel = NSTextField(labelWithString: "")
    private let returnCap = LauncherKeycapView(text: "↵")
    private var isEmphasized = false

    init(frame frameRect: NSRect = .zero) {
        super.init(frame: frameRect, tracksHover: false)
        layer?.cornerRadius = 14

        valueLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        valueLabel.lineBreakMode = .byTruncatingMiddle
        valueLabel.maximumNumberOfLines = 1
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        valueLabel.setAccessibilityElement(false)
        valueLabel.cell?.setAccessibilityElement(false)

        let stack = NSStackView(views: [valueLabel, returnCap])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 28),
            widthAnchor.constraint(lessThanOrEqualToConstant: 260),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(result: LauncherCalculationResult?, selected: Bool) {
        guard let result else {
            isHidden = true
            isEmphasized = false
            resetInteractionState()
            return
        }
        isHidden = false
        isEmphasized = selected
        valueLabel.stringValue = "= \(result.formattedValue)"
        toolTip = "Press Return or click to copy \(result.copyValue)"
        setAccessibilityLabel("Calculation result \(result.formattedValue). Press Return to copy.")
        invalidateIntrinsicContentSize()
        applyColors()
    }

    override func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isEmphasized {
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                layer?.borderWidth = 0
                valueLabel.textColor = .white
                returnCap.setEmphasized(true)
            } else {
                let fillAlpha: CGFloat = isPressedInside ? 0.24 : 0.14
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(fillAlpha).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor
                valueLabel.textColor = .labelColor
                returnCap.setEmphasized(false)
            }
            layer?.opacity = (isEmphasized && isPressedInside) ? 0.82 : 1
        }
    }
}

// MARK: - Keycap Badge

final class LauncherKeycapView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var emphasized = false

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        label.stringValue = text
        label.font = .monospacedSystemFont(ofSize: 10.5, weight: .medium)
        label.alignment = .center
        label.setAccessibilityElement(false)
        label.cell?.setAccessibilityElement(false)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 20),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(false)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setText(_ text: String) {
        label.stringValue = text
    }

    func setEmphasized(_ emphasized: Bool) {
        self.emphasized = emphasized
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if emphasized {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
                label.textColor = .white
            } else {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
                label.textColor = .secondaryLabelColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}

// MARK: - Table Cell Views

final class LauncherSectionHeaderCellView: NSTableCellView {
    private let titleLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        textField = titleLabel
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LauncherMetrics.cellHorizontalInset),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -LauncherMetrics.cellHorizontalInset),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(title: String) {
        titleLabel.stringValue = title.uppercased()
    }
}

final class LauncherItemCellView: NSTableCellView {
    private let iconContainer = NSView()
    private let iconView = NSImageView()
    private let runningDot = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let shortcutHintLabel = NSTextField(labelWithString: "")
    private let hintsStack = NSStackView()
    private let secondaryKeycap = LauncherKeycapView(text: "⌘↵")
    private let actionsKeycap = LauncherKeycapView(text: "⌘K")
    private let returnKeycap = LauncherKeycapView(text: "↵")

    private var currentTitle = ""
    private var currentRanges: [NSRange] = []
    private var currentCategory: LauncherItemCategory = .app
    private var currentHasSecondaryAction = false
    private var currentIsSymbolBadge = false
    private var currentShortcutHint: String?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        iconContainer.wantsLayer = true
        iconContainer.layer?.masksToBounds = false
        iconContainer.translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(iconView)

        runningDot.wantsLayer = true
        runningDot.layer?.cornerRadius = 3
        runningDot.isHidden = true
        runningDot.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(runningDot)

        titleLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
        titleLabel.maximumNumberOfLines = 1
        titleLabel.cell?.usesSingleLineMode = true
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.cell?.usesSingleLineMode = true
        subtitleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.setAccessibilityElement(false)
        subtitleLabel.cell?.setAccessibilityElement(false)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        shortcutHintLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        shortcutHintLabel.textColor = .secondaryLabelColor
        shortcutHintLabel.alignment = .right
        shortcutHintLabel.maximumNumberOfLines = 1
        shortcutHintLabel.cell?.usesSingleLineMode = true
        shortcutHintLabel.setContentHuggingPriority(.required, for: .horizontal)
        shortcutHintLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcutHintLabel.setAccessibilityElement(false)
        shortcutHintLabel.cell?.setAccessibilityElement(false)
        shortcutHintLabel.isHidden = true

        hintsStack.orientation = .horizontal
        hintsStack.alignment = .centerY
        hintsStack.spacing = 4
        hintsStack.setViews([secondaryKeycap, actionsKeycap, returnKeycap], in: .leading)
        hintsStack.setHuggingPriority(.required, for: .horizontal)
        hintsStack.setContentHuggingPriority(.required, for: .horizontal)
        hintsStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        hintsStack.setAccessibilityElement(false)
        hintsStack.isHidden = true

        textField = titleLabel
        imageView = iconView

        let rowStack = NSStackView(views: [iconContainer, textStack, shortcutHintLabel, hintsStack])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.distribution = .fill
        rowStack.spacing = 10
        rowStack.detachesHiddenViews = true
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LauncherMetrics.cellHorizontalInset),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LauncherMetrics.cellHorizontalInset),
            rowStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            iconContainer.widthAnchor.constraint(equalToConstant: LauncherMetrics.iconSize),
            iconContainer.heightAnchor.constraint(equalToConstant: LauncherMetrics.iconSize),
            iconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: LauncherMetrics.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: LauncherMetrics.iconSize),

            runningDot.widthAnchor.constraint(equalToConstant: 6),
            runningDot.heightAnchor.constraint(equalToConstant: 6),
            runningDot.trailingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 2),
            runningDot.bottomAnchor.constraint(equalTo: iconContainer.bottomAnchor, constant: 2),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    func configure(matched: LauncherMatchedItem, icon: NSImage?) {
        let item = matched.item
        currentTitle = item.title
        currentRanges = matched.matchedUTF16Ranges
        currentCategory = item.category
        currentHasSecondaryAction = !item.secondaryActions.isEmpty
        currentShortcutHint = item.shortcutHint
        shortcutHintLabel.stringValue = item.shortcutHint ?? ""

        subtitleLabel.stringValue = item.isRunning ? "\(item.subtitle) · Running" : item.subtitle
        runningDot.isHidden = !item.isRunning

        if let icon {
            currentIsSymbolBadge = false
            iconContainer.layer?.backgroundColor = nil
            iconContainer.layer?.cornerRadius = 0
            iconView.image = icon
            iconView.contentTintColor = nil
            iconView.symbolConfiguration = nil
        } else if let symbolName = item.symbolName {
            currentIsSymbolBadge = true
            iconContainer.layer?.cornerRadius = 7
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        } else {
            currentIsSymbolBadge = true
            iconContainer.layer?.cornerRadius = 7
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            iconView.image = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }

        secondaryKeycap.isHidden = !currentHasSecondaryAction
        let spoken = item.isRunning ? "\(item.title), \(item.subtitle), running" : "\(item.title), \(item.subtitle)"
        titleLabel.cell?.setAccessibilityValue(spoken)
        applyColors()
    }

    private func applyColors() {
        let highlighted = backgroundStyle == .emphasized
        hintsStack.isHidden = !highlighted
        shortcutHintLabel.isHidden = (currentShortcutHint?.isEmpty ?? true)
        shortcutHintLabel.textColor = highlighted
            ? .alternateSelectedControlTextColor.withAlphaComponent(0.85)
            : .secondaryLabelColor
        secondaryKeycap.setEmphasized(highlighted)
        actionsKeycap.setEmphasized(highlighted)
        returnKeycap.setEmphasized(highlighted)

        let baseColor: NSColor = highlighted ? .alternateSelectedControlTextColor : .labelColor
        let matchColor: NSColor = highlighted ? .alternateSelectedControlTextColor : .controlAccentColor
        let subtitleColor: NSColor = highlighted
            ? .alternateSelectedControlTextColor.withAlphaComponent(0.8)
            : .secondaryLabelColor

        titleLabel.attributedStringValue = Self.highlightedTitle(
            currentTitle,
            ranges: currentRanges,
            baseColor: baseColor,
            matchColor: matchColor,
            emphasizedRow: highlighted
        )
        subtitleLabel.textColor = subtitleColor

        effectiveAppearance.performAsCurrentDrawingAppearance {
            runningDot.layer?.backgroundColor = (highlighted ? NSColor.white : NSColor.systemGreen).cgColor
            if currentIsSymbolBadge {
                let badgeBg: NSColor = highlighted
                    ? NSColor.white.withAlphaComponent(0.20)
                    : Self.badgeTint(for: currentCategory).withAlphaComponent(0.14)
                iconContainer.layer?.backgroundColor = badgeBg.cgColor
                iconView.contentTintColor = highlighted ? .white : Self.badgeTint(for: currentCategory)
            }
        }
    }

    private static func badgeTint(for category: LauncherItemCategory) -> NSColor {
        switch category {
        case .app: .secondaryLabelColor
        case .systemSetting: .systemGray
        case .mysliAction: .controlAccentColor
        case .meeting: .systemPink
        case .menuItem: .systemTeal
        case .file: .systemBlue
        }
    }

    static func highlightedTitle(
        _ title: String,
        ranges: [NSRange],
        baseColor: NSColor,
        matchColor: NSColor,
        emphasizedRow: Bool
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let baseFont = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        let matchFont = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        let attributed = NSMutableAttributedString(
            string: title,
            attributes: [.font: baseFont, .foregroundColor: baseColor, .paragraphStyle: paragraph]
        )
        let utf16Length = (title as NSString).length
        for range in ranges where range.location >= 0 && range.location + range.length <= utf16Length && range.length > 0 {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: matchFont,
                .foregroundColor: matchColor,
            ]
            if emphasizedRow {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            attributed.addAttributes(attrs, range: range)
        }
        return attributed
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}

final class LauncherEmptyCellView: NSTableCellView {
    private let messageLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        messageLabel.font = .systemFont(ofSize: 13)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.alignment = .center
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        textField = messageLabel
        addSubview(messageLabel)
        NSLayoutConstraint.activate([
            messageLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(message: String) {
        messageLabel.stringValue = message
    }
}
