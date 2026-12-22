import Cocoa

/// Tells its owner when its subviews have their frames.
final class MeetingDrawerContent: NSView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }
}

/// AppKit treats an animated window frame as a live resize. At its end, a text view scrolls by itself (seen on
/// macOS 27.3), which would look like a scroll by the user.
private final class MeetingTranscriptTextView: NSTextView {
    var keepingPlace: ((() -> Void) -> Void)?

    override func viewDidEndLiveResize() {
        guard let keepingPlace else { return super.viewDidEndLiveResize() }
        keepingPlace { super.viewDidEndLiveResize() }
    }
}

/// Owns rows, follow state, and scroll position. The panel owns visibility and geometry.
final class MeetingTranscriptDrawer: NSView {
    private typealias Layout = MeetingControlsPanel.Layout
    private typealias Colors = MeetingControlsPanel.Colors

    private let reduceMotion: () -> Bool
    private let frameTicks: FrameTicks
    private var follow = TranscriptFollow()
    private var transcript = TranscriptText()
    /// True while the panel or the drawer itself scrolls or resizes the transcript, so only a
    /// scroll by the user changes `follow`.
    private var isMovingTranscript = false
    /// The next frames take the view on to the end.
    private var isGliding = false
    private var fades = TranscriptRowFades()
    /// Where the first temporary colour of a fade starts.
    private var fadedFrom: Int?
    private var laidOutSize: NSSize?
    private var stopTicks: (() -> Void)?
    private var lastTick: CFTimeInterval?

    private let glassBackground: NSVisualEffectView = {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }()
    private let background = MeetingPanelFill(color: Colors.drawer, radius: Layout.cornerRadius, rounded: .bottom)
    /// All that fades when the drawer opens or closes. The background does not fade, because the window behind it is clear.
    let fadingContent = MeetingDrawerContent()
    /// The parts of `fadingContent` that can each get another place when the drawer changes its size.
    var movableParts: [NSView] { header.views + [topStack, scrollView, returnToLiveButton] }
    private let pillEdge = MeetingAuroraSeamView()
    private let header = NSStackView()
    private let draftLabel = NSTextField.makeLabel(size: 11.5, color: .secondaryLabelColor)
    private let behindChip = MeetingPanelFill(color: Colors.button, radius: 6)
    private let behindLabel = NSTextField.makeLabel(size: 11, weight: .semibold, digits: true)
    private lazy var liveLanguagePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var translatePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var hideButton = NSButton(title: "", target: self, action: #selector(hideClicked))
    private let topStack = NSStackView()
    private let messageTitle = NSTextField.makeLabel(size: 13, weight: .semibold)
    private let messageBody = NSTextField.makeWrappingLabel(size: 12.5, color: .secondaryLabelColor)
    private let messageStack = NSStackView()
    private let translationNotice = NSTextField.makeWrappingLabel(size: 11.5, color: .secondaryLabelColor)
    private var renderedLiveLanguage: (visible: Bool, override: String?, detected: String?)?
    private var renderedTranslation: (targetTag: String?, supportedTags: [String], status: LiveTranslationStatus)?
    private let transcriptView = MeetingTranscriptTextView()
    private let scrollView = NSScrollView()
    private let transcriptFade = MeetingTranscriptFade()
    private lazy var returnToLiveButton = MeetingPanelButton(fill: Colors.solid, floats: true, target: self,
                                                             action: #selector(returnToLiveClicked))
    private let grip = MeetingDrawerGrip()
    private var belowPillConstraints: [NSLayoutConstraint] = []
    private var abovePillConstraints: [NSLayoutConstraint] = []
    private var scrollBelowMessage: NSLayoutConstraint!
    private var scrollAtBodyTop: NSLayoutConstraint!

    var onHide: (() -> Void)?
    var onLiveLanguageOverrideChanged: ((String?) -> Void)?
    var onTranslationTargetChanged: ((Locale.Language?) -> Void)?
    var onResizeBegan: (() -> Void)? {
        get { grip.onBegan }
        set { grip.onBegan = newValue }
    }
    var onResizeMoved: ((CGSize) -> Void)? {
        get { grip.onMoved }
        set { grip.onMoved = newValue }
    }
    var onResizeEnded: (() -> Void)? {
        get { grip.onEnded }
        set { grip.onEnded = newValue }
    }

    /// Calls `tick` with the time of each frame until the returned closure runs.
    typealias FrameTicks = @MainActor (_ view: NSView, _ tick: @escaping @MainActor (CFTimeInterval) -> Void) -> () -> Void

    init(mouseLocation: @escaping () -> CGPoint, reduceMotion: @escaping () -> Bool,
         frameTicks: @escaping FrameTicks = { DisplayFrameTicks.start(for: $0, $1) }) {
        self.reduceMotion = reduceMotion
        self.frameTicks = frameTicks
        super.init(frame: .zero)
        grip.mouseLocation = mouseLocation
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(transcriptScrolled),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(selectionChanged),
                                               name: NSTextView.didChangeSelectionNotification, object: transcriptView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Switches between frosted Apple glass and solid backing for Reduce Transparency.
    func setReduceTransparency(_ solid: Bool) {
        glassBackground.isHidden = solid
        background.isHidden = !solid
        transcriptFade.isHidden = !solid
    }

    /// The background can be larger than the drawer while the window still shows more than the final size of the drawer.
    func setBackgroundFrame(_ frame: NSRect) {
        for view in [glassBackground, background] where view.frame != frame { view.frame = frame }
    }

    /// The header always lies next to the pill and the grip at the far edge.
    func setAbovePill(_ above: Bool) {
        NSLayoutConstraint.deactivate(above ? belowPillConstraints : abovePillConstraints)
        NSLayoutConstraint.activate(above ? abovePillConstraints : belowPillConstraints)
        background.rounded = above ? .top : .bottom
    }

    func showMessage(for status: LiveTranscript.Status?) {
        let message = status.flatMap(MeetingPanelCopy.message(for:))
        messageStack.isHidden = message == nil
        messageTitle.stringValue = message?.title ?? ""
        messageBody.stringValue = message?.body ?? ""
        let seamActive: Bool = switch status {
        case .live, .preparing: true
        case .unavailable, .failed, .none: false
        }
        pillEdge.setActive(seamActive, reducedMotion: reduceMotion())
        updateScrollTopConstraint()
    }

    func showLiveLanguage(visible: Bool, override: String?, detected: String?) {
        let next = (visible: visible, override: override, detected: detected)
        if let rendered = renderedLiveLanguage,
           rendered.visible == next.visible,
           rendered.override == next.override,
           rendered.detected == next.detected,
           liveLanguagePopUp.numberOfItems > 0 {
            return
        }
        renderedLiveLanguage = next
        liveLanguagePopUp.isHidden = !visible
        draftLabel.isHidden = visible
        guard visible else { return }

        liveLanguagePopUp.removeAllItems()
        let autoTitle = (override == nil && detected != nil)
            ? "Auto (\(detected!.uppercased()))"
            : "Auto"
        let autoItem = NSMenuItem(title: autoTitle, action: nil, keyEquivalent: "")
        autoItem.representedObject = nil
        liveLanguagePopUp.menu?.addItem(autoItem)

        liveLanguagePopUp.menu?.addItem(.separator())
        for choice in WhisperLanguages.choices {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = choice.code
            liveLanguagePopUp.menu?.addItem(item)
        }
        if let override,
           let match = liveLanguagePopUp.itemArray.first(where: { ($0.representedObject as? String) == override }) {
            liveLanguagePopUp.select(match)
        } else {
            liveLanguagePopUp.select(autoItem)
        }
    }

    func showTranslation(target: Locale.Language?, supported: [Locale.Language], status: LiveTranslationStatus) {
        let targetTag = target?.minimalIdentifier
        let supportedTags = Array(Set(supported.map(\.minimalIdentifier))).sorted()
        let unchangedMenu = renderedTranslation?.targetTag == targetTag
            && renderedTranslation?.supportedTags == supportedTags
            && translatePopUp.numberOfItems > 0
        let unchangedStatus = renderedTranslation?.status == status
        guard !unchangedMenu || !unchangedStatus else { return }
        renderedTranslation = (targetTag, supportedTags, status)
        if !unchangedMenu {
            rebuildTranslationMenu(selectedTag: targetTag, supportedTags: supportedTags)
        }
        if !unchangedStatus {
            let notice = MeetingPanelCopy.translationNotice(for: status)
            translationNotice.isHidden = notice == nil
            translationNotice.stringValue = notice ?? ""
            updateScrollTopConstraint()
        }
    }

    private func updateScrollTopConstraint() {
        let hasBanner = !messageStack.isHidden || !translationNotice.isHidden
        topStack.isHidden = !hasBanner
        scrollAtBodyTop.isActive = false
        scrollBelowMessage.isActive = false
        (hasBanner ? scrollBelowMessage : scrollAtBodyTop).isActive = true
    }

    /// Curated target language codes kept at the top level of the Translate dropdown.
    private static let curatedTranslationCodes: Set<String> = ["en", "fi", "sv", "de", "fr", "es", "ja", "ko"]

    private func rebuildTranslationMenu(selectedTag: String?, supportedTags: [String]) {
        var tags = Set(supportedTags)
        if let selectedTag { tags.insert(selectedTag) }
        let choices = tags
            .map { tag -> (tag: String, code: String, name: String) in
                let code = tag.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? tag.lowercased()
                return (tag, code, LiveTranslationController.displayName(for: Locale.Language(identifier: tag)))
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let primary = choices.filter { Self.curatedTranslationCodes.contains($0.code) || $0.tag == selectedTag }
        let extra = choices.filter { !Self.curatedTranslationCodes.contains($0.code) && $0.tag != selectedTag }

        translatePopUp.removeAllItems()
        let offItem = NSMenuItem(title: selectedTag == nil ? MeetingPanelCopy.translateOffTitle : "Off",
                                 action: nil, keyEquivalent: "")
        offItem.representedObject = nil
        translatePopUp.menu?.addItem(offItem)
        if !primary.isEmpty {
            translatePopUp.menu?.addItem(.separator())
            for choice in primary {
                let item = NSMenuItem(title: MeetingPanelCopy.translateTargetTitle(choice.name),
                                      action: nil, keyEquivalent: "")
                item.representedObject = choice.tag
                translatePopUp.menu?.addItem(item)
            }
        }
        if !extra.isEmpty {
            translatePopUp.menu?.addItem(.separator())
            let moreItem = NSMenuItem(title: "More Languages", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: "More Languages")
            for choice in extra {
                let item = NSMenuItem(title: MeetingPanelCopy.translateTargetTitle(choice.name),
                                      action: #selector(translationSubmenuChosen(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = choice.tag
                submenu.addItem(item)
            }
            moreItem.submenu = submenu
            translatePopUp.menu?.addItem(moreItem)
        }
        if let selectedTag,
           let match = translatePopUp.itemArray.first(where: { ($0.representedObject as? String) == selectedTag }) {
            translatePopUp.select(match)
        } else {
            translatePopUp.select(offItem)
        }
    }

    @objc private func translationSubmenuChosen(_ item: NSMenuItem) {
        let tag = item.representedObject as? String
        let supported = renderedTranslation?.supportedTags ?? []
        let status = renderedTranslation?.status ?? .off
        renderedTranslation = (tag, supported, status)
        rebuildTranslationMenu(selectedTag: tag, supportedTags: supported)
        onTranslationTargetChanged?(tag.map(Locale.Language.init(identifier:)))
    }

    func showBehind(_ behind: TimeInterval?) {
        let chip = MeetingPanelCopy.behindChip(behind)
        behindChip.isHidden = chip == nil
        if let chip, chip != behindLabel.stringValue { behindLabel.stringValue = chip }
    }

    /// Follows new rows also while the user types notes. Only a scroll up or a selection stops it.
    func showRows(_ newRows: [LiveRow], animated: Bool = true) {
        guard newRows != transcript.rows else { return }
        let oldCount = transcript.rows.count
        let shown = transcriptView.string
        let selection = transcriptView.selectedRange()
        // Rows that are there when the drawer opens do not move.
        let animates = animated && !isHidden && window != nil && !reduceMotion()
        if animates { fades.rowsChanged(from: transcript.rows, to: newRows) } else { finishMotion() }
        let replacement = transcript.update(to: newRows, shown: shown, selection: selection)
        let scrollOrigin = scrollView.contentView.bounds.origin
        ignoringScroll {
            transcriptView.textStorage?.replaceCharacters(
                in: NSRange(location: replacement.location, length: (shown as NSString).length - replacement.location),
                with: replacement.text)
            transcriptView.setSelectedRange(replacement.selection)
            sizeTranscript()
            if selection.length > 0 { follow.scrolled(lastRowVisible: false) }
            follow.rowsChanged(from: oldCount, to: newRows.count)
            if follow.isFollowing && !animates {
                scrollToEnd()
            } else {
                // The text can also get shorter, and then its end is above the old position.
                let y = follow.isFollowing ? min(scrollOrigin.y, end.y) : scrollOrigin.y
                isGliding = follow.isFollowing && end.y - y > 0.5
                scrollView.contentView.scroll(to: NSPoint(x: scrollOrigin.x, y: y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
        showFades()
        updateTicks()
        renderReturnToLive()
    }

    // MARK: - Motion

    /// New rows fade in, and the view glides to the end while it follows. One ticker drives both.
    private func step(at time: CFTimeInterval) {
        guard !reduceMotion() else { return finishMotion() }
        let elapsed = lastTick.map { max(0, time - $0) } ?? 0
        lastTick = time
        if !fades.isEmpty {
            fades.advance(by: elapsed)
            showFades()
        }
        if isGliding { glide(for: elapsed) }
        updateTicks()
    }

    /// Goes a part of the way that is left, so a new end in the middle makes no jump.
    private func glide(for elapsed: CFTimeInterval) {
        let clip = scrollView.contentView
        let end = self.end
        let left = end.y - clip.bounds.minY
        let part = left * (1 - exp(-elapsed / 0.06))
        isGliding = abs(left - part) > 0.5
        ignoringScroll {
            clip.scroll(to: isGliding ? NSPoint(x: end.x, y: clip.bounds.minY + part) : end)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    /// The final state at once.
    func finishMotion() {
        fades.removeAll()
        showFades()
        if isGliding { scrollToEnd() }
        updateTicks()
    }

    private func updateTicks() {
        guard isGliding || !fades.isEmpty else {
            stopTicks?()
            stopTicks = nil
            lastTick = nil
            return
        }
        guard stopTicks == nil else { return }
        stopTicks = frameTicks(self) { [weak self] in self?.step(at: $0) }
    }

    /// Temporary colours of the layout manager need no new layout, and the text keeps its real colours.
    private func showFades() {
        guard let manager = transcriptView.layoutManager, let text = transcriptView.textStorage else { return }
        let ranges = fades.rows.map { ($0, transcript.range(ofRow: $0)) }
        let start = min(fadedFrom ?? .max, ranges.first?.1.location ?? .max)
        if start < text.length {
            manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(start..<text.length))
        }
        fadedFrom = ranges.first?.1.location
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (row, range) in ranges {
                let opacity = fades.opacity(of: row)
                text.enumerateAttribute(.foregroundColor, in: range) { color, range, _ in
                    guard let color = (color as? NSColor)?.usingColorSpace(.sRGB) else { return }
                    manager.addTemporaryAttribute(.foregroundColor, value: color.withAlphaComponent(color.alphaComponent * opacity),
                                                  forCharacterRange: range)
                }
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { finishMotion() }
    }

    /// The new size of the text can move the scroll position, so a transcript that follows goes back to its end.
    private func contentLaidOut() {
        let size = scrollView.contentSize
        // A layout without a new size, for example of the header, does not stop a glide.
        if isGliding, size == laidOutSize { return }
        laidOutSize = size
        isGliding = false
        ignoringScroll {
            sizeTranscript()
            guard follow.isFollowing, !transcript.rows.isEmpty else { return }
            scrollView.contentView.scroll(to: end)
        }
    }

    private var end: NSPoint {
        let clip = scrollView.contentView
        return clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: transcriptView.bounds.maxY), size: clip.bounds.size)).origin
    }

    private func sizeTranscript() {
        guard let container = transcriptView.textContainer, let manager = transcriptView.layoutManager else { return }
        let width = max(1, scrollView.contentSize.width)
        transcriptView.setFrameSize(NSSize(width: width, height: transcriptView.frame.height))
        container.containerSize = NSSize(width: max(1, width - 2 * transcriptView.textContainerInset.width),
                                         height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let height = max(scrollView.contentSize.height, ceil(manager.usedRect(for: container).height) + 2 * transcriptView.textContainerInset.height)
        transcriptView.setFrameSize(NSSize(width: width, height: height))
    }

    /// Scrolls to the row nearest `time`, highlights it briefly, and pauses auto-follow so
    /// Return to live appears to bring the user back to the end.
    func scrollTo(time: TimeInterval) {
        guard let range = transcript.rangeForRow(nearestTo: time) else { return }
        isGliding = false
        sizeTranscript()
        follow.scrolled(lastRowVisible: false)
        ignoringScroll {
            transcriptView.scrollRangeToVisible(range)
        }
        transcriptView.layoutManager?.addTemporaryAttribute(
            .backgroundColor,
            value: NSColor(srgbRed: 0.39, green: 0.56, blue: 1.0, alpha: 0.28),
            forCharacterRange: range
        )
        transcriptView.showFindIndicator(for: range)
        let storageLength = (transcriptView.string as NSString).length
        let clearRange = NSRange(location: range.location, length: min(range.length, max(0, storageLength - range.location)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self else { return }
            let currentLen = (self.transcriptView.string as NSString).length
            let safeLen = min(clearRange.length, max(0, currentLen - clearRange.location))
            if safeLen > 0 {
                self.transcriptView.layoutManager?.removeTemporaryAttribute(
                    .backgroundColor, forCharacterRange: NSRange(location: clearRange.location, length: safeLen))
            }
        }
        renderReturnToLive()
    }

    /// Call with the rows and the size that it opens with, before it shows.
    func opened() {
        follow.returnToLive()
        finishMotion()
        scrollToEnd()
        renderReturnToLive()
    }

    /// Lets go of all meeting text.
    func clear() {
        showMessage(for: nil)
        showBehind(nil)
        follow.returnToLive()
        showRows([])
        finishMotion()
        renderReturnToLive()
    }

    func returnToLive() {
        transcriptView.setSelectedRange(NSRange(location: (transcriptView.string as NSString).length, length: 0))
        follow.returnToLive()
        if reduceMotion() || window == nil {
            scrollToEnd()
        } else {
            isGliding = !transcript.rows.isEmpty
            updateTicks()
        }
        renderReturnToLive()
    }

    /// Runs `work`, which moves or resizes the transcript, without a change to `follow`.
    func ignoringScroll(_ work: () -> Void) {
        let wasMoving = isMovingTranscript
        isMovingTranscript = true
        work()
        isMovingTranscript = wasMoving
    }

    private func scrollToEnd() {
        isGliding = false
        guard !transcript.rows.isEmpty else { return }
        // The panel's root view sets this view's frame, so the layout starts there.
        superview?.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        sizeTranscript()
        ignoringScroll {
            clip.scroll(to: end)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    @objc private func transcriptScrolled() {
        guard !isMovingTranscript, !transcript.rows.isEmpty else { return }
        isGliding = false
        follow.scrolled(lastRowVisible: transcriptView.selectedRange().length == 0 &&
                        scrollView.contentView.bounds.maxY >= transcriptView.bounds.maxY - 4)
        renderReturnToLive()
    }

    @objc private func selectionChanged() {
        guard !isMovingTranscript, transcriptView.selectedRange().length > 0 else { return }
        isGliding = false
        follow.scrolled(lastRowVisible: false)
        renderReturnToLive()
    }

    private func renderReturnToLive() {
        let title = follow.returnToLiveTitle
        returnToLiveButton.isHidden = title == nil
        guard let title else { return }
        returnToLiveButton.configure(symbol: MeetingPanelSymbol(name: "arrow.down", size: 11),
                                     copy: MeetingPanelCopy.Button(title: title, label: title, tooltip: title))
    }

    @objc private func hideClicked() { onHide?() }
    @objc private func returnToLiveClicked() { returnToLive() }
    @objc private func liveLanguageChosen() {
        let code = liveLanguagePopUp.selectedItem?.representedObject as? String
        onLiveLanguageOverrideChanged?(code)
    }

    @objc private func translationTargetChosen() {
        let tag = translatePopUp.selectedItem?.representedObject as? String
        let supported = renderedTranslation?.supportedTags ?? []
        let status = renderedTranslation?.status ?? .off
        renderedTranslation = (tag, supported, status)
        rebuildTranslationMenu(selectedTag: tag, supportedTags: supported)
        onTranslationTargetChanged?(tag.map(Locale.Language.init(identifier:)))
    }

    private func build() {
        let title = NSTextField.makeLabel(size: 12, weight: .semibold)
        title.stringValue = MeetingPanelCopy.transcriptTitle
        title.toolTip = MeetingPanelCopy.draftTooltip
        draftLabel.stringValue = MeetingPanelCopy.draftNote
        draftLabel.toolTip = MeetingPanelCopy.draftTooltip
        draftLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        draftLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        behindLabel.translatesAutoresizingMaskIntoConstraints = false
        behindChip.addSubview(behindLabel)
        NSLayoutConstraint.activate([
            behindLabel.leadingAnchor.constraint(equalTo: behindChip.leadingAnchor, constant: 7),
            behindLabel.trailingAnchor.constraint(equalTo: behindChip.trailingAnchor, constant: -7),
            behindLabel.topAnchor.constraint(equalTo: behindChip.topAnchor, constant: 3),
            behindLabel.bottomAnchor.constraint(equalTo: behindChip.bottomAnchor, constant: -3),
        ])

        liveLanguagePopUp.controlSize = .small
        liveLanguagePopUp.isBordered = false
        liveLanguagePopUp.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        liveLanguagePopUp.target = self
        liveLanguagePopUp.action = #selector(liveLanguageChosen)
        liveLanguagePopUp.setAccessibilityLabel("Live transcript language")
        liveLanguagePopUp.toolTip = "Detected live language. Click to pin a language for this meeting's live transcript."
        liveLanguagePopUp.isHidden = true

        translatePopUp.controlSize = .small
        translatePopUp.isBordered = false
        translatePopUp.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        translatePopUp.target = self
        translatePopUp.action = #selector(translationTargetChosen)
        translatePopUp.setAccessibilityLabel(MeetingPanelCopy.translateLabel)
        translatePopUp.toolTip = MeetingPanelCopy.translateTooltip
        rebuildTranslationMenu(selectedTag: nil, supportedTags: [])

        hideButton.isBordered = false
        hideButton.attributedTitle = NSAttributedString(string: MeetingPanelCopy.hideTranscriptButton.title ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        hideButton.setAccessibilityLabel(MeetingPanelCopy.hideTranscriptButton.label)
        hideButton.toolTip = MeetingPanelCopy.hideTranscriptButton.tooltip
        hideButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        header.setViews([title, draftLabel], in: .leading)
        header.setViews([behindChip, liveLanguagePopUp, translatePopUp, hideButton], in: .trailing)
        header.orientation = .horizontal
        header.spacing = 8
        header.detachesHiddenViews = true
        header.edgeInsets = NSEdgeInsets(top: 0, left: Layout.rowInset, bottom: 0, right: 10)

        messageStack.setViews([messageTitle, messageBody], in: .top)
        messageStack.orientation = .vertical
        messageStack.alignment = .leading
        messageStack.spacing = 6
        messageBody.preferredMaxLayoutWidth = Layout.openWidth - 2 * Layout.messageInset
        messageStack.isHidden = true

        translationNotice.preferredMaxLayoutWidth = Layout.openWidth - 2 * Layout.messageInset
        translationNotice.isHidden = true

        topStack.setViews([messageStack, translationNotice], in: .top)
        topStack.orientation = .vertical
        topStack.alignment = .leading
        topStack.spacing = 8
        topStack.detachesHiddenViews = true
        topStack.isHidden = true

        transcriptView.keepingPlace = { [weak self] work in
            guard let self else { return work() }
            let clip = scrollView.contentView
            let place = clip.bounds.origin
            ignoringScroll {
                work()
                clip.scroll(to: place)
                self.scrollView.reflectScrolledClipView(clip)
            }
        }
        transcriptView.isEditable = false
        transcriptView.isSelectable = true
        transcriptView.isRichText = true
        transcriptView.drawsBackground = false
        transcriptView.isVerticallyResizable = true
        transcriptView.isHorizontallyResizable = false
        transcriptView.autoresizingMask = [.width]
        transcriptView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        transcriptView.textContainerInset = NSSize(width: Layout.rowInset, height: 10)
        transcriptView.textContainer?.widthTracksTextView = true
        transcriptView.setAccessibilityLabel(MeetingPanelCopy.transcriptLabel)

        scrollView.documentView = transcriptView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: 8, right: 0)

        grip.toolTip = MeetingPanelCopy.heightGripTooltip
        returnToLiveButton.isHidden = true

        glassBackground.frame = bounds
        glassBackground.autoresizingMask = [.width, .height]
        addSubview(glassBackground)
        background.frame = bounds
        background.autoresizingMask = [.width, .height]
        background.isHidden = true
        addSubview(background)
        transcriptFade.isHidden = true
        let body = NSLayoutGuide()
        addLayoutGuide(body)
        fadingContent.onLayout = { [weak self] in self?.contentLaidOut() }
        fadingContent.frame = bounds
        fadingContent.autoresizingMask = [.width, .height]
        addSubview(fadingContent)
        for view in [pillEdge, header, topStack, scrollView, transcriptFade, returnToLiveButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            fadingContent.addSubview(view)
        }
        grip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grip)
        // Before it opens for the first time, the drawer can be shorter than its parts.
        let gripAtFarEdgeBelow = grip.bottomAnchor.constraint(equalTo: bottomAnchor)
        let headerAtFarEdgeAbove = header.bottomAnchor.constraint(equalTo: bottomAnchor)
        for constraint in [gripAtFarEdgeBelow, headerAtFarEdgeAbove] { constraint.priority = .defaultHigh }

        NSLayoutConstraint.activate([
            pillEdge.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillEdge.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillEdge.heightAnchor.constraint(equalToConstant: 2),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Layout.headerHeight),
            body.leadingAnchor.constraint(equalTo: leadingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor),
            topStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Layout.messageInset),
            topStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Layout.messageInset),
            topStack.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            transcriptFade.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            transcriptFade.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            transcriptFade.topAnchor.constraint(equalTo: scrollView.topAnchor),
            transcriptFade.heightAnchor.constraint(equalToConstant: 14),
            returnToLiveButton.centerXAnchor.constraint(equalTo: centerXAnchor),
            returnToLiveButton.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -Layout.returnToLiveBottom),
            grip.leadingAnchor.constraint(equalTo: leadingAnchor),
            grip.trailingAnchor.constraint(equalTo: trailingAnchor),
            grip.heightAnchor.constraint(equalToConstant: Layout.gripHeight),
        ])
        scrollAtBodyTop = scrollView.topAnchor.constraint(equalTo: body.topAnchor)
        scrollBelowMessage = scrollView.topAnchor.constraint(equalTo: topStack.bottomAnchor, constant: 8)
        belowPillConstraints = [
            pillEdge.topAnchor.constraint(equalTo: topAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor),
            body.bottomAnchor.constraint(equalTo: grip.topAnchor),
            gripAtFarEdgeBelow,
        ]
        abovePillConstraints = [
            pillEdge.bottomAnchor.constraint(equalTo: bottomAnchor),
            grip.topAnchor.constraint(equalTo: topAnchor),
            body.topAnchor.constraint(equalTo: grip.bottomAnchor),
            body.bottomAnchor.constraint(equalTo: header.topAnchor),
            headerAtFarEdgeAbove,
        ]
        NSLayoutConstraint.activate(belowPillConstraints + [scrollAtBodyTop])
        isHidden = true
    }
}
