import AppKit

/// Custom titlebar-height top bar for the unified workspace window.
/// Keeps zero tracking areas on the bar itself so only interactive controls show hover feedback,
/// and pins the section control to the bar center so it never shifts when the sidebar toggle hides.
@MainActor
final class WorkspaceTopBar: NSView {
    static let height: CGFloat = 48
    static let windowedLeadingInset: CGFloat = 78
    static let fullScreenLeadingInset: CGFloat = 14

    let toggleSidebarButton = WorkspaceTopBarIconButton(
        symbolName: "sidebar.left",
        label: "Toggle Sidebar",
        toolTip: "Toggle Sidebar"
    )
    let tabControl = NSSegmentedControl()

    private let bottomSeparator = WorkspaceTopBarSeparator()
    private var sidebarLeadingConstraint: NSLayoutConstraint!
    private var separatorHeightConstraint: NSLayoutConstraint!
    private var displayOptions = SettingsDisplayOptions.current

    init(tabs: [(title: String, symbolName: String)],
         onSelectTab: AnyObject,
         selectAction: Selector,
         onToggleSidebar: AnyObject,
         toggleSidebarAction: Selector) {
        super.init(frame: .zero)

        toggleSidebarButton.target = onToggleSidebar
        toggleSidebarButton.action = toggleSidebarAction

        tabControl.segmentCount = tabs.count
        tabControl.trackingMode = .selectOne
        tabControl.segmentStyle = .automatic
        tabControl.controlSize = .regular
        tabControl.target = onSelectTab
        tabControl.action = selectAction
        tabControl.setAccessibilityLabel("Workspace sections")
        for (index, tab) in tabs.enumerated() {
            tabControl.setLabel(tab.title, forSegment: index)
            if let image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title) {
                tabControl.setImage(image, forSegment: index)
                tabControl.setImageScaling(.scaleProportionallyDown, forSegment: index)
            }
        }
        tabControl.selectedSegment = 0
        tabControl.setContentHuggingPriority(.required, for: .horizontal)
        tabControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        for child in [toggleSidebarButton, tabControl, bottomSeparator] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }

        sidebarLeadingConstraint = toggleSidebarButton.leadingAnchor.constraint(
            equalTo: leadingAnchor,
            constant: Self.windowedLeadingInset
        )
        separatorHeightConstraint = bottomSeparator.heightAnchor.constraint(equalToConstant: 0.5)

        let clearSidebar = tabControl.leadingAnchor.constraint(
            greaterThanOrEqualTo: toggleSidebarButton.trailingAnchor,
            constant: 10
        )
        clearSidebar.priority = .defaultHigh
        let trailingLimit = tabControl.trailingAnchor.constraint(
            lessThanOrEqualTo: trailingAnchor,
            constant: -14
        )
        trailingLimit.priority = .defaultHigh

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),

            sidebarLeadingConstraint,
            toggleSidebarButton.centerYAnchor.constraint(equalTo: centerYAnchor),

            tabControl.centerXAnchor.constraint(equalTo: centerXAnchor),
            tabControl.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearSidebar,
            trailingLimit,

            bottomSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: bottomAnchor),
            separatorHeightConstraint
        ])

        applyDisplayOptions(displayOptions)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
            return
        }
        window?.performDrag(with: event)
    }

    func setSidebarToggleVisible(_ visible: Bool) {
        toggleSidebarButton.isHidden = !visible
        toggleSidebarButton.isEnabled = visible
        if !visible {
            toggleSidebarButton.clearHover()
        }
    }

    func setFullScreen(_ isFullScreen: Bool) {
        sidebarLeadingConstraint.constant = isFullScreen ? Self.fullScreenLeadingInset : Self.windowedLeadingInset
    }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        toggleSidebarButton.applyDisplayOptions(options)
        separatorHeightConstraint.constant = options.increaseContrast ? 1.0 : 0.5
        bottomSeparator.applyDisplayOptions(options)
    }
}

@MainActor
final class WorkspaceTopBarIconButton: NSButton {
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
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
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
                let alpha: CGFloat = displayOptions.increaseContrast ? 0.14 : 0.08
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor
            } else {
                layer?.backgroundColor = nil
            }
            if displayOptions.increaseContrast {
                layer?.borderWidth = 1.0
                layer?.borderColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.50 : 0.25).cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }
}

@MainActor
private final class WorkspaceTopBarSeparator: NSView {
    override var wantsUpdateLayer: Bool { true }

    private var displayOptions = SettingsDisplayOptions.current

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        displayOptions = options
        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = displayOptions.increaseContrast
                ? NSColor.separatorColor
                : NSColor.separatorColor.withAlphaComponent(0.6)
            layer?.backgroundColor = color.cgColor
        }
    }
}
