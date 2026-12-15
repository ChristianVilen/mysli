import Cocoa

/// Layout metrics shared by `LauncherPanel` and its row/surface subviews (Direction B:
/// detached floating search capsule + morphing Liquid Glass drawer).
enum LauncherMetrics {
    static let width: CGFloat = 660
    static let capsuleHeight: CGFloat = 54
    static let capsuleCornerRadius: CGFloat = 26
    static let drawerCornerRadius: CGFloat = 18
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

// MARK: - Async App Icon Cache

/// Bounded, off-main-thread icon cache for application bundles so `LauncherPanel` never calls
/// `NSWorkspace.shared.icon(forFile:)` synchronously on the main actor while rendering rows.
@MainActor
final class LauncherIconCache {
    typealias IconLoader = @Sendable (String) async -> NSImage?

    private let cache = NSCache<NSString, NSImage>()
    private let loader: IconLoader
    private var inFlight: Set<String> = []
    private var tasks: [String: Task<Void, Never>] = [:]
    var onIconReady: ((String) -> Void)?

    init(countLimit: Int = 256, loader: @escaping IconLoader = { await LauncherIconCache.loadOffMainThread($0) }) {
        self.loader = loader
        cache.countLimit = countLimit
    }

    isolated deinit {
        cancelAll()
    }

    func icon(forPath path: String) -> NSImage? {
        if let cached = cache.object(forKey: path as NSString) {
            return cached
        }
        guard !inFlight.contains(path) else { return nil }
        inFlight.insert(path)
        let loader = self.loader
        tasks[path] = Task { [weak self] in
            let loaded = await loader(path)
            guard !Task.isCancelled else { return }
            self?.finishLoad(path: path, image: loaded)
        }
        return nil
    }

    func prewarm(paths: [String]) {
        for path in paths.prefix(24) {
            _ = icon(forPath: path)
        }
    }

    func cancelAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        inFlight.removeAll()
    }

    private func finishLoad(path: String, image: NSImage?) {
        inFlight.remove(path)
        tasks.removeValue(forKey: path)
        guard let image else { return }
        cache.setObject(image, forKey: path as NSString)
        onIconReady?(path)
    }

    @concurrent
    nonisolated static func loadOffMainThread(_ path: String) async -> NSImage? {
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: LauncherMetrics.iconSize, height: LauncherMetrics.iconSize)
        return icon
    }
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
            layer?.borderWidth = highContrast ? 1.5 : 0.5
            layer?.borderColor = (highContrast ? NSColor.labelColor : NSColor.labelColor.withAlphaComponent(0.14)).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions()
    }
}

// MARK: - Inline Calculator Answer Pill

/// Right-aligned inline answer pill (`= 558 ↵`) rendered inside the Direction B search capsule.
final class LauncherCalcPillButton: NSView {
    private let valueLabel = NSTextField(labelWithString: "")
    private let returnCap = LauncherKeycapView(text: "↵")
    private var isEmphasized = false
    var onPress: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14

        valueLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        valueLabel.lineBreakMode = .byTruncatingMiddle
        valueLabel.maximumNumberOfLines = 1
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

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

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    func configure(result: LauncherCalculationResult?, selected: Bool) {
        guard let result else {
            isHidden = true
            isEmphasized = false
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

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isEmphasized {
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                layer?.borderWidth = 0
                valueLabel.textColor = .white
                returnCap.setEmphasized(true)
            } else {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor
                valueLabel.textColor = .labelColor
                returnCap.setEmphasized(false)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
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

// MARK: - Sliding Selection Highlight & Table Views

final class LauncherSelectionHighlightView: NSView {
    private static let slidePositionKey = "launcher.selection.position"
    private static let slideBoundsKey = "launcher.selection.bounds"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.selectedContentBackgroundColor.cgColor
        }
        layer?.cornerRadius = LauncherMetrics.selectionRadius
    }

    func move(toRowRect rowRect: NSRect, animated: Bool, reduceMotion: Bool) {
        let target = rowRect.insetBy(dx: LauncherMetrics.selectionInset, dy: LauncherMetrics.selectionVerticalInset)
        let shouldAnimate = animated && !reduceMotion && !isHidden && frame != .zero && frame != target
        guard shouldAnimate, let layer else {
            cancelSlideAnimation()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frame = target
            isHidden = false
            CATransaction.commit()
            return
        }

        let fromPosition = layer.presentation()?.position ?? layer.position
        let fromBounds = layer.presentation()?.bounds ?? layer.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = target
        isHidden = false
        CATransaction.commit()

        layer.add(
            Self.makeSpring("position", from: NSValue(point: fromPosition), to: NSValue(point: layer.position)),
            forKey: Self.slidePositionKey
        )
        if fromBounds.size != layer.bounds.size {
            layer.add(
                Self.makeSpring("bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: layer.bounds)),
                forKey: Self.slideBoundsKey
            )
        }
    }

    private static func makeSpring(_ keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let spring = CASpringAnimation(
            perceptualDuration: LauncherMetrics.selectionSpringDuration,
            bounce: LauncherMetrics.selectionSpringBounce
        )
        spring.keyPath = keyPath
        spring.fromValue = from
        spring.toValue = to
        spring.duration = spring.settlingDuration
        return spring
    }

    func hide() {
        cancelSlideAnimation()
        isHidden = true
    }

    func cancelSlideAnimation() {
        layer?.removeAnimation(forKey: Self.slidePositionKey)
        layer?.removeAnimation(forKey: Self.slideBoundsKey)
    }
}

final class LauncherTableRowView: NSTableRowView {
    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        isSelected ? .emphasized : .normal
    }
}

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
    private let hintsStack = NSStackView()
    private let secondaryKeycap = LauncherKeycapView(text: "⌘↵")
    private let actionsKeycap = LauncherKeycapView(text: "⌘K")
    private let returnKeycap = LauncherKeycapView(text: "↵")

    private var currentTitle = ""
    private var currentRanges: [NSRange] = []
    private var currentCategory: LauncherItemCategory = .app
    private var currentHasSecondaryAction = false
    private var currentIsSymbolBadge = false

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

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        hintsStack.orientation = .horizontal
        hintsStack.alignment = .centerY
        hintsStack.spacing = 4
        hintsStack.setViews([secondaryKeycap, actionsKeycap, returnKeycap], in: .trailing)
        hintsStack.setContentHuggingPriority(.required, for: .horizontal)
        hintsStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        hintsStack.isHidden = true

        textField = titleLabel
        imageView = iconView

        let rowStack = NSStackView(views: [iconContainer, textStack, hintsStack])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 10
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
        setAccessibilityLabel(spoken)
        titleLabel.cell?.setAccessibilityValue(spoken)
        applyColors()
    }

    private func applyColors() {
        let highlighted = backgroundStyle == .emphasized
        hintsStack.isHidden = !highlighted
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
        case .submode: .systemTeal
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

// MARK: - In-Panel Command+K Action Menu Overlay

/// In-panel action list overlay toggled by `Command+K`. Navigable with arrow keys, Return, Escape,
/// click, and VoiceOver.
@MainActor
final class LauncherActionMenuOverlay: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("LauncherActionMenuCell")
    private static let rowIdentifier = NSUserInterfaceItemIdentifier("LauncherActionMenuRow")

    private let surface: LauncherGlassSurface
    private let headerLabel = NSTextField(labelWithString: "ACTIONS")
    private let escCap = LauncherKeycapView(text: "⎋")
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private var heightConstraint: NSLayoutConstraint!

    private var items: [LauncherActionMenuItem] = []
    private var selectedIndex = 0
    var onSelectIndex: ((Int) -> Void)?
    var onExecuteIndex: ((Int) -> Void)?

    var desiredHeight: CGFloat {
        min(CGFloat(items.count) * LauncherMetrics.actionMenuRowHeight + 44, LauncherMetrics.actionMenuMaxHeight)
    }

    init(
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.surface = LauncherGlassSurface(
            cornerRadius: 12,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast
        )
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true

        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)

        headerLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        headerLabel.textColor = .secondaryLabelColor
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [headerLabel, spacer, escCap])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ActionColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = LauncherMetrics.actionMenuRowHeight
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = false
        tableView.refusesFirstResponder = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        for child in [header, divider, scrollView] {
            surface.content.addSubview(child)
        }

        heightConstraint = heightAnchor.constraint(equalToConstant: 120)

        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: LauncherMetrics.actionMenuWidth),
            heightConstraint,

            header.leadingAnchor.constraint(equalTo: surface.content.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: surface.content.trailingAnchor, constant: -10),
            header.topAnchor.constraint(equalTo: surface.content.topAnchor, constant: 8),

            divider.leadingAnchor.constraint(equalTo: surface.content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: surface.content.trailingAnchor),
            divider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            divider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.leadingAnchor.constraint(equalTo: surface.content.leadingAnchor, constant: 6),
            scrollView.trailingAnchor.constraint(equalTo: surface.content.trailingAnchor, constant: -6),
            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: surface.content.bottomAnchor, constant: -6),
        ])

        setAccessibilityElement(false)
        tableView.setAccessibilityRole(.menu)
        tableView.setAccessibilityLabel("Launcher actions menu")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(items: [LauncherActionMenuItem], selectedIndex: Int, visible: Bool) {
        self.items = items
        self.selectedIndex = selectedIndex
        let wasHidden = isHidden
        isHidden = !visible || items.isEmpty
        guard !isHidden else { return }

        heightConstraint.constant = desiredHeight
        tableView.reloadData()
        syncSelection(selectedIndex)
        if wasHidden, items.indices.contains(selectedIndex) {
            NSAccessibility.post(
                element: tableView,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: "Actions menu opened, \(items[selectedIndex].title)",
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    }

    func syncSelection(_ index: Int) {
        selectedIndex = index
        guard items.indices.contains(index) else { return }
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        tableView.scrollRowToVisible(index)
    }

    func applyDisplayOptions() {
        surface.applyDisplayOptions()
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard items.indices.contains(row) else { return }
        onSelectIndex?(row)
        onExecuteIndex?(row)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if let reused = tableView.makeView(withIdentifier: Self.rowIdentifier, owner: self) as? ActionMenuRowView {
            return reused
        }
        let view = ActionMenuRowView()
        view.identifier = Self.rowIdentifier
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? ActionMenuCellView)
            ?? ActionMenuCellView(identifier: Self.cellIdentifier)
        cell.configure(items[row])
        return cell
    }
}

private final class ActionMenuRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        isSelected ? .emphasized : .normal
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        let rect = bounds.insetBy(dx: 2, dy: 1)
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
    }
}

private final class ActionMenuCellView: NSTableCellView {
    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let shortcutCap = LauncherKeycapView(text: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        icon.imageScaling = .scaleProportionallyDown
        titleLabel.font = .systemFont(ofSize: 12.5)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        textField = titleLabel
        imageView = icon

        let stack = NSStackView(views: [icon, titleLabel, shortcutCap])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    func configure(_ action: LauncherActionMenuItem) {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        icon.image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        titleLabel.stringValue = action.title
        if let hint = action.shortcutHint {
            shortcutCap.setText(hint)
            shortcutCap.isHidden = false
        } else {
            shortcutCap.isHidden = true
        }
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(action.title)
        applyColors()
    }

    private func applyColors() {
        let highlighted = backgroundStyle == .emphasized
        titleLabel.textColor = highlighted ? .alternateSelectedControlTextColor : .labelColor
        icon.contentTintColor = highlighted ? .alternateSelectedControlTextColor : .secondaryLabelColor
        shortcutCap.setEmphasized(highlighted)
    }
}
