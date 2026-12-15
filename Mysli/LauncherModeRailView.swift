import Cocoa

/// Direction B quick-mode rail sitting between the floating search capsule and morphing drawer.
///
/// Renders selectable mode pills (`All`, `Emoji & Symbols :`) on the left and a subtle `Tab` hint
/// on the right inside a compact Liquid Glass pill surface so the rail stays legible over any backdrop.
@MainActor
final class LauncherModeRailView: NSView {
    private let surface: LauncherGlassSurface
    private let pillsStack = NSStackView()
    private let hintLabel = NSTextField(labelWithString: "Tab cycles modes")
    private var pillButtons: [LauncherMode: ModePillView] = [:]
    private let increaseContrast: () -> Bool
    private var selectedMode: LauncherMode = .all

    var onSelectMode: ((LauncherMode) -> Void)?

    init(
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.increaseContrast = increaseContrast
        self.surface = LauncherGlassSurface(
            cornerRadius: LauncherMetrics.modeRailCornerRadius,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)

        pillsStack.orientation = .horizontal
        pillsStack.alignment = .centerY
        pillsStack.spacing = 6
        pillsStack.translatesAutoresizingMaskIntoConstraints = false

        for mode in LauncherMode.allCases {
            let pill = ModePillView(mode: mode, increaseContrast: increaseContrast)
            pill.onPress = { [weak self] in self?.onSelectMode?(mode) }
            pillButtons[mode] = pill
            pillsStack.addArrangedSubview(pill)
        }

        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.setContentHuggingPriority(.required, for: .horizontal)
        hintLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        hintLabel.setAccessibilityElement(false)
        hintLabel.cell?.setAccessibilityElement(false)
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        surface.content.addSubview(pillsStack)
        surface.content.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),

            pillsStack.leadingAnchor.constraint(equalTo: surface.content.leadingAnchor, constant: 6),
            pillsStack.centerYAnchor.constraint(equalTo: surface.content.centerYAnchor),

            hintLabel.leadingAnchor.constraint(greaterThanOrEqualTo: pillsStack.trailingAnchor, constant: 12),
            hintLabel.trailingAnchor.constraint(equalTo: surface.content.trailingAnchor, constant: -14),
            hintLabel.centerYAnchor.constraint(equalTo: surface.content.centerYAnchor),
        ])

        setAccessibilityElement(false)
        configure(selectedMode: .all)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(selectedMode: LauncherMode) {
        self.selectedMode = selectedMode
        for (mode, pill) in pillButtons {
            pill.setSelected(mode == selectedMode)
        }
    }

    func applyDisplayOptions() {
        surface.applyDisplayOptions()
        for pill in pillButtons.values {
            pill.applyColors()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions()
    }
}

/// Compact inline badge (`← Emoji`) displayed inside the search capsule while a sub-mode is active.
@MainActor
final class LauncherModeBadgeView: NSView {
    private let chevron = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "Emoji")
    private let increaseContrast: () -> Bool
    private var isHovered = false
    private var isTrackingPress = false
    private var isPressedInside = false

    var onExitMode: (() -> Void)?

    init(
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.increaseContrast = increaseContrast
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        translatesAutoresizingMaskIntoConstraints = false

        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        chevron.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        chevron.setAccessibilityElement(false)

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.setAccessibilityElement(false)
        titleLabel.cell?.setAccessibilityElement(false)

        let stack = NSStackView(views: [chevron, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Emoji & Symbols mode. Press to return to All.")
        toolTip = "Return to All (Escape or Backspace)"
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(mode: LauncherMode) {
        isHidden = (mode == .all)
        guard mode != .all else { return }
        titleLabel.stringValue = mode.badgeTitle
        setAccessibilityLabel("\(mode.title) mode. Press to return to All.")
        applyColors()
    }

    func applyDisplayOptions() {
        applyColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyColors()
    }

    override func mouseExited(with event: NSEvent) {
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
            onExitMode?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onExitMode?()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let highContrast = increaseContrast()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if highContrast {
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.labelColor.cgColor
                titleLabel.textColor = .white
                chevron.contentTintColor = .white
            } else {
                let baseAlpha: CGFloat = isDark ? 0.28 : 0.16
                let alpha = isPressedInside ? baseAlpha + 0.12 : (isHovered ? baseAlpha + 0.07 : baseAlpha)
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(alpha).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.55 : 0.36).cgColor
                titleLabel.textColor = .labelColor
                chevron.contentTintColor = .controlAccentColor
            }
        }
    }
}

// MARK: - Private Mode Pill

@MainActor
private final class ModePillView: NSView {
    private let mode: LauncherMode
    private let increaseContrast: () -> Bool
    private let titleLabel = NSTextField(labelWithString: "")
    private let prefixBadge: LauncherKeycapView?
    private var isSelected = false
    private var isHovered = false
    private var isTrackingPress = false
    private var isPressedInside = false

    var onPress: (() -> Void)?

    init(mode: LauncherMode, increaseContrast: @escaping () -> Bool) {
        self.mode = mode
        self.increaseContrast = increaseContrast
        self.prefixBadge = mode.prefixHint.map(LauncherKeycapView.init(text:))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 11

        titleLabel.stringValue = mode.title
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.setAccessibilityElement(false)
        titleLabel.cell?.setAccessibilityElement(false)

        var arranged: [NSView] = [titleLabel]
        if let prefixBadge {
            arranged.append(prefixBadge)
        }
        let stack = NSStackView(views: arranged)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: prefixBadge == nil ? -10 : -7),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        let spoken = mode.prefixHint.map { "\(mode.title), shortcut \($0)" } ?? mode.title
        setAccessibilityLabel(spoken)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setSelected(_ selected: Bool) {
        isSelected = selected
        setAccessibilityValue(NSNumber(value: selected))
        applyColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyColors()
    }

    override func mouseExited(with event: NSEvent) {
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

    func applyColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let highContrast = increaseContrast()
        titleLabel.font = .systemFont(ofSize: 12, weight: isSelected ? .semibold : .medium)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelected {
                if highContrast {
                    layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                    layer?.borderWidth = 1
                    layer?.borderColor = NSColor.labelColor.cgColor
                    titleLabel.textColor = .white
                    prefixBadge?.setEmphasized(true)
                } else {
                    layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.30 : 0.16).cgColor
                    layer?.borderWidth = 0.5
                    layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.62 : 0.40).cgColor
                    titleLabel.textColor = .labelColor
                    prefixBadge?.setEmphasized(false)
                }
            } else {
                let hoverAlpha: CGFloat = isPressedInside ? 0.14 : (isHovered ? 0.08 : 0)
                layer?.backgroundColor = hoverAlpha > 0 ? NSColor.labelColor.withAlphaComponent(hoverAlpha).cgColor : nil
                layer?.borderWidth = 0
                layer?.borderColor = nil
                titleLabel.textColor = isHovered ? .labelColor : .secondaryLabelColor
                prefixBadge?.setEmphasized(false)
            }
        }
    }
}
