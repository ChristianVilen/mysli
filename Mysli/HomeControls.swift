import Cocoa

@MainActor
class HoverRowButton: NSButton {
    private(set) var isHovered = false
    private var tracking: NSTrackingArea?

    override var isEnabled: Bool {
        didSet {
            if !isEnabled && isHovered {
                isHovered = false
                updateAppearance()
            }
        }
    }

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        keyEquivalent = ""
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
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
        guard isEnabled else { return }
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovered else { return }
        isHovered = false
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isHovered && isEnabled)
                ? NSColor.labelColor.withAlphaComponent(0.06).cgColor
                : nil
        }
    }

    /// Prevents VoiceOver from reading internal labels separately from the button's combined accessibility label.
    static func hideInternalAccessibility(in view: NSView) {
        view.setAccessibilityElement(false)
        for child in view.subviews {
            hideInternalAccessibility(in: child)
        }
    }
}

@MainActor
final class HomeChipFlowView: NSView {
    private let spacingX: CGFloat = 8
    private let spacingY: CGFloat = 6
    private var chips: [NSButton] = []
    private var lastWidth: CGFloat = 0

    override var isFlipped: Bool { true }

    func setChips(_ buttons: [NSButton]) {
        chips.forEach { $0.removeFromSuperview() }
        chips = buttons
        for chip in buttons {
            chip.translatesAutoresizingMaskIntoConstraints = true
            addSubview(chip)
        }
        needsLayout = true
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let width = bounds.width > 1 ? bounds.width : 360
        let height = layoutHeight(for: width, applyFrames: false)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func layout() {
        super.layout()
        let width = bounds.width > 1 ? bounds.width : 360
        _ = layoutHeight(for: width, applyFrames: true)
        if abs(width - lastWidth) > 0.5 {
            lastWidth = width
            invalidateIntrinsicContentSize()
        }
    }

    private func layoutHeight(for maxWidth: CGFloat, applyFrames: Bool) -> CGFloat {
        guard !chips.isEmpty else { return 0 }
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for chip in chips {
            let ideal = chip.fittingSize
            let chipWidth = min(ideal.width, maxWidth)
            let chipHeight = max(ideal.height, 24)
            if x > 0 && x + chipWidth > maxWidth {
                x = 0
                y += rowHeight + spacingY
                rowHeight = 0
            }
            if applyFrames {
                chip.frame = NSRect(x: x, y: y, width: chipWidth, height: chipHeight)
            }
            x += chipWidth + spacingX
            rowHeight = max(rowHeight, chipHeight)
        }
        return y + rowHeight
    }
}

@MainActor
final class HomeAttentionChipButton: NSButton {
    private let chipTint: NSColor

    init(title: String, symbolName: String, tint: NSColor) {
        self.chipTint = tint
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        bezelStyle = .inline
        wantsLayer = true
        font = .systemFont(ofSize: 11.5, weight: .medium)
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        imagePosition = .imageLeading
        imageHugsTitle = true
        contentTintColor = tint
        keyEquivalent = ""
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 18, height: max(base.height + 6, 24))
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = chipTint.withAlphaComponent(0.14).cgColor
            layer?.borderColor = chipTint.withAlphaComponent(0.35).cgColor
            layer?.borderWidth = 0.75
        }
    }
}

@MainActor
final class HomeRecentMeetingRowButton: HoverRowButton {
    private let pillContainer = NSView()
    private let pillTint: NSColor

    init(meeting: HomeRecentMeeting, timeText: String) {
        pillTint = Self.pillColor(for: meeting.status)
        super.init(cornerRadius: 8)

        let titleField = NSTextField(labelWithString: meeting.title)
        titleField.font = .systemFont(ofSize: 13, weight: .medium)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let leftStack = SettingsLayout.stack(spacing: 2)
        leftStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        leftStack.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        leftStack.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        SettingsLayout.add(titleField, to: leftStack)

        if !timeText.isEmpty {
            let timeField = NSTextField(labelWithString: timeText)
            timeField.font = .systemFont(ofSize: 11)
            timeField.textColor = .secondaryLabelColor
            timeField.lineBreakMode = .byTruncatingTail
            timeField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            SettingsLayout.add(timeField, to: leftStack)
        }

        let pillLabel = NSTextField(labelWithString: meeting.status.label)
        pillLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        pillLabel.textColor = pillTint
        pillLabel.setContentHuggingPriority(.required, for: .horizontal)
        pillLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        pillContainer.wantsLayer = true
        pillContainer.layer?.cornerRadius = 9
        pillContainer.translatesAutoresizingMaskIntoConstraints = false
        pillLabel.translatesAutoresizingMaskIntoConstraints = false
        pillContainer.addSubview(pillLabel)
        NSLayoutConstraint.activate([
            pillLabel.leadingAnchor.constraint(equalTo: pillContainer.leadingAnchor, constant: 8),
            pillLabel.trailingAnchor.constraint(equalTo: pillContainer.trailingAnchor, constant: -8),
            pillLabel.topAnchor.constraint(equalTo: pillContainer.topAnchor, constant: 2),
            pillLabel.bottomAnchor.constraint(equalTo: pillContainer.bottomAnchor, constant: -2)
        ])

        let chevron = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        chevron.contentTintColor = .tertiaryLabelColor
        chevron.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [leftStack, pillContainer, chevron])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        SettingsLayout.fill(row, in: self)
        Self.hideInternalAccessibility(in: row)

        let parts = [meeting.title, timeText, meeting.status.label].filter { !$0.isEmpty }
        setAccessibilityLabel(parts.joined(separator: ", "))
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateAppearance() {
        super.updateAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pillContainer.layer?.backgroundColor = pillTint.withAlphaComponent(0.12).cgColor
        }
    }

    private static func pillColor(for status: HomeRecentMeeting.Status) -> NSColor {
        switch status {
        case .summarized: return .secondaryLabelColor
        case .wordsToCheck: return .controlAccentColor
        case .processing: return .systemOrange
        case .failed, .recording: return .systemRed
        }
    }
}

@MainActor
final class PrepRelatedDocRowButton: HoverRowButton {
    init(doc: PrepRelatedDoc) {
        super.init(cornerRadius: 6)
        isEnabled = doc.fileURL != nil

        let pathLabel = NSTextField(labelWithString: "\(doc.vaultName) / \(doc.relativePath)")
        pathLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        pathLabel.textColor = doc.fileURL != nil ? .controlAccentColor : .labelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = SettingsLayout.stack(spacing: 3)
        SettingsLayout.add(pathLabel, to: stack)

        let excerptText = doc.excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !excerptText.isEmpty {
            let excerptLabel = SettingsLayout.label(excerptText, size: 11.5, secondary: true)
            excerptLabel.maximumNumberOfLines = 3
            excerptLabel.lineBreakMode = .byTruncatingTail
            SettingsLayout.add(excerptLabel, to: stack)
        }

        stack.edgeInsets = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
        SettingsLayout.fill(stack, in: self)
        Self.hideInternalAccessibility(in: stack)

        let pathText = "\(doc.vaultName) / \(doc.relativePath)"
        setAccessibilityLabel(doc.fileURL != nil ? "\(pathText). Open document." : pathText)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
