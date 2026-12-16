import Cocoa

struct LauncherFilePreviewModel: Equatable, Sendable {
    /// `@unchecked Sendable`: preview thumbnails and icons are immutable `NSImage` instances once produced.
    enum Visual: Equatable, @unchecked Sendable {
        case loading
        case thumbnail(NSImage)
        case icon(NSImage)
        case iCloudPlaceholder
    }

    let name: String
    let kindDescription: String
    let formattedSize: String?
    let formattedModifiedDate: String?
    let parentPath: String
    let isDirectory: Bool
    let isDataless: Bool
    let visual: Visual
}

/// Right-hand preview and metadata inspector for Phase 4's split Files drawer.
///
/// Standalone AppKit view with no dependency on `LauncherController` or `LauncherFileIndex`.
@MainActor
final class LauncherFilePreviewPane: NSView {
    static let standardHintText = "↵ Open · ⌘↵ Reveal · ⌘Y Quick Look · ⌘K"
    static let datalessHintText = "↵ Open · ⌘↵ Reveal · ⌘K"

    private let increaseContrast: () -> Bool
    private(set) var model: LauncherFilePreviewModel?

    private let leadingDivider = NSView()
    private let emptyGlyph = NSImageView()
    private let emptyContainer: NSStackView
    private let contentContainer = NSView()
    private let previewContainer = NSView()
    private let thumbnailImageView = NSImageView()
    private var thumbnailAspectConstraint: NSLayoutConstraint?
    private let iconImageView = NSImageView()
    private let loadingGlyph = NSImageView()
    private let iCloudGlyph = NSImageView()
    private let iCloudStack: NSStackView

    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let kindRow = MetadataRow(title: "Kind", maxLines: 1, lineBreakMode: .byTruncatingTail)
    private let sizeRow = MetadataRow(title: "Size", maxLines: 1, lineBreakMode: .byTruncatingTail, monospacedDigits: true)
    private let modifiedRow = MetadataRow(title: "Modified", maxLines: 1, lineBreakMode: .byTruncatingTail)
    private let whereRow = MetadataRow(title: "Where", maxLines: 2, lineBreakMode: .byTruncatingMiddle)
    private let hintDivider = NSView()
    private let hintLabel = NSTextField(labelWithString: "")

    init(
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.increaseContrast = increaseContrast

        let emptyLabel = Self.makeCenteredLabel("Select a file to preview", size: 12, color: .secondaryLabelColor)
        self.emptyContainer = Self.makeVerticalStack([emptyGlyph, emptyLabel], alignment: .centerX, spacing: 8)

        let iCloudTitle = Self.makeCenteredLabel("Stored in iCloud", size: 12, weight: .semibold, color: .labelColor)
        let iCloudCaption = Self.makeCenteredLabel("Not downloaded — preview skipped", size: 10.5, color: .secondaryLabelColor, maxLines: 2)
        for view in [iCloudTitle, iCloudCaption] { view.setAccessibilityElement(false) }
        self.iCloudStack = Self.makeVerticalStack([iCloudGlyph, iCloudTitle, iCloudCaption], alignment: .centerX, spacing: 4)

        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildHierarchy()
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("File preview")
        update(nil)
        applyDisplayOptions()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(_ model: LauncherFilePreviewModel?) {
        self.model = model
        guard let model else {
            emptyContainer.isHidden = false
            contentContainer.isHidden = true
            setAccessibilityValue("Select a file to preview")
            return
        }

        emptyContainer.isHidden = true
        contentContainer.isHidden = false

        nameLabel.stringValue = model.name
        nameLabel.toolTip = model.name
        nameLabel.setAccessibilityLabel("File name")
        nameLabel.setAccessibilityValue(model.name)

        kindRow.setValue(model.kindDescription)
        sizeRow.setValue(model.formattedSize)
        modifiedRow.setValue(model.formattedModifiedDate)
        whereRow.setValue(model.parentPath, toolTip: model.parentPath)
        applyVisual(model.visual, name: model.name, isDirectory: model.isDirectory)

        hintLabel.stringValue = model.isDataless ? Self.datalessHintText : Self.standardHintText
        hintLabel.setAccessibilityLabel(
            model.isDataless
                ? "Return to open, Command Return to reveal in Finder, Command K for actions"
                : "Return to open, Command Return to reveal in Finder, Command Y for Quick Look, Command K for actions"
        )
        setAccessibilityValue("\(model.name), \(model.kindDescription)")
    }

    func applyDisplayOptions() {
        let highContrast = increaseContrast()
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            leadingDivider.layer?.backgroundColor = (highContrast
                ? NSColor.labelColor.withAlphaComponent(0.45)
                : NSColor.separatorColor.withAlphaComponent(0.35)).cgColor
            hintDivider.layer?.backgroundColor = (highContrast
                ? NSColor.labelColor.withAlphaComponent(0.35)
                : NSColor.separatorColor.withAlphaComponent(0.28)).cgColor

            previewContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.06 : 0.04).cgColor
            previewContainer.layer?.borderWidth = highContrast ? 1.25 : 0.5
            previewContainer.layer?.borderColor = (highContrast
                ? NSColor.labelColor.withAlphaComponent(0.65)
                : NSColor.labelColor.withAlphaComponent(isDark ? 0.14 : 0.10)).cgColor

            thumbnailImageView.layer?.borderWidth = highContrast ? 1 : 0.5
            thumbnailImageView.layer?.borderColor = (highContrast
                ? NSColor.labelColor.withAlphaComponent(0.65)
                : NSColor.labelColor.withAlphaComponent(isDark ? 0.18 : 0.14)).cgColor

            let muted: NSColor = highContrast ? .secondaryLabelColor : .tertiaryLabelColor
            emptyGlyph.contentTintColor = muted
            loadingGlyph.contentTintColor = muted
            iCloudGlyph.contentTintColor = highContrast ? .labelColor : .secondaryLabelColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions()
    }

    // MARK: - Private

    private func applyVisual(_ visual: LauncherFilePreviewModel.Visual, name: String, isDirectory: Bool) {
        thumbnailImageView.isHidden = true
        iconImageView.isHidden = true
        loadingGlyph.isHidden = true
        iCloudStack.isHidden = true

        switch visual {
        case .loading:
            loadingGlyph.image = NSImage(systemSymbolName: isDirectory ? "folder" : "doc", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 30, weight: .regular))
            loadingGlyph.isHidden = false
            previewContainer.setAccessibilityLabel("Loading preview for \(name)")
        case .thumbnail(let image):
            thumbnailImageView.image = image
            updateThumbnailAspectRatio(for: image)
            thumbnailImageView.isHidden = false
            previewContainer.setAccessibilityLabel("Preview thumbnail of \(name)")
        case .icon(let image):
            iconImageView.image = image
            iconImageView.isHidden = false
            previewContainer.setAccessibilityLabel("Icon for \(name)")
        case .iCloudPlaceholder:
            iCloudStack.isHidden = false
            previewContainer.setAccessibilityLabel("Stored in iCloud. Not downloaded, preview skipped.")
        }
    }

    private func updateThumbnailAspectRatio(for image: NSImage) {
        thumbnailAspectConstraint?.isActive = false
        thumbnailAspectConstraint = nil
        guard image.size.width > 0, image.size.height > 0 else { return }
        let ratio = thumbnailImageView.widthAnchor.constraint(
            equalTo: thumbnailImageView.heightAnchor,
            multiplier: image.size.width / image.size.height
        )
        ratio.priority = NSLayoutConstraint.Priority(999)
        ratio.isActive = true
        thumbnailAspectConstraint = ratio
    }

    private func buildHierarchy() {
        leadingDivider.wantsLayer = true
        leadingDivider.translatesAutoresizingMaskIntoConstraints = false
        emptyGlyph.image = NSImage(systemSymbolName: "doc.text.magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 28, weight: .regular))
        emptyGlyph.setAccessibilityElement(false)
        iCloudGlyph.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 26, weight: .regular))
        iCloudGlyph.setAccessibilityElement(false)

        configurePreviewContainer()
        configureMetadataAndHints()
        for child in [leadingDivider, emptyContainer, contentContainer] { addSubview(child) }

        NSLayoutConstraint.activate([
            leadingDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            leadingDivider.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            leadingDivider.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            leadingDivider.widthAnchor.constraint(equalToConstant: 1),

            emptyContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyContainer.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            emptyContainer.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),

            contentContainer.leadingAnchor.constraint(equalTo: leadingDivider.trailingAnchor, constant: 14),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            contentContainer.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    private func configurePreviewContainer() {
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.wantsLayer = true
        previewContainer.layer?.cornerRadius = 10
        previewContainer.layer?.masksToBounds = true
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.setAccessibilityElement(true)
        previewContainer.setAccessibilityRole(.image)

        thumbnailImageView.imageScaling = .scaleProportionallyDown
        thumbnailImageView.wantsLayer = true
        thumbnailImageView.layer?.cornerRadius = 6
        thumbnailImageView.layer?.masksToBounds = true
        thumbnailImageView.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        thumbnailImageView.setContentHuggingPriority(.defaultHigh, for: .vertical)
        thumbnailImageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        thumbnailImageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        iconImageView.imageScaling = .scaleProportionallyUpOrDown
        loadingGlyph.imageScaling = .scaleProportionallyDown

        for child in [thumbnailImageView, iconImageView, loadingGlyph, iCloudStack] {
            child.translatesAutoresizingMaskIntoConstraints = false
            child.setAccessibilityElement(false)
            previewContainer.addSubview(child)
        }
        NSLayoutConstraint.activate([
            thumbnailImageView.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            thumbnailImageView.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            thumbnailImageView.leadingAnchor.constraint(greaterThanOrEqualTo: previewContainer.leadingAnchor, constant: 8),
            thumbnailImageView.trailingAnchor.constraint(lessThanOrEqualTo: previewContainer.trailingAnchor, constant: -8),
            thumbnailImageView.topAnchor.constraint(greaterThanOrEqualTo: previewContainer.topAnchor, constant: 8),
            thumbnailImageView.bottomAnchor.constraint(lessThanOrEqualTo: previewContainer.bottomAnchor, constant: -8),

            iconImageView.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 64),
            iconImageView.heightAnchor.constraint(equalToConstant: 64),

            loadingGlyph.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            loadingGlyph.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),

            iCloudStack.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            iCloudStack.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            iCloudStack.leadingAnchor.constraint(greaterThanOrEqualTo: previewContainer.leadingAnchor, constant: 12),
            iCloudStack.trailingAnchor.constraint(lessThanOrEqualTo: previewContainer.trailingAnchor, constant: -12),
        ])
    }

    private func configureMetadataAndHints() {
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.maximumNumberOfLines = 2
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.cell?.truncatesLastVisibleLine = true
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let rows = [kindRow, sizeRow, modifiedRow, whereRow]
        let metadataStack = Self.makeVerticalStack(rows, alignment: .leading, spacing: 4)
        metadataStack.detachesHiddenViews = true
        for row in rows { row.widthAnchor.constraint(equalTo: metadataStack.widthAnchor).isActive = true }

        hintDivider.wantsLayer = true
        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.alignment = .center
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.maximumNumberOfLines = 1
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for child in [previewContainer, nameLabel, metadataStack, hintDivider, hintLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(child)
        }
        NSLayoutConstraint.activate([
            previewContainer.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            previewContainer.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            previewContainer.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            previewContainer.heightAnchor.constraint(equalToConstant: 140),

            nameLabel.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            nameLabel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            nameLabel.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: 10),

            metadataStack.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            metadataStack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            metadataStack.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 8),

            hintDivider.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            hintDivider.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            hintDivider.topAnchor.constraint(greaterThanOrEqualTo: metadataStack.bottomAnchor, constant: 8),
            hintDivider.heightAnchor.constraint(equalToConstant: 1),

            hintLabel.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            hintLabel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            hintLabel.topAnchor.constraint(equalTo: hintDivider.bottomAnchor, constant: 6),
            hintLabel.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
    }

    private static func makeVerticalStack(
        _ views: [NSView],
        alignment: NSLayoutConstraint.Attribute,
        spacing: CGFloat
    ) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = alignment
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private static func makeCenteredLabel(
        _ text: String,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        color: NSColor,
        maxLines: Int = 1
    ) -> NSTextField {
        let label = maxLines > 1 ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.alignment = .center
        label.maximumNumberOfLines = maxLines
        return label
    }
}

@MainActor
private final class MetadataRow: NSView {
    private let keyLabel: NSTextField
    private let valueLabel: NSTextField

    init(title: String, maxLines: Int, lineBreakMode: NSLineBreakMode, monospacedDigits: Bool = false) {
        keyLabel = NSTextField(labelWithString: title)
        valueLabel = maxLines > 1 ? NSTextField(wrappingLabelWithString: "") : NSTextField(labelWithString: "")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        keyLabel.font = .systemFont(ofSize: 11)
        keyLabel.textColor = .secondaryLabelColor
        keyLabel.setContentHuggingPriority(.required, for: .horizontal)
        keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        keyLabel.setAccessibilityElement(false)
        keyLabel.translatesAutoresizingMaskIntoConstraints = false

        valueLabel.font = monospacedDigits ? .monospacedDigitSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 11)
        valueLabel.textColor = .labelColor
        valueLabel.maximumNumberOfLines = maxLines
        valueLabel.lineBreakMode = lineBreakMode
        valueLabel.cell?.truncatesLastVisibleLine = true
        valueLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueLabel.setAccessibilityLabel(title)
        valueLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(keyLabel)
        addSubview(valueLabel)
        NSLayoutConstraint.activate([
            keyLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            keyLabel.topAnchor.constraint(equalTo: topAnchor),
            keyLabel.widthAnchor.constraint(equalToConstant: 54),

            valueLabel.leadingAnchor.constraint(equalTo: keyLabel.trailingAnchor, constant: 6),
            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            valueLabel.topAnchor.constraint(equalTo: topAnchor),
            valueLabel.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomAnchor.constraint(greaterThanOrEqualTo: keyLabel.bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setValue(_ text: String?, toolTip: String? = nil) {
        guard let text, !text.isEmpty else {
            isHidden = true
            valueLabel.stringValue = ""
            valueLabel.toolTip = nil
            return
        }
        isHidden = false
        valueLabel.stringValue = text
        valueLabel.toolTip = toolTip
        valueLabel.setAccessibilityValue(text)
    }
}
