import AppKit

struct MeetingDetailHeaderState: Equatable {
    var metadataText: String = ""
    var filedInNames: [String] = []
    var canRetry: Bool = false
    var wordsToCheck: Int = 0
    var canSendToKB: Bool = false
    var canCopySummary: Bool = false
    var hasMeeting: Bool = false
}

@MainActor
struct MeetingDetailHeaderActions {
    var onRetry: () -> Void
    var onCheckWords: () -> Void
    var onSendToKB: () -> Void
    var onCopySummary: () -> Void
    var moreMenu: NSMenu
}

@MainActor
final class MeetingDetailHeaderBar: NSView {
    let listToggleButton = MeetingHeaderIconButton(symbolName: "list.bullet",
                                                   label: "Hide Meetings List",
                                                   toolTip: "Hide Meetings List")
    let metadataLabel = NSTextField(labelWithString: "")
    let filedPill = MeetingHeaderFiledPill()
    let retryButton = MeetingHeaderPillButton(title: "Retry", symbolName: "arrow.clockwise", style: .neutral)
    let checkWordsButton = MeetingHeaderPillButton(title: "Check Words", symbolName: "text.magnifyingglass", style: .accent)
    let sendToKBButton = MeetingHeaderIconButton(symbolName: "tray.and.arrow.up",
                                                 label: "Send to Knowledge Base",
                                                 toolTip: "Send to Knowledge Base…")
    let copySummaryButton = MeetingHeaderIconButton(symbolName: "doc.on.doc",
                                                    label: "Copy Summary",
                                                    toolTip: "Copy the text of summary.md")
    let moreButton = MeetingHeaderIconButton(symbolName: "ellipsis.circle",
                                             label: "More",
                                             toolTip: "More")
    let inspectorToggleButton = MeetingHeaderIconButton(symbolName: "sidebar.right",
                                                        label: "Hide Transcript and Notes",
                                                        toolTip: "Hide Transcript & Notes")

    var actions: MeetingDetailHeaderActions?
    var onToggleList: (() -> Void)?
    var onToggleInspector: (() -> Void)?

    /// The buttons in reading order, for Tab.
    var keyViews: [NSView] {
        [listToggleButton, retryButton, checkWordsButton, sendToKBButton, copySummaryButton, moreButton, inspectorToggleButton]
    }

    private static let rowHeight: CGFloat = 30
    private static let secondRowHeight: CGFloat = 26
    private static let pillMinimumWidth: CGFloat = 110
    private let leftStack = NSStackView()
    private let infoStack = NSStackView()
    private let rightStack = NSStackView()
    private var hasSecondRow = false
    private lazy var height = heightAnchor.constraint(equalToConstant: Self.rowHeight)

    override init(frame: NSRect) {
        super.init(frame: frame)

        metadataLabel.font = .systemFont(ofSize: 12, weight: .medium)
        metadataLabel.textColor = .secondaryLabelColor
        metadataLabel.lineBreakMode = .byTruncatingTail
        // Above the filed pill, which gets shorter first, and below the 500 that resizes the window.
        metadataLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(489), for: .horizontal)
        metadataLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        retryButton.target = self
        retryButton.action = #selector(retryClicked)
        retryButton.toolTip = "Retry"
        retryButton.setAccessibilityLabel("Retry")

        checkWordsButton.target = self
        checkWordsButton.action = #selector(checkWordsClicked)
        checkWordsButton.toolTip = "Check Words"
        checkWordsButton.setAccessibilityLabel("Check Words")

        sendToKBButton.target = self
        sendToKBButton.action = #selector(sendToKBClicked)

        copySummaryButton.target = self
        copySummaryButton.action = #selector(copySummaryClicked)

        moreButton.target = self
        moreButton.action = #selector(moreClicked)

        listToggleButton.target = self
        listToggleButton.action = #selector(listToggleClicked)
        listToggleButton.isHidden = true

        inspectorToggleButton.target = self
        inspectorToggleButton.action = #selector(inspectorToggleClicked)

        for view in [metadataLabel, filedPill] { infoStack.addArrangedSubview(view) }
        for view in [listToggleButton, infoStack] { leftStack.addArrangedSubview(view) }
        for stack in [infoStack, leftStack] {
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = 8
            stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }

        for view in [
            retryButton,
            checkWordsButton,
            sendToKBButton,
            copySummaryButton,
            moreButton,
            inspectorToggleButton,
        ] as [NSView] { rightStack.addArrangedSubview(view) }
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 4
        rightStack.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(490), for: .horizontal)
        rightStack.setContentHuggingPriority(.required, for: .horizontal)

        for stack in [leftStack, rightStack] {
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
        }

        let filedMaxWidth = filedPill.widthAnchor.constraint(lessThanOrEqualToConstant: 210)
        filedMaxWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            height,
            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftStack.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.rowHeight / 2),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),
            rightStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightStack.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.rowHeight / 2),
            filedMaxWidth,
        ])
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateRows()
    }

    /// Moves the date and the filed pill to a second row when the buttons leave no room for them.
    private func updateRows() {
        guard bounds.width > 0 else { return }
        let pill = filedPill.isHidden ? 0 : min(filedPill.fittingSize.width, Self.pillMinimumWidth) + 8
        let info = metadataLabel.isHidden && filedPill.isHidden ? 0 : metadataLabel.intrinsicContentSize.width + pill + 8
        let toggle = listToggleButton.isHidden ? 0 : listToggleButton.intrinsicContentSize.width + 8
        let needsSecondRow = info > 0 && toggle + info + rightStack.fittingSize.width > bounds.width
        guard needsSecondRow != hasSecondRow else { return }
        hasSecondRow = needsSecondRow
        if needsSecondRow {
            leftStack.removeArrangedSubview(infoStack)
            infoStack.removeFromSuperview()
            infoStack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(infoStack)
            NSLayoutConstraint.activate([
                infoStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                infoStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
                infoStack.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.rowHeight + Self.secondRowHeight / 2),
            ])
        } else {
            infoStack.removeFromSuperview()
            leftStack.addArrangedSubview(infoStack)
        }
        height.constant = Self.rowHeight + (needsSecondRow ? Self.secondRowHeight : 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(_ state: MeetingDetailHeaderState,
                isCompactLayout: Bool,
                isShowingMeeting: Bool,
                isInspectorVisible: Bool,
                isListVisible: Bool? = nil) {
        if let isListVisible, onToggleList != nil {
            listToggleButton.isHidden = false
            listToggleButton.isActive = isListVisible
            let label = isListVisible ? "Hide Meetings List" : "Show Meetings List"
            listToggleButton.toolTip = label
            listToggleButton.setAccessibilityLabel(label)
        } else {
            listToggleButton.isHidden = true
        }
        metadataLabel.stringValue = state.metadataText
        metadataLabel.isHidden = state.metadataText.isEmpty
        metadataLabel.toolTip = state.metadataText.isEmpty ? nil : state.metadataText

        filedPill.setKnowledgeBases(state.filedInNames)

        let hasActions = actions != nil
        retryButton.isHidden = !hasActions || !state.canRetry

        let words = state.wordsToCheck
        checkWordsButton.isHidden = !hasActions || words <= 0
        if words > 0 {
            let label = "Check Words (\(words))"
            checkWordsButton.title = label
            checkWordsButton.toolTip = label
            checkWordsButton.setAccessibilityLabel(label)
        }

        sendToKBButton.isHidden = !hasActions || !state.canSendToKB
        sendToKBButton.isEnabled = hasActions && state.canSendToKB

        copySummaryButton.isHidden = !hasActions || !state.hasMeeting
        copySummaryButton.isEnabled = hasActions && state.hasMeeting && state.canCopySummary

        moreButton.isHidden = !hasActions
        moreButton.isEnabled = hasActions

        let canToggleInspector = isShowingMeeting && (!hasActions || state.hasMeeting)
        inspectorToggleButton.isHidden = isCompactLayout || !canToggleInspector
        inspectorToggleButton.isActive = isInspectorVisible
        inspectorToggleButton.toolTip = isInspectorVisible ? "Hide Transcript & Notes" : "Show Transcript & Notes"
        inspectorToggleButton.setAccessibilityLabel(isInspectorVisible ? "Hide Transcript and Notes" : "Show Transcript and Notes")
        updateRows()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        listToggleButton.applyDisplayOptions(options)
        filedPill.applyDisplayOptions(options)
        retryButton.applyDisplayOptions(options)
        checkWordsButton.applyDisplayOptions(options)
        sendToKBButton.applyDisplayOptions(options)
        copySummaryButton.applyDisplayOptions(options)
        moreButton.applyDisplayOptions(options)
        inspectorToggleButton.applyDisplayOptions(options)
    }

    @objc private func retryClicked() {
        actions?.onRetry()
    }

    @objc private func checkWordsClicked() {
        actions?.onCheckWords()
    }

    @objc private func sendToKBClicked() {
        actions?.onSendToKB()
    }

    @objc private func copySummaryClicked() {
        actions?.onCopySummary()
    }

    @objc private func moreClicked() {
        guard let menu = actions?.moreMenu else { return }
        moreButton.clearHover()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
    }

    @objc private func listToggleClicked() {
        onToggleList?()
    }

    @objc private func inspectorToggleClicked() {
        onToggleInspector?()
    }
}

@MainActor
final class MeetingHeaderFiledPill: NSView {
    let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var displayOptions = SettingsDisplayOptions.current
    private var currentNames: [String] = []

    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        isHidden = true

        let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        icon.image = NSImage(systemSymbolName: "books.vertical.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        icon.contentTintColor = .controlAccentColor
        icon.setAccessibilityElement(false)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)

        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .controlAccentColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        SettingsLayout.fill(stack, in: self)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setKnowledgeBases(_ names: [String]) {
        guard names != currentNames else { return }
        currentNames = names
        let text = names.isEmpty ? "" : "Filed in \(names.joined(separator: ", "))"
        label.stringValue = text
        toolTip = text.isEmpty ? nil : text
        setAccessibilityElement(!text.isEmpty)
        setAccessibilityLabel(text)
        isHidden = names.isEmpty
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor
            layer?.borderWidth = displayOptions.increaseContrast ? 1.0 : 0.5
            layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(displayOptions.increaseContrast ? 0.65 : 0.25).cgColor
        }
    }
}

@MainActor
final class MeetingHeaderIconButton: NSButton {
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            contentTintColor = isActive ? .labelColor : .secondaryLabelColor
            needsDisplay = true
        }
    }

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            if !isEnabled && isHovered { isHovered = false }
            alphaValue = isEnabled ? 1.0 : 0.38
            needsDisplay = true
        }
    }

    override var wantsUpdateLayer: Bool { true }

    private var displayOptions = SettingsDisplayOptions.current
    private var isHovered = false
    private var tracking: NSTrackingArea?

    init(symbolName: String, label: String, toolTip: String) {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        keyEquivalent = ""
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?
            .withSymbolConfiguration(config)
        imagePosition = .imageOnly
        contentTintColor = .secondaryLabelColor
        self.toolTip = toolTip
        setAccessibilityLabel(label)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 26) }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        needsDisplay = true
    }

    func clearHover() {
        guard isHovered else { return }
        isHovered = false
        needsDisplay = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        clearHover()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { clearHover() }
    }

    override func mouseDown(with event: NSEvent) {
        clearHover()
        super.mouseDown(with: event)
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
        refreshHoverFromCursor()
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
    }

    private func refreshHoverFromCursor() {
        guard let window, isEnabled, !isHiddenOrHasHiddenAncestor else {
            clearHover()
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let hovered = bounds.contains(point)
        if isHovered != hovered {
            isHovered = hovered
            needsDisplay = true
        }
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if !isEnabled {
                layer?.backgroundColor = nil
                layer?.borderWidth = 0
                layer?.borderColor = nil
                return
            }
            if isHovered {
                let alpha: CGFloat = displayOptions.increaseContrast ? (isActive ? 0.16 : 0.12) : (isActive ? 0.12 : 0.07)
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor
            } else if isActive {
                let alpha: CGFloat = displayOptions.increaseContrast ? 0.12 : 0.08
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor
            } else {
                layer?.backgroundColor = nil
            }
            if displayOptions.increaseContrast {
                layer?.borderWidth = 1.0
                layer?.borderColor = NSColor.labelColor.withAlphaComponent((isActive || isHovered) ? 0.50 : 0.25).cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }
}

@MainActor
final class MeetingHeaderPillButton: NSButton {
    enum Style {
        case accent
        case neutral
    }

    override var wantsUpdateLayer: Bool { true }

    override var title: String {
        didSet {
            guard title != oldValue else { return }
            applyForegroundStyle()
        }
    }

    private let style: Style
    private var displayOptions = SettingsDisplayOptions.current
    private var isHovered = false
    private var tracking: NSTrackingArea?

    init(title: String, symbolName: String, style: Style) {
        self.style = style
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .inline
        keyEquivalent = ""
        wantsLayer = true
        font = .systemFont(ofSize: 11.5, weight: .medium)
        lineBreakMode = .byTruncatingTail
        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        imagePosition = .imageLeading
        imageHugsTitle = true
        self.title = title
        if title.isEmpty { applyForegroundStyle() }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(NSLayoutConstraint.Priority(490), for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 16, height: max(base.height + 6, 24))
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        applyForegroundStyle()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyForegroundStyle()
        needsDisplay = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        clearHover()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { clearHover() }
    }

    override func mouseDown(with event: NSEvent) {
        clearHover()
        super.mouseDown(with: event)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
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
        refreshHoverFromCursor()
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
    }

    private func clearHover() {
        guard isHovered else { return }
        isHovered = false
        needsDisplay = true
    }

    private func refreshHoverFromCursor() {
        guard let window, isEnabled, !isHiddenOrHasHiddenAncestor else {
            clearHover()
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let hovered = bounds.contains(point)
        if isHovered != hovered {
            isHovered = hovered
            needsDisplay = true
        }
    }

    private func applyForegroundStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fgColor: NSColor
            switch style {
            case .accent:
                let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                if isDark {
                    let srgb = NSColor.controlAccentColor.usingColorSpace(.sRGB)
                    fgColor = displayOptions.increaseContrast
                        ? .white
                        : (srgb?.blended(withFraction: 0.38, of: .white) ?? .labelColor)
                } else {
                    fgColor = .controlAccentColor
                }
            case .neutral:
                fgColor = .labelColor
            }
            contentTintColor = fgColor
            let textFont = font ?? .systemFont(ofSize: 11.5, weight: .medium)
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: textFont,
                .foregroundColor: fgColor,
            ])
        }
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            switch style {
            case .accent:
                let fillAlpha: CGFloat = isDark
                    ? (displayOptions.increaseContrast ? (isHovered ? 0.38 : 0.30) : (isHovered ? 0.28 : 0.20))
                    : (displayOptions.increaseContrast ? (isHovered ? 0.24 : 0.18) : (isHovered ? 0.20 : 0.14))
                let borderAlpha: CGFloat = displayOptions.increaseContrast ? 0.85 : (isDark ? 0.55 : 0.35)
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(fillAlpha).cgColor
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(borderAlpha).cgColor
                layer?.borderWidth = displayOptions.increaseContrast ? 1.25 : 0.75
            case .neutral:
                let fillAlpha: CGFloat = displayOptions.increaseContrast
                    ? (isHovered ? 0.16 : 0.10)
                    : (isHovered ? 0.11 : 0.06)
                let borderAlpha: CGFloat = displayOptions.increaseContrast ? 0.45 : 0.14
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(fillAlpha).cgColor
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(borderAlpha).cgColor
                layer?.borderWidth = displayOptions.increaseContrast ? 1.25 : 0.75
            }
        }
    }
}
