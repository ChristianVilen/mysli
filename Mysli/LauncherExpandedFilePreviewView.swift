import Cocoa
import QuickLookUI

struct LauncherFilePreviewPosition: Equatable, Sendable {
    let index: Int
    let count: Int
}

/// Full-width in-drawer expanded file preview (`⌘Y`) hosted inside `LauncherPanel`'s unified
/// Liquid Glass drawer. Renders code, text, markdown, and folder contents natively in Mysli's
/// visual style and embeds `QLPreviewView` for PDFs, images, media, and Office documents.
@MainActor
final class LauncherExpandedFilePreviewView: NSView {
    private let reduceMotion: () -> Bool
    private let increaseContrast: () -> Bool

    var onClose: (() -> Void)?
    var onStep: ((Int) -> Void)?
    var onOpen: (() -> Void)?
    var onReveal: (() -> Void)?
    var onCopyPath: (() -> Void)?

    private(set) var model: LauncherFilePreviewModel?
    private var displayedPath: String?
    private var outgoingSnapshot: CALayer?

    // Header
    private let headerContainer = NSView()
    private let backButton = PillActionButton(title: "Back", symbolName: "chevron.left", accented: false)
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let stepperContainer = NSStackView()
    private let prevButton = IconStepButton(symbolName: "chevron.up", accessibilityLabel: "Previous file")
    private let positionLabel = NSTextField(labelWithString: "")
    private let nextButton = IconStepButton(symbolName: "chevron.down", accessibilityLabel: "Next file")
    private let copyPathButton = PillActionButton(title: "Copy", symbolName: "doc.on.doc", accented: false)
    private let revealButton = PillActionButton(title: "Reveal", symbolName: "folder", accented: false)
    private let openButton = PillActionButton(title: "Open", symbolName: "arrow.up.forward", accented: true)
    private let headerDivider = NSView()

    // Body stage
    private let bodyContainer = NSView()
    private let textScrollView = NSTextView.scrollableTextView()
    private let textView: NSTextView
    private let truncatedPill = NSView()
    private let truncatedBanner = NSTextField(labelWithString: "Showing first 128 KB — Press ↵ to open full file")
    private let folderScrollView = NSScrollView()
    private let folderStack = NSStackView()
    private let thumbnailImageView = NSImageView()
    private var thumbnailAspectConstraint: NSLayoutConstraint?
    private let iconFallbackView = NSImageView()
    private let loadingGlyph = NSImageView()
    private let iCloudGlyph = NSImageView()
    private let iCloudStack: NSStackView
    private var qlPreviewView: QLPreviewView?

    // Footer
    private let footerDivider = NSView()
    private let footerLeftLabel = NSTextField(labelWithString: "")
    private let footerRightLabel = NSTextField(labelWithString: "↵ Open · ⌘↵ Reveal · ⌘K Actions")

    init(
        reduceMotion: @escaping () -> Bool = { Motion.isReduced },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.reduceMotion = reduceMotion
        self.increaseContrast = increaseContrast
        self.textView = textScrollView.documentView as! NSTextView

        let iCloudTitle = Self.makeCenteredLabel("Stored in iCloud", size: 14, weight: .semibold, color: .labelColor)
        let iCloudCaption = Self.makeCenteredLabel("Not downloaded — preview skipped to avoid triggering an iCloud download.", size: 11.5, color: .secondaryLabelColor, maxLines: 2)
        for view in [iCloudTitle, iCloudCaption] {
            view.setAccessibilityElement(false)
            view.cell?.setAccessibilityElement(false)
        }
        self.iCloudStack = Self.makeVerticalStack([iCloudGlyph, iCloudTitle, iCloudCaption], alignment: .centerX, spacing: 6)

        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        buildHierarchy()
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Expanded file preview")
        applyDisplayOptions()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        qlPreviewView?.previewItem = nil
        qlPreviewView?.close()
    }

    /// Test-friendly readouts of what the expanded preview is currently showing.
    var displayedText: String? { textScrollView.isHidden ? nil : textView.string }
    var displayedFolderRowCount: Int { folderScrollView.isHidden ? 0 : folderStack.arrangedSubviews.count }
    var isShowingQuickLook: Bool { qlPreviewView.map { !$0.isHidden } ?? false }

    func update(
        _ model: LauncherFilePreviewModel?,
        position: LauncherFilePreviewPosition?,
        animated: Bool = true
    ) {
        let previousPath = displayedPath
        self.model = model

        guard let model else {
            clear()
            return
        }

        let isNewFile = previousPath != nil && previousPath != model.path
        displayedPath = model.path

        // Skip bitmap snapshot crossfade when QLPreviewView is active (remote XPC layers).
        let usesQuickLook: Bool
        if case .quickLook = model.visual { usesQuickLook = true } else { usesQuickLook = false }
        let outgoing: CALayer?
        if animated && isNewFile && !usesQuickLook && !isShowingQuickLook && !reduceMotion()
            && bodyContainer.bounds.width > 0 && bodyContainer.bounds.height > 0 {
            cancelTransition()
            outgoing = bodyContainer.coveringPicture()
        } else {
            cancelTransition()
            outgoing = nil
        }

        iconView.image = model.icon ?? Self.defaultIcon(isDirectory: model.isDirectory)
        titleLabel.stringValue = model.name
        titleLabel.toolTip = model.name
        titleLabel.setAccessibilityValue(model.name)

        let subtitle = [model.compactSummary, model.parentPath].joined(separator: " · ")
        subtitleLabel.stringValue = subtitle
        subtitleLabel.toolTip = [model.compactSummary, model.formattedModifiedDate, model.parentPath]
            .compactMap { $0 }
            .joined(separator: " · ")

        let hasMultiple = (position?.count ?? 0) > 1
        stepperContainer.isHidden = !hasMultiple
        if let position, hasMultiple {
            positionLabel.stringValue = "\(position.index + 1) / \(position.count)"
            prevButton.isEnabled = position.index > 0
            nextButton.isEnabled = position.index + 1 < position.count
        }

        footerLeftLabel.stringValue = hasMultiple ? "↑↓ Switch file · Esc / ⌘Y Back" : "Esc / ⌘Y Back to list"
        applyVisual(model.visual, model: model)

        if let outgoing {
            outgoingSnapshot = outgoing
            outgoing.fadeAway(duration: 0.12)
            bodyContainer.layer?.animate("opacity", from: 0, duration: 0.12)
        }
    }

    func clear() {
        cancelTransition()
        model = nil
        displayedPath = nil
        qlPreviewView?.previewItem = nil
        qlPreviewView?.isHidden = true
        textView.string = ""
        textScrollView.isHidden = true
        truncatedPill.isHidden = true
        folderScrollView.isHidden = true
        thumbnailImageView.image = nil
        thumbnailImageView.isHidden = true
        iconFallbackView.isHidden = true
        loadingGlyph.isHidden = true
        iCloudStack.isHidden = true
    }

    /// Scrolls the active native text or folder preview by a page delta (+1 down, -1 up).
    func scrollBody(pageDelta: Int) {
        let activeScroll: NSScrollView?
        if !textScrollView.isHidden {
            activeScroll = textScrollView
        } else if !folderScrollView.isHidden {
            activeScroll = folderScrollView
        } else {
            activeScroll = nil
        }
        guard let scroll = activeScroll, let document = scroll.documentView else { return }
        let visible = scroll.contentView.bounds
        let step = max(60, visible.height * 0.82) * CGFloat(pageDelta)
        let maxY = max(0, document.bounds.height - visible.height)
        let targetY = min(max(0, visible.origin.y + step), maxY)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func applyDisplayOptions() {
        let highContrast = increaseContrast()
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dividerColor = (highContrast
                ? NSColor.labelColor.withAlphaComponent(0.45)
                : NSColor.separatorColor.withAlphaComponent(0.35)).cgColor
            headerDivider.layer?.backgroundColor = dividerColor
            footerDivider.layer?.backgroundColor = dividerColor

            bodyContainer.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.06 : 0.04).cgColor
            bodyContainer.layer?.borderWidth = highContrast ? 1.25 : 0.5
            bodyContainer.layer?.borderColor = (highContrast
                ? NSColor.labelColor.withAlphaComponent(0.65)
                : NSColor.labelColor.withAlphaComponent(isDark ? 0.14 : 0.10)).cgColor

            truncatedPill.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(isDark ? 0.86 : 0.92).cgColor
            truncatedPill.layer?.borderWidth = 0.5
            truncatedPill.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor

            let muted: NSColor = highContrast ? .secondaryLabelColor : .tertiaryLabelColor
            loadingGlyph.contentTintColor = muted
            iCloudGlyph.contentTintColor = highContrast ? .labelColor : .secondaryLabelColor

            backButton.applyDisplayOptions(increaseContrast: highContrast)
            copyPathButton.applyDisplayOptions(increaseContrast: highContrast)
            revealButton.applyDisplayOptions(increaseContrast: highContrast)
            openButton.applyDisplayOptions(increaseContrast: highContrast)

            if case .text(let snippet, let language, _) = model?.visual {
                textView.textStorage?.setAttributedString(
                    LauncherSyntaxHighlighter.attributedString(
                        for: snippet,
                        language: language,
                        fontSize: Self.fontSize(for: language),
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
        truncatedPill.isHidden = true
        folderScrollView.isHidden = true
        thumbnailImageView.isHidden = true
        iconFallbackView.isHidden = true
        loadingGlyph.isHidden = true
        iCloudStack.isHidden = true

        if case .quickLook = visual {
            // Keep QLPreviewView active below.
        } else {
            qlPreviewView?.previewItem = nil
            qlPreviewView?.isHidden = true
        }

        switch visual {
        case .loading:
            loadingGlyph.image = NSImage(systemSymbolName: model.isDirectory ? "folder" : "doc", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 34, weight: .regular))
            loadingGlyph.isHidden = false

        case .text(let content, let language, let truncated):
            effectiveAppearance.performAsCurrentDrawingAppearance {
                textView.textStorage?.setAttributedString(
                    LauncherSyntaxHighlighter.attributedString(
                        for: content,
                        language: language,
                        fontSize: Self.fontSize(for: language),
                        increaseContrast: increaseContrast()
                    )
                )
            }
            textScrollView.contentView.scroll(to: .zero)
            textScrollView.reflectScrolledClipView(textScrollView.contentView)
            textScrollView.isHidden = false
            truncatedPill.isHidden = !truncated

        case .folder(let entries, let totalCount):
            rebuildFolderRows(entries: entries, totalCount: totalCount)
            folderScrollView.contentView.scroll(to: .zero)
            folderScrollView.reflectScrolledClipView(folderScrollView.contentView)
            folderScrollView.isHidden = false

        case .quickLook(let url):
            if let qlView = ensureQuickLookView() {
                qlView.isHidden = false
                qlView.previewItem = url as NSURL
            } else {
                iconFallbackView.image = model.icon ?? Self.defaultIcon(isDirectory: model.isDirectory)
                iconFallbackView.isHidden = false
            }

        case .thumbnail(let image):
            thumbnailImageView.image = image
            updateThumbnailAspectRatio(for: image)
            thumbnailImageView.isHidden = false

        case .icon(let image):
            iconFallbackView.image = image
            iconFallbackView.isHidden = false

        case .iCloudPlaceholder:
            iCloudStack.isHidden = false
        }
    }

    private func ensureQuickLookView() -> QLPreviewView? {
        if let qlPreviewView { return qlPreviewView }
        let frame = bodyContainer.bounds.isEmpty ? NSRect(x: 0, y: 0, width: 636, height: 420) : bodyContainer.bounds
        guard let qlView = QLPreviewView(frame: frame, style: .normal) else { return nil }
        // Keep QLPreviewView alive across panel hides/closes; `isolated deinit` calls `close()`.
        qlView.shouldCloseWithWindow = false
        qlView.autostarts = true
        qlView.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(qlView)
        NSLayoutConstraint.activate([
            qlView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            qlView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            qlView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            qlView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
        ])
        self.qlPreviewView = qlView
        return qlView
    }

    private func rebuildFolderRows(entries: [LauncherFolderPreviewEntry], totalCount: Int) {
        for view in folderStack.arrangedSubviews {
            folderStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if entries.isEmpty {
            let empty = Self.makeCenteredLabel("This folder is empty", size: 12.5, color: .secondaryLabelColor)
            empty.translatesAutoresizingMaskIntoConstraints = false
            folderStack.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: folderStack.widthAnchor).isActive = true
            return
        }

        for entry in entries {
            let row = Self.makeExpandedFolderRow(entry: entry)
            folderStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: folderStack.widthAnchor).isActive = true
        }

        if totalCount > entries.count {
            let remaining = totalCount - entries.count
            let more = NSTextField(labelWithString: "+\(remaining) more \(remaining == 1 ? "item" : "items") — Press ↵ to open in Finder")
            more.font = .systemFont(ofSize: 11)
            more.textColor = .secondaryLabelColor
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

    private func cancelTransition() {
        outgoingSnapshot?.removeFromSuperlayer()
        outgoingSnapshot = nil
        bodyContainer.layer?.removeMotion()
    }

    private func buildHierarchy() {
        configureHeader()
        configureBody()
        configureFooter()

        for child in [headerContainer, headerDivider, bodyContainer, footerDivider, footerLeftLabel, footerRightLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }

        NSLayoutConstraint.activate([
            headerContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            headerContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            headerContainer.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            headerContainer.heightAnchor.constraint(equalToConstant: 42),

            headerDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            headerDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            headerDivider.topAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: 6),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            bodyContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bodyContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bodyContainer.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 10),
            bodyContainer.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -10),

            footerDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            footerDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            footerDivider.bottomAnchor.constraint(equalTo: footerLeftLabel.topAnchor, constant: -5),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footerLeftLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            footerLeftLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),

            footerRightLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            footerRightLabel.centerYAnchor.constraint(equalTo: footerLeftLabel.centerYAnchor),
            footerRightLabel.leadingAnchor.constraint(greaterThanOrEqualTo: footerLeftLabel.trailingAnchor, constant: 12),
        ])
    }

    private func configureHeader() {
        headerDivider.wantsLayer = true

        backButton.onPress = { [weak self] in self?.onClose?() }
        backButton.toolTip = "Back to list (Esc or ⌘Y)"
        backButton.setAccessibilityLabel("Back to file list")

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setAccessibilityLabel("File name")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = Self.makeVerticalStack([titleLabel, subtitleLabel], alignment: .leading, spacing: 1)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        prevButton.onPress = { [weak self] in self?.onStep?(-1) }
        nextButton.onPress = { [weak self] in self?.onStep?(1) }
        positionLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        positionLabel.textColor = .secondaryLabelColor
        positionLabel.setContentHuggingPriority(.required, for: .horizontal)
        positionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        stepperContainer.orientation = .horizontal
        stepperContainer.alignment = .centerY
        stepperContainer.spacing = 2
        stepperContainer.addArrangedSubview(prevButton)
        stepperContainer.addArrangedSubview(positionLabel)
        stepperContainer.addArrangedSubview(nextButton)
        stepperContainer.setContentHuggingPriority(.required, for: .horizontal)
        stepperContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
        stepperContainer.isHidden = true

        copyPathButton.onPress = { [weak self] in self?.onCopyPath?() }
        copyPathButton.toolTip = "Copy full path"
        revealButton.onPress = { [weak self] in self?.onReveal?() }
        revealButton.toolTip = "Reveal in Finder (⌘↵)"
        openButton.onPress = { [weak self] in self?.onOpen?() }
        openButton.toolTip = "Open file (↵)"

        let actionStack = NSStackView(views: [stepperContainer, copyPathButton, revealButton, openButton])
        actionStack.orientation = .horizontal
        actionStack.alignment = .centerY
        actionStack.spacing = 6
        actionStack.detachesHiddenViews = true
        actionStack.setContentHuggingPriority(.required, for: .horizontal)
        actionStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionStack.translatesAutoresizingMaskIntoConstraints = false

        for child in [backButton, iconView, textStack, actionStack] {
            child.translatesAutoresizingMaskIntoConstraints = false
            headerContainer.addSubview(child)
        }

        NSLayoutConstraint.activate([
            backButton.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
            backButton.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),

            iconView.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            textStack.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: actionStack.leadingAnchor, constant: -10),

            actionStack.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
            actionStack.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),
        ])
    }

    private func configureBody() {
        bodyContainer.wantsLayer = true
        bodyContainer.layer?.cornerRadius = 12
        bodyContainer.layer?.masksToBounds = true

        textScrollView.hasVerticalScroller = true
        textScrollView.hasHorizontalScroller = false
        textScrollView.autohidesScrollers = true
        textScrollView.scrollerStyle = .overlay
        textScrollView.drawsBackground = false
        textScrollView.backgroundColor = .clear
        textScrollView.borderType = .noBorder

        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 14, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 2

        truncatedPill.wantsLayer = true
        truncatedPill.layer?.cornerRadius = 7
        truncatedPill.layer?.masksToBounds = true
        truncatedPill.translatesAutoresizingMaskIntoConstraints = false
        truncatedPill.isHidden = true

        truncatedBanner.font = .systemFont(ofSize: 10.5, weight: .medium)
        truncatedBanner.textColor = .secondaryLabelColor
        truncatedBanner.alignment = .center
        truncatedBanner.translatesAutoresizingMaskIntoConstraints = false
        truncatedPill.addSubview(truncatedBanner)
        NSLayoutConstraint.activate([
            truncatedBanner.leadingAnchor.constraint(equalTo: truncatedPill.leadingAnchor, constant: 10),
            truncatedBanner.trailingAnchor.constraint(equalTo: truncatedPill.trailingAnchor, constant: -10),
            truncatedBanner.topAnchor.constraint(equalTo: truncatedPill.topAnchor, constant: 4),
            truncatedBanner.bottomAnchor.constraint(equalTo: truncatedPill.bottomAnchor, constant: -4),
        ])

        folderScrollView.hasVerticalScroller = true
        folderScrollView.autohidesScrollers = true
        folderScrollView.scrollerStyle = .overlay
        folderScrollView.drawsBackground = false
        folderScrollView.backgroundColor = .clear
        folderScrollView.borderType = .noBorder

        let folderDoc = FlippedClipDocumentView()
        folderDoc.translatesAutoresizingMaskIntoConstraints = false
        folderStack.orientation = .vertical
        folderStack.alignment = .leading
        folderStack.spacing = 6
        folderStack.translatesAutoresizingMaskIntoConstraints = false
        folderDoc.addSubview(folderStack)
        folderScrollView.documentView = folderDoc
        NSLayoutConstraint.activate([
            folderStack.leadingAnchor.constraint(equalTo: folderDoc.leadingAnchor, constant: 14),
            folderStack.trailingAnchor.constraint(equalTo: folderDoc.trailingAnchor, constant: -14),
            folderStack.topAnchor.constraint(equalTo: folderDoc.topAnchor, constant: 12),
            folderStack.bottomAnchor.constraint(equalTo: folderDoc.bottomAnchor, constant: -12),
            folderDoc.widthAnchor.constraint(equalTo: folderScrollView.contentView.widthAnchor),
        ])

        thumbnailImageView.imageScaling = .scaleProportionallyDown
        thumbnailImageView.wantsLayer = true
        thumbnailImageView.layer?.cornerRadius = 8
        thumbnailImageView.layer?.masksToBounds = true
        iconFallbackView.imageScaling = .scaleProportionallyUpOrDown
        loadingGlyph.imageScaling = .scaleProportionallyDown
        iCloudGlyph.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 34, weight: .regular))
        iCloudGlyph.setAccessibilityElement(false)

        for child in [textScrollView, truncatedPill, folderScrollView, thumbnailImageView, iconFallbackView, loadingGlyph, iCloudStack] {
            child.translatesAutoresizingMaskIntoConstraints = false
            bodyContainer.addSubview(child)
        }

        NSLayoutConstraint.activate([
            textScrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            textScrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            textScrollView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            textScrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),

            truncatedPill.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
            truncatedPill.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor, constant: -10),

            folderScrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            folderScrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            folderScrollView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            folderScrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),

            thumbnailImageView.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
            thumbnailImageView.centerYAnchor.constraint(equalTo: bodyContainer.centerYAnchor),
            thumbnailImageView.leadingAnchor.constraint(greaterThanOrEqualTo: bodyContainer.leadingAnchor, constant: 16),
            thumbnailImageView.trailingAnchor.constraint(lessThanOrEqualTo: bodyContainer.trailingAnchor, constant: -16),
            thumbnailImageView.topAnchor.constraint(greaterThanOrEqualTo: bodyContainer.topAnchor, constant: 16),
            thumbnailImageView.bottomAnchor.constraint(lessThanOrEqualTo: bodyContainer.bottomAnchor, constant: -16),

            iconFallbackView.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
            iconFallbackView.centerYAnchor.constraint(equalTo: bodyContainer.centerYAnchor),
            iconFallbackView.widthAnchor.constraint(equalToConstant: 80),
            iconFallbackView.heightAnchor.constraint(equalToConstant: 80),

            loadingGlyph.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
            loadingGlyph.centerYAnchor.constraint(equalTo: bodyContainer.centerYAnchor),

            iCloudStack.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
            iCloudStack.centerYAnchor.constraint(equalTo: bodyContainer.centerYAnchor),
            iCloudStack.leadingAnchor.constraint(greaterThanOrEqualTo: bodyContainer.leadingAnchor, constant: 24),
            iCloudStack.trailingAnchor.constraint(lessThanOrEqualTo: bodyContainer.trailingAnchor, constant: -24),
        ])
    }

    private func configureFooter() {
        footerDivider.wantsLayer = true
        for label in [footerLeftLabel, footerRightLabel] {
            label.font = .systemFont(ofSize: 10.5)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
        }
        footerLeftLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footerRightLabel.setContentHuggingPriority(.required, for: .horizontal)
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private static func makeExpandedFolderRow(entry: LauncherFolderPreviewEntry) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let glyph = NSImageView()
        glyph.image = NSImage(
            systemSymbolName: entry.isDirectory ? "folder.fill" : "doc.text",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))
        glyph.contentTintColor = entry.isDirectory ? .controlAccentColor : .secondaryLabelColor
        glyph.translatesAutoresizingMaskIntoConstraints = false

        let name = NSTextField(labelWithString: entry.name)
        name.font = .systemFont(ofSize: 12.5)
        name.textColor = .labelColor
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.translatesAutoresizingMaskIntoConstraints = false

        let dateText = entry.modifiedAt.map { dateFormatter.string(from: $0) } ?? ""
        let dateLabel = NSTextField(labelWithString: dateText)
        dateLabel.font = .systemFont(ofSize: 11)
        dateLabel.textColor = .tertiaryLabelColor
        dateLabel.setContentHuggingPriority(.required, for: .horizontal)
        dateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        dateLabel.translatesAutoresizingMaskIntoConstraints = false

        let sizeText = entry.size.map { byteFormatter.string(fromByteCount: Int64(clamping: $0)) } ?? "—"
        let sizeLabel = NSTextField(labelWithString: sizeText)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        sizeLabel.textColor = .secondaryLabelColor
        sizeLabel.alignment = .right
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)
        sizeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false

        row.addSubview(glyph)
        row.addSubview(name)
        row.addSubview(dateLabel)
        row.addSubview(sizeLabel)
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            glyph.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            glyph.widthAnchor.constraint(equalToConstant: 16),
            glyph.heightAnchor.constraint(equalToConstant: 16),

            name.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(lessThanOrEqualTo: dateLabel.leadingAnchor, constant: -12),
            name.topAnchor.constraint(equalTo: row.topAnchor, constant: 1),
            name.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -1),

            dateLabel.trailingAnchor.constraint(equalTo: sizeLabel.leadingAnchor, constant: -12),
            dateLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),

            sizeLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            sizeLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            sizeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
        ])
        return row
    }

    private static func fontSize(for language: LauncherCodeLanguage) -> CGFloat {
        switch language {
        case .code: 12
        case .markdown, .plainText: 12.5
        }
    }

    private static func defaultIcon(isDirectory: Bool) -> NSImage {
        let name = isDirectory ? "folder.fill" : "doc.fill"
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 20, weight: .regular)) ?? NSImage()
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

// MARK: - Non-focus-stealing Header Controls

@MainActor
private final class PillActionButton: NSButton {
    var onPress: (() -> Void)?
    private let accented: Bool

    init(title: String, symbolName: String, accented: Bool) {
        self.accented = accented
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        refusesFirstResponder = true
        font = .systemFont(ofSize: 11, weight: .medium)
        self.title = title
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        imagePosition = .imageLeading
        imageHugsTitle = true
        target = self
        action = #selector(handlePress)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 14, height: 24)
    }

    private var lastIncreaseContrast = false

    func applyDisplayOptions(increaseContrast: Bool) {
        lastIncreaseContrast = increaseContrast
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if accented {
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(increaseContrast ? 0.95 : 0.85).cgColor
                contentTintColor = .white
                attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [.font: font ?? .systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white]
                )
                layer?.borderWidth = increaseContrast ? 1 : 0
                layer?.borderColor = increaseContrast ? NSColor.white.withAlphaComponent(0.7).cgColor : nil
            } else {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.10 : 0.08).cgColor
                contentTintColor = .labelColor
                attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [.font: font ?? .systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor]
                )
                layer?.borderWidth = increaseContrast ? 1 : 0.5
                layer?.borderColor = (increaseContrast
                    ? NSColor.labelColor.withAlphaComponent(0.55)
                    : NSColor.labelColor.withAlphaComponent(isDark ? 0.18 : 0.16)).cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDisplayOptions(increaseContrast: lastIncreaseContrast)
    }

    @objc private func handlePress() {
        onPress?()
    }
}

@MainActor
private final class IconStepButton: NSButton {
    var onPress: (() -> Void)?

    init(symbolName: String, accessibilityLabel: String) {
        super.init(frame: .zero)
        isBordered = false
        refusesFirstResponder = true
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        contentTintColor = .secondaryLabelColor
        target = self
        action = #selector(handlePress)
        setAccessibilityLabel(accessibilityLabel)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func handlePress() {
        onPress?()
    }
}
