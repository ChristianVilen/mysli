import Cocoa

/// Pure, view-independent description of what the preview pane renders for
/// one `ClipboardItem`. Keeps text truncation and compact metadata formatting
/// out of AppKit so they can be verified directly in unit tests.
struct ClipboardPreviewContent: Equatable {
    enum Body: Equatable {
        case text(String)
        case image
    }

    /// Caps rendered preview text so a multi-megabyte paste never locks up
    /// `NSTextView` layout on the main thread while still showing normal and
    /// long snippets in full.
    static let maxPreviewCharacters = 100_000

    let body: Body
    let metadata: String

    init(item: ClipboardItem, now: Date, locale: Locale = .current, maxCharacters: Int = Self.maxPreviewCharacters) {
        self.body = Self.body(for: item, maxCharacters: maxCharacters)
        self.metadata = Self.metadata(for: item, now: now, locale: locale)
    }

    static func body(for item: ClipboardItem, maxCharacters: Int = Self.maxPreviewCharacters) -> Body {
        switch item.kind {
        case .text(let plain, _, _):
            if item.characterCount > maxCharacters {
                return .text(String(plain.prefix(maxCharacters)) + "\n…")
            }
            return .text(plain)
        case .image:
            return .image
        }
    }

    static func metadata(for item: ClipboardItem, now: Date, locale: Locale = .current) -> String {
        let timeText = Self.relativeTime(from: item.copiedAt, to: now)
        switch item.kind {
        case .text:
            var parts: [String] = []
            if item.hasRichFlavors {
                parts.append("Formatted")
            }
            let formattedCount = item.characterCount.formatted(.number.locale(locale))
            parts.append(item.characterCount == 1 ? "1 character" : "\(formattedCount) characters")
            if item.lineCount > 1 {
                let formattedLines = item.lineCount.formatted(.number.locale(locale))
                parts.append("\(formattedLines) lines")
            }
            parts.append(timeText)
            return parts.joined(separator: " · ")

        case .image(let png, let pixelSize):
            let dimensions = "\(Int(pixelSize.width))×\(Int(pixelSize.height))"
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(png.count), countStyle: .file)
            return "\(dimensions) · \(sizeText) · \(timeText)"
        }
    }

    static func relativeTime(from copiedAt: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(copiedAt)))
        if seconds < 60 { return "Just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        return "\(days)d ago"
    }
}

/// Right-hand live preview pane of `ClipboardPanel`. Shows full scrollable
/// text for text items, a larger aspect-fit image for image items, and a
/// compact metadata footer. Never accepts first responder so typing, arrows,
/// Return, and Escape stay with the panel's search field.
final class ClipboardPreviewView: NSView {
    private let reduceMotion: () -> Bool
    private let bodyContainer = NSView()
    private let textScrollView = NSTextView.scrollableTextView()
    private let textView: NSTextView
    private let imageView = NSImageView()
    private let metadataSeparator = NSBox()
    private let metadataLabel = NSTextField(labelWithString: "")

    private var displayedHash: String?
    private var outgoingSnapshot: CALayer?

    init(frame frameRect: NSRect = .zero, reduceMotion: @escaping () -> Bool = { Motion.isReduced }) {
        self.reduceMotion = reduceMotion
        textView = textScrollView.documentView as! NSTextView
        super.init(frame: frameRect)
        wantsLayer = true
        buildSubviews()
        clear()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Test-friendly readouts of what the pane is currently displaying.
    var displayedText: String? { textScrollView.isHidden ? nil : textView.string }
    var displayedImage: NSImage? { imageView.isHidden ? nil : imageView.image }
    var metadataText: String? { metadataLabel.isHidden ? nil : metadataLabel.stringValue }
    var isShowingContent: Bool { !metadataLabel.isHidden }
    var bodyAnimationKeys: [String] { bodyContainer.layer?.animationKeys() ?? [] }

    /// Displays `item` (or clears the pane when nil). When the same item is
    /// already shown, refreshes only metadata (and any newly ready image)
    /// without reallocating the text body or resetting scroll position.
    func show(item: ClipboardItem?, image: NSImage?, now: Date, animated: Bool = true) {
        guard let item else {
            clear()
            return
        }

        let hadContent = displayedHash != nil
        let isSameItem = displayedHash == item.contentHash
        displayedHash = item.contentHash

        metadataLabel.stringValue = ClipboardPreviewContent.metadata(for: item, now: now)
        metadataLabel.isHidden = false
        metadataSeparator.isHidden = false

        if isSameItem {
            if !imageView.isHidden, let image {
                imageView.image = image
            }
            return
        }

        let shouldTransition = animated && hadContent
        cancelBodyTransition()
        let outgoing = shouldTransition && bodyContainer.bounds.width > 0 && bodyContainer.bounds.height > 0
            ? bodyContainer.coveringPicture()
            : nil

        switch ClipboardPreviewContent.body(for: item) {
        case .text(let text):
            imageView.layer?.removeMotion()
            imageView.image = nil
            imageView.isHidden = true
            textScrollView.isHidden = false
            textView.string = text
            textScrollView.contentView.scroll(to: .zero)
            textScrollView.reflectScrolledClipView(textScrollView.contentView)
        case .image:
            textView.string = ""
            textScrollView.isHidden = true
            imageView.isHidden = false
            imageView.image = image
        }

        if shouldTransition {
            animateBodyTransition(outgoing: outgoing)
        }
    }

    /// Supplies a freshly decoded image for the currently displayed image item.
    func setImage(_ image: NSImage, forItemHash hash: String) {
        guard displayedHash == hash, !imageView.isHidden else { return }
        let wasEmpty = imageView.image == nil
        imageView.image = image
        if wasEmpty {
            imageView.layer?.animate("opacity", from: 0, duration: ClipboardMetrics.previewReducedCrossfadeDuration)
        }
    }

    /// Drops any retained preview text and image (called when the panel hides
    /// or has no selection).
    func clear() {
        cancelBodyTransition()
        displayedHash = nil
        textView.string = ""
        textScrollView.isHidden = true
        imageView.layer?.removeMotion()
        imageView.image = nil
        imageView.isHidden = true
        metadataLabel.stringValue = ""
        metadataLabel.isHidden = true
        metadataSeparator.isHidden = true
    }

    private func animateBodyTransition(outgoing: CALayer?) {
        let reduced = reduceMotion()
        let duration = reduced ? ClipboardMetrics.previewReducedCrossfadeDuration : ClipboardMetrics.previewCrossfadeDuration

        if let outgoing {
            outgoingSnapshot = outgoing
            outgoing.fadeAway(duration: duration)
        }

        guard let layer = bodyContainer.layer else { return }
        layer.animate("opacity", from: 0, duration: duration)
        if !reduced {
            layer.animate("transform.translation.y", from: -ClipboardMetrics.previewVerticalNudge, duration: duration)
        }
    }

    private func cancelBodyTransition() {
        outgoingSnapshot?.removeFromSuperlayer()
        outgoingSnapshot = nil
        bodyContainer.layer?.removeMotion()
    }

    private func buildSubviews() {
        bodyContainer.wantsLayer = true
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = false
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: ClipboardMetrics.previewFontSize)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.setAccessibilityLabel("Selected clipboard item preview")

        textScrollView.borderType = .noBorder
        textScrollView.hasVerticalScroller = true
        textScrollView.hasHorizontalScroller = false
        textScrollView.autohidesScrollers = true
        textScrollView.scrollerStyle = .overlay
        textScrollView.drawsBackground = false
        textScrollView.backgroundColor = .clear
        textScrollView.contentView.drawsBackground = false
        textScrollView.translatesAutoresizingMaskIntoConstraints = false

        imageView.wantsLayer = true
        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.setAccessibilityLabel("Selected clipboard image preview")
        imageView.translatesAutoresizingMaskIntoConstraints = false

        metadataSeparator.boxType = .separator
        metadataSeparator.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        metadataSeparator.translatesAutoresizingMaskIntoConstraints = false

        metadataLabel.font = .systemFont(ofSize: ClipboardMetrics.metadataFontSize)
        metadataLabel.textColor = .secondaryLabelColor
        metadataLabel.maximumNumberOfLines = 1
        metadataLabel.cell?.lineBreakMode = .byTruncatingTail
        metadataLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        metadataLabel.translatesAutoresizingMaskIntoConstraints = false

        bodyContainer.addSubview(textScrollView)
        bodyContainer.addSubview(imageView)

        for view in [bodyContainer, metadataSeparator, metadataLabel] {
            addSubview(view)
        }

        NSLayoutConstraint.activate([
            bodyContainer.topAnchor.constraint(equalTo: topAnchor, constant: ClipboardMetrics.previewTopInset),
            bodyContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ClipboardMetrics.previewInset),
            bodyContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ClipboardMetrics.previewInset),
            bodyContainer.bottomAnchor.constraint(equalTo: metadataSeparator.topAnchor, constant: -ClipboardMetrics.previewMetadataGap),

            textScrollView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            textScrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            textScrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            textScrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),

            imageView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),

            metadataSeparator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ClipboardMetrics.previewInset),
            metadataSeparator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ClipboardMetrics.previewInset),
            metadataSeparator.heightAnchor.constraint(equalToConstant: ClipboardMetrics.separatorHeight),
            metadataSeparator.bottomAnchor.constraint(equalTo: metadataLabel.topAnchor, constant: -ClipboardMetrics.previewMetadataGap),

            metadataLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ClipboardMetrics.previewInset),
            metadataLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ClipboardMetrics.previewInset),
            metadataLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -ClipboardMetrics.previewBottomInset),
        ])
    }
}
