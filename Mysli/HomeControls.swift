import Cocoa

@MainActor
class HoverRowButton: NSButton {
    private(set) var isHovered = false
    private var tracking: NSTrackingArea?

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                resetHover()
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
        resetHover()
    }

    override func mouseDown(with event: NSEvent) {
        resetHover()
        super.mouseDown(with: event)
    }

    override func viewDidHide() {
        super.viewDidHide()
        resetHover()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            resetHover()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func resetHover() {
        guard isHovered else { return }
        isHovered = false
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
        contentTintColor = ReadableColor.text(tint)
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
final class HomeQuickActionChipButton: NSButton {
    init(action: HomeQuickAction) {
        super.init(frame: .zero)
        title = action.title
        bezelStyle = .rounded
        controlSize = .regular
        image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: nil)
        symbolConfiguration = NSImage.SymbolConfiguration(scale: .small)
        imagePosition = .imageLeading
        imageHugsTitle = true
        keyEquivalent = ""
        if action.isActive {
            bezelColor = .systemTeal
            tintProminence = .secondary
            let textColor = ReadableColor.text(.systemTeal, on: .button)
            contentTintColor = textColor
            attributedTitle = NSAttributedString(
                string: action.title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .regular), weight: .medium),
                    .foregroundColor: textColor
                ]
            )
        }
        setAccessibilityLabel(action.accessibilityLabel)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

@MainActor
final class HomeQuickAskBarView: NSView, NSTextFieldDelegate {
    let questionField = NSTextField()
    let askButton = NSButton(title: "Ask", target: nil, action: nil)
    var onSubmit: ((String) -> Void)?

    private let glass = SettingsGlass(radius: 12)

    var focusableControls: [NSView] {
        [questionField, askButton]
    }

    override init(frame: NSRect) {
        super.init(frame: frame)

        let icon = NSImageView()
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        icon.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        icon.setAccessibilityElement(false)

        questionField.isBordered = false
        questionField.drawsBackground = false
        questionField.focusRingType = .none
        questionField.font = .systemFont(ofSize: 13)
        questionField.textColor = .labelColor
        questionField.usesSingleLineMode = true
        questionField.lineBreakMode = .byTruncatingTail
        questionField.placeholderString = "Ask across your meetings…"
        questionField.setAccessibilityLabel("Ask across your meetings")
        questionField.delegate = self
        questionField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        questionField.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        askButton.bezelStyle = .rounded
        askButton.controlSize = .small
        askButton.keyEquivalent = ""
        askButton.target = self
        askButton.action = #selector(askClicked)
        askButton.isEnabled = false
        askButton.setAccessibilityLabel("Ask")
        askButton.setContentHuggingPriority(.required, for: .horizontal)
        askButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [icon, questionField, askButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        glass.content.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: glass.content.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: glass.content.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: glass.content.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: glass.content.bottomAnchor, constant: -8),
            glass.heightAnchor.constraint(greaterThanOrEqualToConstant: 40)
        ])
        SettingsLayout.fill(glass, in: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func updatePlaceholder(hasKnowledgeBases: Bool) {
        let placeholder = hasKnowledgeBases
            ? "Ask your meetings and docs…"
            : "Ask across your meetings…"
        if questionField.placeholderString != placeholder {
            questionField.placeholderString = placeholder
            questionField.setAccessibilityLabel(hasKnowledgeBases ? "Ask your meetings and docs" : "Ask across your meetings")
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        updateAskButtonState()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        submitIfNonEmpty()
        return true
    }

    @objc private func askClicked() {
        submitIfNonEmpty()
    }

    private func submitIfNonEmpty() {
        let trimmed = questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        questionField.stringValue = ""
        updateAskButtonState()
        onSubmit?(trimmed)
    }

    private func updateAskButtonState() {
        let hasText = !questionField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        askButton.isEnabled = hasText
    }
}

@MainActor
final class HomeRowIconButton: HoverRowButton {
    init(symbolName: String, accessibilityLabel: String, toolTip: String) {
        super.init(cornerRadius: 6)
        let icon = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        Self.hideInternalAccessibility(in: icon)
        self.toolTip = toolTip
        setAccessibilityLabel(accessibilityLabel)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// Keeps the Send to Knowledge Base button as a sibling of the row button instead of nesting an `NSButton` inside an `NSButton`, which breaks AppKit's accessibility parent/child tree.
@MainActor
final class HomeRecentMeetingRowView: NSView {
    let rowButton: HomeRecentMeetingRowButton
    let sendToKBButton: HomeRowIconButton?

    init(meeting: HomeRecentMeeting, timeText: String, showSendToKB: Bool = false) {
        rowButton = HomeRecentMeetingRowButton(
            meeting: meeting,
            timeText: timeText,
            reserveSendToKBSlot: showSendToKB
        )
        if showSendToKB {
            sendToKBButton = HomeRowIconButton(
                symbolName: "tray.and.arrow.up",
                accessibilityLabel: "Send \(meeting.title) to Knowledge Base",
                toolTip: "Send to Knowledge Base…"
            )
        } else {
            sendToKBButton = nil
        }
        super.init(frame: .zero)

        SettingsLayout.fill(rowButton, in: self)
        if let sendToKBButton, let slot = rowButton.sendToKBSlot {
            sendToKBButton.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sendToKBButton)
            NSLayoutConstraint.activate([
                sendToKBButton.centerXAnchor.constraint(equalTo: slot.centerXAnchor),
                sendToKBButton.centerYAnchor.constraint(equalTo: slot.centerYAnchor)
            ])
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

@MainActor
final class HomeRecentMeetingRowButton: HoverRowButton {
    let sendToKBSlot: NSView?
    private let pillContainer = NSView()
    private let pillTint: NSColor

    init(meeting: HomeRecentMeeting, timeText: String, reserveSendToKBSlot: Bool = false) {
        pillTint = Self.pillColor(for: meeting.status)
        if reserveSendToKBSlot {
            let slot = NSView()
            slot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                slot.widthAnchor.constraint(equalToConstant: 26),
                slot.heightAnchor.constraint(equalToConstant: 26)
            ])
            slot.setContentHuggingPriority(.required, for: .horizontal)
            slot.setContentCompressionResistancePriority(.required, for: .horizontal)
            Self.hideInternalAccessibility(in: slot)
            sendToKBSlot = slot
        } else {
            sendToKBSlot = nil
        }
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

        var subtitleParts: [String] = []
        if !timeText.isEmpty { subtitleParts.append(timeText) }
        let filedText = meeting.filedInKnowledgeBases.isEmpty
            ? nil
            : "Filed in \(meeting.filedInKnowledgeBases.joined(separator: ", "))"
        if let filedText { subtitleParts.append(filedText) }
        if !subtitleParts.isEmpty {
            let subtitleField = NSTextField(labelWithString: subtitleParts.joined(separator: " · "))
            subtitleField.font = .systemFont(ofSize: 11)
            subtitleField.textColor = .secondaryLabelColor
            subtitleField.lineBreakMode = .byTruncatingTail
            subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            SettingsLayout.add(subtitleField, to: leftStack)
        }

        let pillLabel = NSTextField(labelWithString: meeting.status.label)
        pillLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        pillLabel.textColor = meeting.status == .summarized
            ? ReadableColor.quiet
            : ReadableColor.text(pillTint, onFillAlpha: 0.12)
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

        var rowViews: [NSView] = [leftStack]
        if let sendToKBSlot {
            rowViews.append(sendToKBSlot)
        }
        rowViews.append(contentsOf: [pillContainer, chevron])

        let row = NSStackView(views: rowViews)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        SettingsLayout.fill(row, in: self)
        Self.hideInternalAccessibility(in: leftStack)
        Self.hideInternalAccessibility(in: pillContainer)
        Self.hideInternalAccessibility(in: chevron)

        let parts = [meeting.title, timeText, filedText ?? "", meeting.status.label].filter { !$0.isEmpty }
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

        SettingsLayout.fill(stack, in: self, insets: NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8))
        Self.hideInternalAccessibility(in: stack)

        let pathText = "\(doc.vaultName) / \(doc.relativePath)"
        setAccessibilityLabel(doc.fileURL != nil ? "\(pathText). Open document." : pathText)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
