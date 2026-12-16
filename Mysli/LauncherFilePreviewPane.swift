import Cocoa

struct LauncherFilePreviewModel: Equatable, Sendable {
    /// `@unchecked Sendable`: preview thumbnails and icons are immutable `NSImage` instances once produced.
    enum Visual: Equatable, @unchecked Sendable {
        case loading
        case text(String, language: LauncherCodeLanguage, truncated: Bool)
        case folder(entries: [LauncherFolderPreviewEntry], totalCount: Int)
        case quickLook(URL)
        case thumbnail(NSImage)
        case icon(NSImage)
        case iCloudPlaceholder
    }

    let path: String
    let name: String
    let kindDescription: String
    let formattedSize: String?
    let formattedDimensions: String?
    let formattedModifiedDate: String?
    let parentPath: String
    let isDirectory: Bool
    let isDataless: Bool
    let icon: NSImage?
    let visual: Visual

    var compactSummary: String {
        var parts: [String] = [kindDescription]
        if let formattedDimensions {
            parts.append(formattedDimensions)
        }
        if let formattedSize {
            parts.append(formattedSize)
        } else if case .folder(_, let totalCount) = visual {
            parts.append(totalCount == 1 ? "1 item" : "\(totalCount) items")
        }
        return parts.joined(separator: " · ")
    }
}

/// Right-hand content-aware preview and metadata inspector for Launcher's split Files drawer.
///
/// Standalone AppKit view with no dependency on `LauncherController` or `LauncherFileIndex`.
/// Never accepts first responder so typing, arrows, Return, and Escape stay on the search field.
@MainActor
final class LauncherFilePreviewPane: NSView {
    static let standardHintText = "↵ Open · ⌘↵ Reveal · ⌘Y Expand · ⌘K"
    static let datalessHintText = "↵ Open · ⌘↵ Reveal · ⌘K"

    private let reduceMotion: () -> Bool
    private let increaseContrast: () -> Bool
    private(set) var model: LauncherFilePreviewModel?
    private var displayedPath: String?
    private var displayedVisual: LauncherFilePreviewModel.Visual?
    private var outgoingSnapshot: CALayer?

    private let leadingDivider = NSView()
    private let emptyGlyph = NSImageView()
    private let emptyContainer: NSStackView
    private let contentContainer = NSView()

    // Compact header
    private let headerIconView = NSImageView()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")

    // Content stage
    private let previewContainer = NSView()
    private let textScrollView = NSTextView.scrollableTextView()
    private let textView: NSTextView
    private let textTruncatedPill = NSView()
    private let textTruncatedBadge = NSTextField(labelWithString: "⌘Y for full preview")
    private let folderScrollView = NSScrollView()
    private let folderStack = NSStackView()
    private let thumbnailImageView = NSImageView()
    private var thumbnailAspectConstraint: NSLayoutConstraint?
    private let iconImageView = NSImageView()
    private let loadingGlyph = NSImageView()
    private let iCloudGlyph = NSImageView()
    private let iCloudStack: NSStackView

    // Compact metadata & footer
    private let modifiedRow = MetadataRow(title: "Modified", maxLines: 1, lineBreakMode: .byTruncatingTail)
    private let whereRow = MetadataRow(title: "Where", maxLines: 2, lineBreakMode: .byCharWrapping)
    private let hintDivider = NSView()
    private let hintLabel = NSTextField(labelWithString: "")

    init(
        reduceMotion: @escaping () -> Bool = { Motion.isReduced },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.reduceMotion = reduceMotion
        self.increaseContrast = increaseContrast
        self.textView = textScrollView.documentView as! NSTextView

        let emptyLabel = Self.makeCenteredLabel("Select a file to preview", size: 12, color: .secondaryLabelColor)
        self.emptyContainer = Self.makeVerticalStack([emptyGlyph, emptyLabel], alignment: .centerX, spacing: 8)

        let iCloudTitle = Self.makeCenteredLabel("Stored in iCloud", size: 12, weight: .semibold, color: .labelColor)
        let iCloudCaption = Self.makeCenteredLabel("Not downloaded — preview skipped", size: 10.5, color: .secondaryLabelColor, maxLines: 2)
        for view in [iCloudTitle, iCloudCaption] {
            view.setAccessibilityElement(false)
            view.cell?.setAccessibilityElement(false)
        }
        self.iCloudStack = Self.makeVerticalStack([iCloudGlyph, iCloudTitle, iCloudCaption], alignment: .centerX, spacing: 4)

        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildHierarchy()
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("File preview")
        update(nil, animated: false)
        applyDisplayOptions()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Test-friendly readouts of what the inline preview pane is currently rendering.
    var displayedText: String? { textScrollView.isHidden ? nil : textView.string }
    var displayedFolderRowCount: Int { folderScrollView.isHidden ? 0 : folderStack.arrangedSubviews.count }

    func update(_ model: LauncherFilePreviewModel?, animated: Bool = true) {
        let previousPath = displayedPath
        let previousVisual = displayedVisual
        self.model = model

        guard let model else {
            cancelTransition()
            displayedPath = nil
            displayedVisual = nil
            emptyContainer.isHidden = false
            contentContainer.isHidden = true
            return
        }

        let isNewFile = previousPath != nil && previousPath != model.path
        let visualChanged = isNewFile || previousVisual != model.visual
        displayedPath = model.path
        displayedVisual = model.visual

        emptyContainer.isHidden = true
        contentContainer.isHidden = false

        let outgoing: CALayer?
        if animated && isNewFile && !reduceMotion() && previewContainer.bounds.width > 0 && previewContainer.bounds.height > 0 {
            cancelTransition()
            outgoing = previewContainer.coveringPicture()
        } else if isNewFile {
            cancelTransition()
            outgoing = nil
        } else {
            outgoing = nil
        }

        headerIconView.image = model.icon ?? Self.defaultHeaderIcon(isDirectory: model.isDirectory)
        nameLabel.stringValue = model.name
        nameLabel.toolTip = model.name
        nameLabel.setAccessibilityLabel("File name")
        nameLabel.setAccessibilityValue(model.name)

        summaryLabel.stringValue = model.compactSummary
        summaryLabel.toolTip = model.compactSummary
        summaryLabel.setAccessibilityLabel("File summary")
        summaryLabel.setAccessibilityValue(model.compactSummary)

        modifiedRow.setValue(model.formattedModifiedDate)
        whereRow.setValue(model.parentPath, toolTip: model.parentPath)
        if visualChanged {
            applyVisual(model.visual, model: model)
        }

        hintLabel.stringValue = model.isDataless ? Self.datalessHintText : Self.standardHintText
        hintLabel.setAccessibilityLabel(
            model.isDataless
                ? "Return to open, Command Return to reveal in Finder, Command K for actions"
                : "Return to open, Command Return to reveal in Finder, Command Y to expand preview, Command K for actions"
        )

        if let outgoing {
            animateTransition(outgoing: outgoing)
        }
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

            textTruncatedPill.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(isDark ? 0.84 : 0.90).cgColor
            textTruncatedPill.layer?.borderWidth = 0.5
            textTruncatedPill.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor

            let muted: NSColor = highContrast ? .secondaryLabelColor : .tertiaryLabelColor
            emptyGlyph.contentTintColor = muted
            loadingGlyph.contentTintColor = muted
            iCloudGlyph.contentTintColor = highContrast ? .labelColor : .secondaryLabelColor

            if case .text(let snippet, let language, _) = model?.visual {
                textView.textStorage?.setAttributedString(
                    LauncherSyntaxHighlighter.attributedString(
                        for: snippet,
                        language: language,
                        fontSize: 11,
                        increaseContrast: highContrast
                    )
                )
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions()
    }

    // MARK: - Private

    private func applyVisual(_ visual: LauncherFilePreviewModel.Visual, model: LauncherFilePreviewModel) {
        textScrollView.isHidden = true
        textTruncatedPill.isHidden = true
        folderScrollView.isHidden = true
        thumbnailImageView.isHidden = true
        iconImageView.isHidden = true
        loadingGlyph.isHidden = true
        iCloudStack.isHidden = true

        switch visual {
        case .loading:
            loadingGlyph.image = NSImage(systemSymbolName: model.isDirectory ? "folder" : "doc", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 30, weight: .regular))
            loadingGlyph.isHidden = false
            previewContainer.setAccessibilityRole(.image)
            previewContainer.setAccessibilityLabel("Loading preview for \(model.name)")

        case .text(let snippet, let language, let truncated):
            effectiveAppearance.performAsCurrentDrawingAppearance {
                textView.textStorage?.setAttributedString(
                    LauncherSyntaxHighlighter.attributedString(
                        for: snippet,
                        language: language,
                        fontSize: 11,
                        increaseContrast: increaseContrast()
                    )
                )
            }
            textScrollView.contentView.scroll(to: .zero)
            textScrollView.reflectScrolledClipView(textScrollView.contentView)
            textScrollView.isHidden = false
            textTruncatedPill.isHidden = !truncated
            previewContainer.setAccessibilityRole(.textArea)
            previewContainer.setAccessibilityLabel("Text preview of \(model.name)")

        case .folder(let entries, let totalCount):
            rebuildFolderRows(entries: entries, totalCount: totalCount)
            folderScrollView.contentView.scroll(to: .zero)
            folderScrollView.reflectScrolledClipView(folderScrollView.contentView)
            folderScrollView.isHidden = false
            previewContainer.setAccessibilityRole(.list)
            previewContainer.setAccessibilityLabel(
                totalCount == 0
                    ? "Empty folder \(model.name)"
                    : "Folder \(model.name) with \(totalCount) items"
            )

        case .thumbnail(let image):
            thumbnailImageView.image = image
            updateThumbnailAspectRatio(for: image)
            thumbnailImageView.isHidden = false
            previewContainer.setAccessibilityRole(.image)
            previewContainer.setAccessibilityLabel("Preview thumbnail of \(model.name)")

        case .icon(let image):
            iconImageView.image = image
            iconImageView.isHidden = false
            previewContainer.setAccessibilityRole(.image)
            previewContainer.setAccessibilityLabel("Icon for \(model.name)")

        case .quickLook:
            iconImageView.image = model.icon ?? Self.defaultHeaderIcon(isDirectory: model.isDirectory)
            iconImageView.isHidden = false
            previewContainer.setAccessibilityRole(.image)
            previewContainer.setAccessibilityLabel("Preview of \(model.name)")

        case .iCloudPlaceholder:
            iCloudStack.isHidden = false
            previewContainer.setAccessibilityRole(.image)
            previewContainer.setAccessibilityLabel("Stored in iCloud. Not downloaded, preview skipped.")
        }
    }

    private func rebuildFolderRows(entries: [LauncherFolderPreviewEntry], totalCount: Int) {
        for view in folderStack.arrangedSubviews {
            folderStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if entries.isEmpty {
            let empty = Self.makeCenteredLabel("Empty folder", size: 11.5, color: .secondaryLabelColor)
            empty.translatesAutoresizingMaskIntoConstraints = false
            folderStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: folderStack.widthAnchor).isActive = true
            return
        }

        for entry in entries {
            let row = Self.makeCompactFolderRow(entry: entry)
            folderStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: folderStack.widthAnchor).isActive = true
        }

        if totalCount > entries.count {
            let remaining = totalCount - entries.count
            let more = NSTextField(labelWithString: "+\(remaining) more \(remaining == 1 ? "item" : "items") · ⌘Y to view")
            more.font = .systemFont(ofSize: 10.5)
            more.textColor = .secondaryLabelColor
            more.lineBreakMode = .byTruncatingTail
            more.translatesAutoresizingMaskIntoConstraints = false
            folderStack.addArrangedSubview(more)
            more.widthAnchor.constraint(equalTo: folderStack.widthAnchor).isActive = true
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

    private func animateTransition(outgoing: CALayer) {
        outgoingSnapshot = outgoing
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak outgoing] in
            if let self, let outgoing, self.outgoingSnapshot === outgoing {
                self.outgoingSnapshot = nil
            }
        }
        outgoing.fadeAway(duration: 0.12)
        CATransaction.commit()
        previewContainer.layer?.animate("opacity", from: 0, duration: 0.12)
    }

    func cancelTransition() {
        outgoingSnapshot?.removeFromSuperlayer()
        outgoingSnapshot = nil
        previewContainer.layer?.removeMotion()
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

        configureHeader()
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

            contentContainer.leadingAnchor.constraint(equalTo: leadingDivider.trailingAnchor, constant: 12),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            contentContainer.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    private func configureHeader() {
        contentContainer.translatesAutoresizingMaskIntoConstraints = false

        headerIconView.imageScaling = .scaleProportionallyUpOrDown
        headerIconView.setAccessibilityElement(false)
        headerIconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.maximumNumberOfLines = 2
        nameLabel.lineBreakMode = .byCharWrapping
        nameLabel.cell?.truncatesLastVisibleLine = true
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configurePreviewContainer() {
        previewContainer.wantsLayer = true
        previewContainer.layer?.cornerRadius = 10
        previewContainer.layer?.masksToBounds = true
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.setAccessibilityElement(true)
        previewContainer.setAccessibilityRole(.image)

        // Native text/code preview (never steals focus from searchField).
        textScrollView.hasVerticalScroller = true
        textScrollView.hasHorizontalScroller = false
        textScrollView.autohidesScrollers = true
        textScrollView.scrollerStyle = .overlay
        textScrollView.drawsBackground = false
        textScrollView.backgroundColor = .clear
        textScrollView.borderType = .noBorder
        textScrollView.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 2

        textTruncatedPill.wantsLayer = true
        textTruncatedPill.layer?.cornerRadius = 6
        textTruncatedPill.layer?.masksToBounds = true
        textTruncatedPill.translatesAutoresizingMaskIntoConstraints = false
        textTruncatedPill.isHidden = true

        textTruncatedBadge.font = .systemFont(ofSize: 9.5, weight: .medium)
        textTruncatedBadge.textColor = .secondaryLabelColor
        textTruncatedBadge.alignment = .center
        textTruncatedBadge.translatesAutoresizingMaskIntoConstraints = false
        textTruncatedPill.addSubview(textTruncatedBadge)
        NSLayoutConstraint.activate([
            textTruncatedBadge.leadingAnchor.constraint(equalTo: textTruncatedPill.leadingAnchor, constant: 7),
            textTruncatedBadge.trailingAnchor.constraint(equalTo: textTruncatedPill.trailingAnchor, constant: -7),
            textTruncatedBadge.topAnchor.constraint(equalTo: textTruncatedPill.topAnchor, constant: 2.5),
            textTruncatedBadge.bottomAnchor.constraint(equalTo: textTruncatedPill.bottomAnchor, constant: -2.5),
        ])

        // Folder contents peek.
        folderScrollView.hasVerticalScroller = true
        folderScrollView.autohidesScrollers = true
        folderScrollView.scrollerStyle = .overlay
        folderScrollView.drawsBackground = false
        folderScrollView.backgroundColor = .clear
        folderScrollView.borderType = .noBorder
        folderScrollView.translatesAutoresizingMaskIntoConstraints = false

        let folderDoc = FlippedClipDocumentView()
        folderDoc.translatesAutoresizingMaskIntoConstraints = false
        folderStack.orientation = .vertical
        folderStack.alignment = .leading
        folderStack.spacing = 4
        folderStack.translatesAutoresizingMaskIntoConstraints = false
        folderDoc.addSubview(folderStack)
        folderScrollView.documentView = folderDoc
        NSLayoutConstraint.activate([
            folderStack.leadingAnchor.constraint(equalTo: folderDoc.leadingAnchor, constant: 9),
            folderStack.trailingAnchor.constraint(equalTo: folderDoc.trailingAnchor, constant: -9),
            folderStack.topAnchor.constraint(equalTo: folderDoc.topAnchor, constant: 8),
            folderStack.bottomAnchor.constraint(equalTo: folderDoc.bottomAnchor, constant: -8),
            folderDoc.widthAnchor.constraint(equalTo: folderScrollView.contentView.widthAnchor),
        ])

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

        for child in [textScrollView, textTruncatedPill, folderScrollView, thumbnailImageView, iconImageView, loadingGlyph, iCloudStack] {
            child.translatesAutoresizingMaskIntoConstraints = false
            child.setAccessibilityElement(false)
            previewContainer.addSubview(child)
        }
        NSLayoutConstraint.activate([
            textScrollView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            textScrollView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            textScrollView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            textScrollView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),

            textTruncatedPill.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -8),
            textTruncatedPill.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -6),

            folderScrollView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            folderScrollView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            folderScrollView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            folderScrollView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),

            thumbnailImageView.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            thumbnailImageView.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            thumbnailImageView.leadingAnchor.constraint(greaterThanOrEqualTo: previewContainer.leadingAnchor, constant: 8),
            thumbnailImageView.trailingAnchor.constraint(lessThanOrEqualTo: previewContainer.trailingAnchor, constant: -8),
            thumbnailImageView.topAnchor.constraint(greaterThanOrEqualTo: previewContainer.topAnchor, constant: 8),
            thumbnailImageView.bottomAnchor.constraint(lessThanOrEqualTo: previewContainer.bottomAnchor, constant: -8),

            iconImageView.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 60),
            iconImageView.heightAnchor.constraint(equalToConstant: 60),

            loadingGlyph.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            loadingGlyph.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),

            iCloudStack.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            iCloudStack.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            iCloudStack.leadingAnchor.constraint(greaterThanOrEqualTo: previewContainer.leadingAnchor, constant: 12),
            iCloudStack.trailingAnchor.constraint(lessThanOrEqualTo: previewContainer.trailingAnchor, constant: -12),
        ])
    }

    private func configureMetadataAndHints() {
        let rows = [modifiedRow, whereRow]
        let metadataStack = Self.makeVerticalStack(rows, alignment: .leading, spacing: 3)
        metadataStack.detachesHiddenViews = true
        for row in rows { row.widthAnchor.constraint(equalTo: metadataStack.widthAnchor).isActive = true }

        hintDivider.wantsLayer = true
        hintLabel.font = .systemFont(ofSize: 10)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.alignment = .center
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.maximumNumberOfLines = 1
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for child in [headerIconView, nameLabel, summaryLabel, previewContainer, metadataStack, hintDivider, hintLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(child)
        }
        NSLayoutConstraint.activate([
            headerIconView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            headerIconView.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: 1),
            headerIconView.widthAnchor.constraint(equalToConstant: 20),
            headerIconView.heightAnchor.constraint(equalToConstant: 20),

            nameLabel.leadingAnchor.constraint(equalTo: headerIconView.trailingAnchor, constant: 7),
            nameLabel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            nameLabel.topAnchor.constraint(equalTo: contentContainer.topAnchor),

            summaryLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            summaryLabel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            summaryLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),

            previewContainer.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            previewContainer.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            previewContainer.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 8),
            previewContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),

            metadataStack.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            metadataStack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            metadataStack.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: 8),

            hintDivider.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            hintDivider.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            hintDivider.topAnchor.constraint(equalTo: metadataStack.bottomAnchor, constant: 7),
            hintDivider.heightAnchor.constraint(equalToConstant: 1),

            hintLabel.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            hintLabel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            hintLabel.topAnchor.constraint(equalTo: hintDivider.bottomAnchor, constant: 5),
            hintLabel.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
    }

    private static let folderByteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        return formatter
    }()

    private static func makeCompactFolderRow(entry: LauncherFolderPreviewEntry) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let glyph = NSImageView()
        glyph.image = NSImage(
            systemSymbolName: entry.isDirectory ? "folder.fill" : "doc.text",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        glyph.contentTintColor = entry.isDirectory ? .controlAccentColor : .secondaryLabelColor
        glyph.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: entry.name)
        title.font = .systemFont(ofSize: 11.5)
        title.textColor = .labelColor
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.translatesAutoresizingMaskIntoConstraints = false

        let sizeLabel = NSTextField(labelWithString: entry.size.map { folderByteFormatter.string(fromByteCount: Int64(clamping: $0)) } ?? "")
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        sizeLabel.textColor = .tertiaryLabelColor
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)
        sizeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false

        row.addSubview(glyph)
        row.addSubview(title)
        row.addSubview(sizeLabel)
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            glyph.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 14),
            glyph.heightAnchor.constraint(equalToConstant: 14),

            title.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 6),
            title.trailingAnchor.constraint(lessThanOrEqualTo: sizeLabel.leadingAnchor, constant: -6),
            title.topAnchor.constraint(equalTo: row.topAnchor),
            title.bottomAnchor.constraint(equalTo: row.bottomAnchor),

            sizeLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            sizeLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private static func defaultHeaderIcon(isDirectory: Bool) -> NSImage {
        let name = isDirectory ? "folder.fill" : "doc.fill"
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular)) ?? NSImage()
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

final class FlippedClipDocumentView: NSView {
    override var isFlipped: Bool { true }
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

        keyLabel.font = .systemFont(ofSize: 10.5)
        keyLabel.textColor = .secondaryLabelColor
        keyLabel.setContentHuggingPriority(.required, for: .horizontal)
        keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        keyLabel.setAccessibilityElement(false)
        keyLabel.cell?.setAccessibilityElement(false)
        keyLabel.translatesAutoresizingMaskIntoConstraints = false

        valueLabel.font = monospacedDigits ? .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular) : .systemFont(ofSize: 10.5)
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
            keyLabel.widthAnchor.constraint(equalToConstant: 50),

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
