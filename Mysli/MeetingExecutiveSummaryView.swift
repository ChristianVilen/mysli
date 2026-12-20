import AppKit

/// Collapsible Executive Summary card shown at the top of the meeting detail pane.
/// Defaults to collapsed with a 1–2 line plain-text preview; expands to show the full formatted summary.
@MainActor
final class MeetingExecutiveSummaryView: NSView {
    private static let horizontalInset: CGFloat = 14
    private static let topInset: CGFloat = 10
    private static let bottomInset: CGFloat = 11
    private static let headerHeight: CGFloat = 18
    private static let contentGap: CGFloat = 6
    private static let chevronWidth: CGFloat = 12
    private static let chevronGap: CGFloat = 6
    private static let cornerRadius: CGFloat = 10

    private(set) var executiveSummary: SummaryPage.ExecutiveSummary?
    private(set) var isExpanded = false
    /// Fires after the user toggles the expanded state so the parent can relayout the document.
    var onToggle: (() -> Void)?

    var expandedTextView: NSTextView { bodyTextView }
    var previewString: String { previewLabel.stringValue }
    var headerButton: NSButton { toggleButton }

    private let headerHover = NSView()
    private let toggleButton = NSButton()
    private let chevronView = NSImageView()
    private let headerLabel = NSTextField(labelWithString: "Executive Summary")
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let bodyTextView = NSTextView()
    private var tracking: NSTrackingArea?
    private var trackedRect: NSRect = .zero
    private var isHovered = false
    private var displayOptions = SettingsDisplayOptions.current
    var trackedHoverRect: NSRect { trackedRect }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5

        headerHover.wantsLayer = true

        toggleButton.title = ""
        toggleButton.isBordered = false
        toggleButton.isTransparent = true
        toggleButton.focusRingType = .default
        toggleButton.target = self
        toggleButton.action = #selector(headerClicked)
        toggleButton.setAccessibilityRole(.disclosureTriangle)
        toggleButton.setAccessibilityLabel("Executive Summary")
        toggleButton.setAccessibilityHelp("Expand or collapse the executive summary")

        chevronView.imageScaling = .scaleNone
        chevronView.setAccessibilityElement(false)

        headerLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        headerLabel.textColor = .secondaryLabelColor
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.setAccessibilityElement(false)

        previewLabel.font = .systemFont(ofSize: 13)
        previewLabel.textColor = .secondaryLabelColor
        previewLabel.maximumNumberOfLines = 2
        previewLabel.lineBreakMode = .byWordWrapping
        previewLabel.cell?.truncatesLastVisibleLine = true
        previewLabel.isSelectable = false
        previewLabel.setAccessibilityLabel("Executive summary preview")

        bodyTextView.configureStaticRichText(accessibilityLabel: "Executive Summary")

        for child in [headerHover, chevronView, headerLabel, previewLabel, bodyTextView, toggleButton] {
            addSubview(child)
        }
        updatePresentation()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(_ summary: SummaryPage.ExecutiveSummary?, expanded: Bool) {
        executiveSummary = summary
        isExpanded = expanded
        if let summary {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 2.5
            style.lineBreakMode = .byWordWrapping
            previewLabel.attributedStringValue = NSAttributedString(string: summary.previewText, attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style,
            ])
            bodyTextView.textStorage?.setAttributedString(MeetingDocumentRenderer.executiveSummary(summary))
        } else {
            previewLabel.stringValue = ""
            bodyTextView.string = ""
        }
        updatePresentation()
        needsLayout = true
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        updatePresentation()
        needsLayout = true
    }

    func toggle() {
        setExpanded(!isExpanded)
        onToggle?()
    }

    func fittingHeight(forWidth width: CGFloat) -> CGFloat {
        let innerWidth = max(1, width - 2 * Self.horizontalInset)
        let contentHeight: CGFloat
        if isExpanded {
            contentHeight = bodyTextView.measuredHeight(forWidth: innerWidth)
        } else {
            contentHeight = previewHeight(forWidth: innerWidth)
        }
        let bodyPart = contentHeight > 0 ? Self.contentGap + contentHeight : 0
        return Self.topInset + Self.headerHeight + bodyPart + Self.bottomInset
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let innerWidth = max(1, width - 2 * Self.horizontalInset)
        let headerY = Self.topInset
        chevronView.frame = NSRect(x: Self.horizontalInset, y: headerY + (Self.headerHeight - 12) / 2,
                                   width: Self.chevronWidth, height: 12)
        let labelX = Self.horizontalInset + Self.chevronWidth + Self.chevronGap
        headerLabel.frame = NSRect(x: labelX, y: headerY + 1, width: max(0, width - labelX - Self.horizontalInset),
                                   height: Self.headerHeight - 2)
        let contentY = headerY + Self.headerHeight + Self.contentGap
        if isExpanded {
            let textHeight = bodyTextView.measuredHeight(forWidth: innerWidth)
            bodyTextView.frame = NSRect(x: Self.horizontalInset, y: contentY, width: innerWidth, height: textHeight)
            previewLabel.frame = .zero
            // When expanded, only the header toggles so users can select and copy the summary text below.
            let headerHitHeight = headerY + Self.headerHeight + Self.contentGap / 2
            toggleButton.frame = NSRect(x: 0, y: 0, width: width, height: headerHitHeight)
            headerHover.frame = NSRect(x: 0, y: 0, width: width, height: headerHitHeight)
        } else {
            let previewH = previewHeight(forWidth: innerWidth)
            previewLabel.frame = NSRect(x: Self.horizontalInset, y: contentY, width: innerWidth, height: previewH)
            bodyTextView.frame = .zero
            // When collapsed, clicking anywhere on the card expands it.
            toggleButton.frame = bounds
            headerHover.frame = bounds
        }
        refreshTrackingAreaIfNeeded()
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(displayOptions.increaseContrast ? 0.07 : 0.045).cgColor
            layer?.borderWidth = displayOptions.increaseContrast ? 1.0 : 0.5
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(displayOptions.increaseContrast ? 0.35 : 0.10).cgColor
            headerHover.layer?.backgroundColor = isHovered
                ? NSColor.labelColor.withAlphaComponent(0.06).cgColor
                : NSColor.clear.cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackedRect = .zero
        refreshTrackingAreaIfNeeded()
    }

    private func refreshTrackingAreaIfNeeded() {
        let target = toggleButton.frame
        guard trackedRect != target else { return }
        trackedRect = target
        if let tracking { removeTrackingArea(tracking) }
        guard !target.isEmpty else {
            tracking = nil
            if isHovered {
                isHovered = false
                needsDisplay = true
            }
            return
        }
        let area = NSTrackingArea(rect: target, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let hovered = target.contains(point)
            if isHovered != hovered {
                isHovered = hovered
                needsDisplay = true
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    @objc private func headerClicked() {
        toggle()
    }

    private func updatePresentation() {
        let symbolName = isExpanded ? "chevron.down" : "chevron.right"
        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
        chevronView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        previewLabel.isHidden = isExpanded || previewLabel.stringValue.isEmpty
        bodyTextView.isHidden = !isExpanded
        toggleButton.setAccessibilityExpanded(isExpanded)
    }

    private func previewHeight(forWidth width: CGFloat) -> CGFloat {
        guard !previewLabel.stringValue.isEmpty else { return 0 }
        let size = previewLabel.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude))
        return ceil(size.height)
    }
}
