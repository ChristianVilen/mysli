import Cocoa

/// Pure AppKit Emoji & Symbols browser rendered inside `LauncherPanel`'s morphing drawer.
///
/// Displays a single-row category filter bar, a 10-column `NSCollectionView` grid with sticky-free
/// uppercase section headers (including Top 10 Frequent & Recent), and a compact status strip
/// showing the selected glyph's name, Unicode codepoints, and contextual action keycaps.
@MainActor
final class LauncherEmojiGridView: NSView, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
    private static let tileItemID = NSUserInterfaceItemIdentifier("LauncherEmojiTileItem")
    private static let sectionHeaderID = NSUserInterfaceItemIdentifier("LauncherEmojiSectionHeader")
    private static let gridHorizontalInset: CGFloat = 12
    private static let gridSpacing: CGFloat = 4
    private static let tileHeight: CGFloat = 46
    private static let sectionHeaderHeight: CGFloat = 24
    private static let categoryBarHeight: CGFloat = 36
    private static let statusStripHeight: CGFloat = 32

    private let increaseContrast: () -> Bool
    private let categoryStack = NSStackView()
    private var categoryPills: [LauncherEmojiCategory: EmojiCategoryPillView] = [:]
    private let topDivider = NSView()
    private let flowLayout = NSCollectionViewFlowLayout()
    private let collectionView = NonActivatingCollectionView()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "No matching emoji or symbols")
    private let bottomDivider = NSView()

    private let selectedGlyphLabel = NSTextField(labelWithString: "")
    private let selectedNameLabel = NSTextField(labelWithString: "")
    private let selectedDetailLabel = NSTextField(labelWithString: "")
    private let primaryKeycap = LauncherKeycapView(text: "↵")
    private let primaryHintLabel = NSTextField(labelWithString: "Insert")
    private let secondaryGroup = NSStackView()
    private let secondaryKeycap = LauncherKeycapView(text: "⌘↵")
    private let secondaryHintLabel = NSTextField(labelWithString: "Copy")
    private let actionsKeycap = LauncherKeycapView(text: "⌘K")
    private let actionsHintLabel = NSTextField(labelWithString: "Actions")
    private let accessibilityNoteLabel = NSTextField(labelWithString: "Accessibility off")

    private var sections: [LauncherEmojiSection] = []
    private var selectedCategory: LauncherEmojiCategory = .all
    private var selectedIndexPath: IndexPath?
    private var skinTone: LauncherEmojiSkinTone = .default
    private var canInsertDirectly = true
    private var lastLayoutWidth: CGFloat = 0

    var onSelectCategory: ((LauncherEmojiCategory) -> Void)?
    var onActivateIndexPath: ((IndexPath) -> Void)?

    init(
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.increaseContrast = increaseContrast
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        buildCategoryBar()
        buildCollectionView()
        buildStatusStrip()
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Public Updates

    func update(
        sections: [LauncherEmojiSection],
        selectedCategory: LauncherEmojiCategory,
        selectedIndexPath: IndexPath?,
        skinTone: LauncherEmojiSkinTone,
        canInsertDirectly: Bool
    ) {
        self.sections = sections
        self.selectedCategory = selectedCategory
        self.selectedIndexPath = selectedIndexPath
        self.skinTone = skinTone
        self.canInsertDirectly = canInsertDirectly

        for (category, pill) in categoryPills {
            pill.setSelected(category == selectedCategory)
        }

        emptyLabel.isHidden = !sections.isEmpty
        updateGridItemSizeIfNeeded()
        collectionView.reloadData()

        if let selectedIndexPath {
            scrollTileIntoView(selectedIndexPath)
        } else {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        updateStatusStrip(entry: entry(at: selectedIndexPath))
    }

    func syncSelection(
        _ newIndexPath: IndexPath?,
        selectedEntry: LauncherEmojiEntry?,
        skinTone: LauncherEmojiSkinTone,
        canInsertDirectly: Bool
    ) {
        let oldIndexPath = selectedIndexPath
        self.selectedIndexPath = newIndexPath
        self.skinTone = skinTone
        self.canInsertDirectly = canInsertDirectly

        if let oldIndexPath, oldIndexPath != newIndexPath,
           let oldItem = collectionView.item(at: oldIndexPath) as? LauncherEmojiTileItem {
            oldItem.setTileSelected(false)
        }
        if let newIndexPath {
            if let newItem = collectionView.item(at: newIndexPath) as? LauncherEmojiTileItem {
                newItem.setTileSelected(true)
            }
            scrollTileIntoView(newIndexPath)
        }
        updateStatusStrip(entry: selectedEntry)
    }

    func applyDisplayOptions() {
        applyColors()
        for pill in categoryPills.values {
            pill.applyColors()
        }
        for item in collectionView.visibleItems() {
            (item as? LauncherEmojiTileItem)?.applyColors()
        }
    }

    override func layout() {
        super.layout()
        updateGridItemSizeIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions()
    }

    // MARK: - NSCollectionViewDataSource

    func numberOfSections(in collectionView: NSCollectionView) -> Int {
        sections.count
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        sections.indices.contains(section) ? sections[section].entries.count : 0
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.tileItemID, for: indexPath)
        guard let tile = item as? LauncherEmojiTileItem,
              let entry = entry(at: indexPath) else {
            return item
        }
        tile.configure(
            entry: entry,
            skinTone: skinTone,
            selected: indexPath == selectedIndexPath,
            increaseContrast: increaseContrast,
            onActivate: { [weak self] in self?.onActivateIndexPath?(indexPath) }
        )
        return tile
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
        at indexPath: IndexPath
    ) -> NSView {
        guard kind == NSCollectionView.elementKindSectionHeader else { return NSView() }
        let header = collectionView.makeSupplementaryView(
            ofKind: kind,
            withIdentifier: Self.sectionHeaderID,
            for: indexPath
        )
        if let headerView = header as? LauncherEmojiSectionHeaderView,
           sections.indices.contains(indexPath.section) {
            headerView.configure(section: sections[indexPath.section])
        }
        return header
    }

    // MARK: - NSCollectionViewDelegateFlowLayout

    func collectionView(
        _ collectionView: NSCollectionView,
        layout collectionViewLayout: NSCollectionViewLayout,
        referenceSizeForHeaderInSection section: Int
    ) -> NSSize {
        let width = max(scrollView.contentSize.width, 560)
        return NSSize(width: width, height: Self.sectionHeaderHeight)
    }

    // MARK: - Layout & Helpers

    private func entry(at indexPath: IndexPath?) -> LauncherEmojiEntry? {
        guard let indexPath,
              sections.indices.contains(indexPath.section),
              sections[indexPath.section].entries.indices.contains(indexPath.item) else {
            return nil
        }
        return sections[indexPath.section].entries[indexPath.item]
    }

    private func updateGridItemSizeIfNeeded() {
        let availableWidth = scrollView.contentSize.width
        let effectiveWidth = availableWidth > 100
            ? availableWidth
            : (LauncherMetrics.width - Self.gridHorizontalInset * 2)
        guard abs(effectiveWidth - lastLayoutWidth) > 0.5 else { return }
        lastLayoutWidth = effectiveWidth

        let cols = CGFloat(LauncherController.emojiGridColumns)
        let totalSpacing = (cols - 1) * Self.gridSpacing
        let tileWidth = max(44, floor((effectiveWidth - totalSpacing) / cols))
        flowLayout.itemSize = NSSize(width: tileWidth, height: Self.tileHeight)
        flowLayout.invalidateLayout()
    }

    private func scrollTileIntoView(_ indexPath: IndexPath) {
        if indexPath.section == 0 && indexPath.item < LauncherController.emojiGridColumns {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            return
        }
        guard let attrs = collectionView.layoutAttributesForItem(at: indexPath) else { return }
        collectionView.scrollToVisible(attrs.frame.insetBy(dx: 0, dy: -8))
    }

    private func updateStatusStrip(entry: LauncherEmojiEntry?) {
        if let entry {
            let glyph = entry.glyph(for: skinTone)
            selectedGlyphLabel.isHidden = false
            selectedGlyphLabel.stringValue = glyph
            selectedGlyphLabel.font = entry.isSymbol
                ? .systemFont(ofSize: 15, weight: .medium)
                : .systemFont(ofSize: 16)
            selectedNameLabel.stringValue = entry.name
            selectedDetailLabel.stringValue = entry.unicodeDescription(for: skinTone)
            selectedDetailLabel.isHidden = false
        } else {
            selectedGlyphLabel.isHidden = true
            selectedNameLabel.stringValue = ""
            selectedDetailLabel.stringValue = "Type to search emoji & symbols"
            selectedDetailLabel.isHidden = false
        }

        primaryHintLabel.stringValue = canInsertDirectly ? "Insert" : "Copy"
        secondaryGroup.isHidden = !canInsertDirectly
        accessibilityNoteLabel.isHidden = canInsertDirectly
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dividerColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            topDivider.layer?.backgroundColor = dividerColor
            bottomDivider.layer?.backgroundColor = dividerColor
        }
    }

    // MARK: - Subview Construction

    private func buildCategoryBar() {
        categoryStack.orientation = .horizontal
        categoryStack.alignment = .centerY
        categoryStack.spacing = 4
        categoryStack.translatesAutoresizingMaskIntoConstraints = false

        for category in LauncherEmojiCategory.allCases {
            let pill = EmojiCategoryPillView(category: category, increaseContrast: increaseContrast)
            pill.onPress = { [weak self] in self?.onSelectCategory?(category) }
            categoryPills[category] = pill
            categoryStack.addArrangedSubview(pill)
        }

        topDivider.wantsLayer = true
        topDivider.translatesAutoresizingMaskIntoConstraints = false

        addSubview(categoryStack)
        addSubview(topDivider)

        NSLayoutConstraint.activate([
            categoryStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            categoryStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            categoryStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            categoryStack.heightAnchor.constraint(equalToConstant: Self.categoryBarHeight - 8),

            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            topDivider.topAnchor.constraint(equalTo: topAnchor, constant: Self.categoryBarHeight),
            topDivider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    private func buildCollectionView() {
        flowLayout.scrollDirection = .vertical
        flowLayout.minimumInteritemSpacing = Self.gridSpacing
        flowLayout.minimumLineSpacing = Self.gridSpacing
        flowLayout.sectionInset = NSEdgeInsets(top: 2, left: 0, bottom: 8, right: 0)
        flowLayout.itemSize = NSSize(width: 58, height: Self.tileHeight)

        collectionView.collectionViewLayout = flowLayout
        collectionView.isSelectable = false
        collectionView.allowsMultipleSelection = false
        collectionView.backgroundColors = [.clear]
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(LauncherEmojiTileItem.self, forItemWithIdentifier: Self.tileItemID)
        collectionView.register(
            LauncherEmojiSectionHeaderView.self,
            forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
            withIdentifier: Self.sectionHeaderID
        )
        collectionView.setAccessibilityLabel("Emoji and symbols grid")

        scrollView.documentView = collectionView
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(scrollView)
        addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.gridHorizontalInset),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.gridHorizontalInset),
            scrollView.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -(Self.statusStripHeight + 1)),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
        ])
    }

    private func buildStatusStrip() {
        bottomDivider.wantsLayer = true
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false

        selectedGlyphLabel.font = .systemFont(ofSize: 16)
        selectedGlyphLabel.setContentHuggingPriority(.required, for: .horizontal)
        selectedGlyphLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        selectedNameLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        selectedNameLabel.textColor = .labelColor
        selectedNameLabel.lineBreakMode = .byTruncatingTail
        selectedNameLabel.maximumNumberOfLines = 1
        selectedNameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        selectedNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        selectedDetailLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        selectedDetailLabel.textColor = .secondaryLabelColor
        selectedDetailLabel.lineBreakMode = .byTruncatingTail
        selectedDetailLabel.maximumNumberOfLines = 1
        selectedDetailLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        selectedDetailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let leftStack = NSStackView(views: [selectedGlyphLabel, selectedNameLabel, selectedDetailLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 6
        leftStack.detachesHiddenViews = true
        leftStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        leftStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        for label in [primaryHintLabel, secondaryHintLabel, actionsHintLabel] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setAccessibilityElement(false)
        }

        accessibilityNoteLabel.font = .systemFont(ofSize: 10.5)
        accessibilityNoteLabel.textColor = .tertiaryLabelColor
        accessibilityNoteLabel.toolTip = "Enable Accessibility in Settings for direct insertion. Return copies to clipboard."
        accessibilityNoteLabel.setContentHuggingPriority(.required, for: .horizontal)
        accessibilityNoteLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        accessibilityNoteLabel.isHidden = true

        let primaryGroup = makeHintGroup(keycap: primaryKeycap, label: primaryHintLabel)
        secondaryGroup.orientation = .horizontal
        secondaryGroup.alignment = .centerY
        secondaryGroup.spacing = 4
        secondaryGroup.setViews([secondaryKeycap, secondaryHintLabel], in: .leading)
        let actionsGroup = makeHintGroup(keycap: actionsKeycap, label: actionsHintLabel)

        let rightStack = NSStackView(views: [accessibilityNoteLabel, primaryGroup, secondaryGroup, actionsGroup])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 10
        rightStack.detachesHiddenViews = true
        rightStack.setContentHuggingPriority(.required, for: .horizontal)
        rightStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(bottomDivider)
        addSubview(leftStack)
        addSubview(rightStack)

        NSLayoutConstraint.activate([
            bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.statusStripHeight),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),

            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10),
            leftStack.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -(Self.statusStripHeight / 2)),

            rightStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -(Self.statusStripHeight / 2)),
        ])
    }

    private func makeHintGroup(keycap: LauncherKeycapView, label: NSTextField) -> NSStackView {
        let stack = NSStackView(views: [keycap, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.setAccessibilityElement(false)
        return stack
    }
}

// MARK: - Non-Activating Collection View

private final class NonActivatingCollectionView: NSCollectionView {
    override var acceptsFirstResponder: Bool { false }
}

// MARK: - Section Header

private final class LauncherEmojiSectionHeaderView: NSView, NSCollectionViewElement {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView.contentTintColor = .controlAccentColor
        iconView.isHidden = true
        iconView.setAccessibilityElement(false)

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [iconView, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(section: LauncherEmojiSection) {
        iconView.isHidden = !section.isFrequent
        titleLabel.stringValue = section.title.uppercased()
    }
}

// MARK: - Emoji Tile Item

private final class LauncherEmojiTileItem: NSCollectionViewItem {
    private var tileView: EmojiTileView { view as! EmojiTileView }

    override func loadView() {
        view = EmojiTileView(frame: NSRect(x: 0, y: 0, width: 58, height: 46))
    }

    func configure(
        entry: LauncherEmojiEntry,
        skinTone: LauncherEmojiSkinTone,
        selected: Bool,
        increaseContrast: @escaping () -> Bool,
        onActivate: @escaping () -> Void
    ) {
        tileView.configure(
            entry: entry,
            skinTone: skinTone,
            selected: selected,
            increaseContrast: increaseContrast,
            onActivate: onActivate
        )
    }

    func setTileSelected(_ selected: Bool) {
        tileView.setTileSelected(selected)
    }

    func applyColors() {
        tileView.applyColors()
    }
}

private final class EmojiTileView: NSView {
    private let glyphLabel = NSTextField(labelWithString: "")
    private var increaseContrast: () -> Bool = { false }
    private var isTileSelected = false
    private var isSymbol = false
    private var isHovered = false
    private var isTrackingPress = false
    private var isPressedInside = false
    private var onActivate: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 9

        glyphLabel.alignment = .center
        glyphLabel.maximumNumberOfLines = 1
        glyphLabel.setAccessibilityElement(false)
        glyphLabel.cell?.setAccessibilityElement(false)
        glyphLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glyphLabel)

        NSLayoutConstraint.activate([
            glyphLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            glyphLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(
        entry: LauncherEmojiEntry,
        skinTone: LauncherEmojiSkinTone,
        selected: Bool,
        increaseContrast: @escaping () -> Bool,
        onActivate: @escaping () -> Void
    ) {
        self.increaseContrast = increaseContrast
        self.onActivate = onActivate
        self.isSymbol = entry.isSymbol
        self.isTileSelected = selected
        self.isHovered = false
        self.isTrackingPress = false
        self.isPressedInside = false

        glyphLabel.stringValue = entry.glyph(for: skinTone)
        glyphLabel.font = entry.isSymbol
            ? .systemFont(ofSize: 19, weight: .medium)
            : .systemFont(ofSize: 24)
        toolTip = entry.name
        setAccessibilityLabel("\(entry.name), \(entry.category.pillTitle)")
        setAccessibilityValue(selected ? "Selected" : nil)
        applyColors()
    }

    func setTileSelected(_ selected: Bool) {
        isTileSelected = selected
        setAccessibilityValue(selected ? "Selected" : nil)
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
            onActivate?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onActivate?()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func applyColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let highContrast = increaseContrast()

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isTileSelected {
                if highContrast {
                    layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                    layer?.borderWidth = 1.5
                    layer?.borderColor = NSColor.labelColor.cgColor
                    glyphLabel.textColor = .white
                } else {
                    layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.28 : 0.16).cgColor
                    layer?.borderWidth = 1.25
                    layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.78 : 0.65).cgColor
                    glyphLabel.textColor = .labelColor
                }
            } else {
                let alpha: CGFloat = isPressedInside ? 0.14 : (isHovered ? 0.08 : 0)
                layer?.backgroundColor = alpha > 0 ? NSColor.labelColor.withAlphaComponent(alpha).cgColor : nil
                layer?.borderWidth = 0
                layer?.borderColor = nil
                glyphLabel.textColor = .labelColor
            }
        }
    }
}

// MARK: - Category Filter Pill

@MainActor
private final class EmojiCategoryPillView: NSView {
    private let category: LauncherEmojiCategory
    private let increaseContrast: () -> Bool
    private let glyphLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private var isSelected = false
    private var isHovered = false
    private var isTrackingPress = false
    private var isPressedInside = false

    var onPress: (() -> Void)?

    init(category: LauncherEmojiCategory, increaseContrast: @escaping () -> Bool) {
        self.category = category
        self.increaseContrast = increaseContrast
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10

        glyphLabel.stringValue = category.pillGlyph
        glyphLabel.font = category == .symbols
            ? .systemFont(ofSize: 13, weight: .medium)
            : .systemFont(ofSize: 14)
        glyphLabel.isHidden = category.pillGlyph.isEmpty
        glyphLabel.setContentHuggingPriority(.required, for: .horizontal)
        glyphLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        glyphLabel.setAccessibilityElement(false)
        glyphLabel.cell?.setAccessibilityElement(false)

        titleLabel.stringValue = category.pillTitle
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.setAccessibilityElement(false)
        titleLabel.cell?.setAccessibilityElement(false)

        let stack = NSStackView(views: [glyphLabel, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        toolTip = category.sectionTitle
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(category.sectionTitle)
        setSelected(category == .all)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setSelected(_ selected: Bool) {
        isSelected = selected
        titleLabel.isHidden = !(category == .all || selected)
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
        titleLabel.font = .systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .medium)

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelected {
                if highContrast {
                    layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                    layer?.borderWidth = 1
                    layer?.borderColor = NSColor.labelColor.cgColor
                    titleLabel.textColor = .white
                    glyphLabel.textColor = .white
                } else {
                    layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.28 : 0.16).cgColor
                    layer?.borderWidth = 0.5
                    layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.58 : 0.36).cgColor
                    titleLabel.textColor = .labelColor
                    glyphLabel.textColor = .labelColor
                }
            } else {
                let alpha: CGFloat = isPressedInside ? 0.14 : (isHovered ? 0.08 : 0)
                layer?.backgroundColor = alpha > 0 ? NSColor.labelColor.withAlphaComponent(alpha).cgColor : nil
                layer?.borderWidth = 0
                layer?.borderColor = nil
                titleLabel.textColor = isHovered ? .labelColor : .secondaryLabelColor
                glyphLabel.textColor = isHovered ? .labelColor : .secondaryLabelColor
            }
        }
    }
}
