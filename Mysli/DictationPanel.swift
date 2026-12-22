import Cocoa
import ApplicationServices

@MainActor
final class DictationPanel: FloatingPanel {
    private enum Layout {
        static let haloInset: CGFloat = 24
        static let pillHeight: CGFloat = 46
        static let cornerRadius: CGFloat = 23
        static let inset: CGFloat = 16
        static let markSize: CGFloat = 18
        static let gap: CGFloat = 10
        static let meterToNameGap: CGFloat = 12
        /// The pill width without the content after the mark.
        static let aroundContent = inset + markSize + gap + inset
        static let meterWidth: ClosedRange<CGFloat> = 136...340
        static let messageMaxWidth: CGFloat = 460
    }

    private enum Animation {
        static let morphDuration: TimeInterval = 0.28
        static let morphCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.08, 0.36, 1.0)
        static let enterDuration: TimeInterval = 0.18
        static let crossfadeDuration: TimeInterval = 0.14
        /// The draw starts before the bars arrive, so that the notice is easy to read early.
        static let drawDelay: TimeInterval = 0.12
        static let cancelDismissDuration: TimeInterval = 0.18
        static let cancelCurve = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
        static let noticeDismissDuration: TimeInterval = 0.16
        static let popKey = "dictation.pop"
        static let dismissKey = "dictation.dismiss"
        static let pictureName = "dictation.outgoing"
    }

    fileprivate enum Part: CaseIterable {
        case mark, checkmark, meter, meterLabel, message, switchButton
    }

    /// What the pill shows for one presentation.
    fileprivate struct Look {
        enum Content {
            case working(polishing: Bool)
            case meter(level: Float, warning: Bool, label: String?)
            case pasted
            case message(String, canSwitchMicrophone: Bool = false)

            var phaseTag: Int {
                switch self {
                case .meter: 1
                case .working(polishing: false): 2
                case .working(polishing: true): 3
                case .pasted: 4
                case .message: 5
                }
            }

            /// The visible parts, each with its text. A part with the same text in two looks does not crossfade.
            var parts: [Part: String] {
                switch self {
                case .working:
                    return [.meter: ""]
                case .meter(_, _, let label):
                    var parts: [Part: String] = [.meter: ""]
                    parts[.meterLabel] = label
                    return parts
                case .pasted:
                    return [.checkmark: "", .message: "Pasted"]
                case .message(let text, let canSwitchMicrophone):
                    return canSwitchMicrophone ? [.message: text, .switchButton: ""] : [.message: text]
                }
            }

            func hasSameLayout(as other: Content) -> Bool {
                phaseTag == other.phaseTag && parts == other.parts
            }

            var isActiveDictation: Bool {
                switch self {
                case .meter, .working: true
                case .pasted, .message: false
                }
            }

            var rimMode: DictationAuroraRimView.Mode {
                switch self {
                case .meter(let level, let warning, _): .aurora(level: level, warning: warning)
                case .pasted: .pasted
                case .working, .message: .hidden
                }
            }

            var isPolishing: Bool {
                if case .working(let polishing) = self { return polishing }
                return false
            }
        }

        let symbol: String
        let accessibilityLabel: String
        let content: Content
        var symbolColor = NSColor.labelColor

        var parts: [Part: String] {
            var parts = content.parts
            // The mark has no text here, because a new symbol replaces the old one inside the same view.
            if parts[.checkmark] == nil { parts[.mark] = "" }
            return parts
        }

        var isInteractive: Bool {
            if case .message(_, let canSwitch) = content { return canSwitch }
            return false
        }
    }

    typealias MorphRunner = @MainActor (_ panel: DictationPanel, _ target: NSRect) -> Void

    let meter = DictationWaveformView()
    let auroraRim = DictationAuroraRimView(pillInset: Layout.haloInset, cornerRadius: Layout.cornerRadius)
    let shimmer = DictationShimmerView()
    let checkmark = DictationCheckmarkView()
    lazy var switchButton = MeetingPanelButton(target: self, action: #selector(switchClicked))
    private let mark = NSImageView()
    private let meterLabel = NSTextField.makeLabel(size: NSFont.smallSystemFontSize, color: .secondaryLabelColor)
    private let message = NSTextField.makeLabel(size: 13)
    private let pill = NSView()
    private let contentArea = NSLayoutGuide()
    private lazy var meterLabelTrailing = meterLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentArea.trailingAnchor)
    private lazy var messageTrailingContent = message.trailingAnchor.constraint(lessThanOrEqualTo: contentArea.trailingAnchor)
    private lazy var messageTrailingAction = message.trailingAnchor.constraint(lessThanOrEqualTo: switchButton.leadingAnchor, constant: -Layout.gap)
    private let screenFrame: @MainActor () -> NSRect?
    private let reduceTransparency: () -> Bool
    private let reduceMotion: () -> Bool
    private let runMorph: MorphRunner
    private let presentMenu: (NSMenu, NSView) -> Void
    private var solid: Bool?
    private var presentation = DictationPresentation.disabled
    /// The look in the views. It stays during a dismiss, when `presentation` has no look.
    private var renderedLook: Look?
    /// Where the pill is or moves to. During a morph, `frame` is a value on the way.
    private var targetFrame = NSRect.zero
    private var displayObserver: NSObjectProtocol?
    private var dismissGeneration: UInt64 = 0
    private(set) var isDismissing = false
    private(set) var lastDismissWasCancel = false
    private(set) var stateSymbol = ""

    var microphoneMenuItems: (AnyObject, Selector) -> [NSMenuItem] = { _, _ in [] }
    var onMicrophoneMenuWillOpen: (() -> Void)?
    var onMicrophoneMenuDidClose: (() -> Void)?
    var onSelectMicrophone: ((DictationInputDevice?) -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(screenFrame: @escaping @MainActor () -> NSRect? = DictationPanel.focusedScreenFrame,
         reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
         reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         runMorph: @escaping MorphRunner = DictationPanel.defaultMorphRunner,
         presentMenu: @escaping (NSMenu, NSView) -> Void = { menu, anchor in
             _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
         }) {
        self.runMorph = runMorph
        self.screenFrame = screenFrame
        self.reduceTransparency = reduceTransparency
        self.reduceMotion = reduceMotion
        self.presentMenu = presentMenu
        super.init(contentRect: NSRect(x: 0, y: 0, width: Layout.meterWidth.lowerBound + Layout.haloInset * 2,
                                       height: Layout.pillHeight + Layout.haloInset * 2))
        targetFrame = frame
        // WindowServer traces the blurred Aurora halo's faint alpha edge into a dark rim if window shadow is on.
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        pill.wantsLayer = true
        // The picture of an old, wider message must not show outside a narrower pill.
        pill.clipsToBounds = true
        pill.layer?.cornerRadius = Layout.cornerRadius
        message.lineBreakMode = .byTruncatingTail
        // A label that resists compression would make the window jump to its full width in the middle of a morph.
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        meterLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        switchButton.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        switchButton.imagePosition = .imageTrailing
        switchButton.contentTintColor = .labelColor
        switchButton.attributedTitle = NSAttributedString(string: "Switch", attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ])
        switchButton.setAccessibilityLabel("Switch dictation microphone")
        switchButton.toolTip = "Choose a different microphone for dictation"
        switchButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        switchButton.setContentHuggingPriority(.required, for: .horizontal)
        for view in [shimmer, mark, checkmark, meter, meterLabel, message, switchButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.wantsLayer = true
            pill.addSubview(view)
        }
        // The pill's label already holds this text for VoiceOver.
        meterLabel.setAccessibilityElement(false)
        message.setAccessibilityElement(false)
        checkmark.setAccessibilityElement(false)
        pill.addLayoutGuide(contentArea)
        NSLayoutConstraint.activate([
            shimmer.topAnchor.constraint(equalTo: pill.topAnchor),
            shimmer.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
            shimmer.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            shimmer.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
            mark.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: Layout.inset),
            mark.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: Layout.markSize),
            mark.heightAnchor.constraint(equalToConstant: Layout.markSize),
            checkmark.leadingAnchor.constraint(equalTo: mark.leadingAnchor),
            checkmark.topAnchor.constraint(equalTo: mark.topAnchor),
            checkmark.widthAnchor.constraint(equalTo: mark.widthAnchor),
            checkmark.heightAnchor.constraint(equalTo: mark.heightAnchor),
            contentArea.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: Layout.gap),
            contentArea.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -Layout.inset),
            meter.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            meter.widthAnchor.constraint(equalToConstant: DictationWaveformView.clusterWidth),
            meter.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            meterLabel.leadingAnchor.constraint(equalTo: meter.trailingAnchor, constant: Layout.meterToNameGap),
            meterLabel.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            message.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            messageTrailingContent,
            message.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            switchButton.trailingAnchor.constraint(equalTo: pill.trailingAnchor,
                                                   constant: -MeetingControlsPanel.Layout.pillTrailing),
            switchButton.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
        ])
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDisplayOptions() }
        }
    }

    isolated deinit {
        if let displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayObserver) }
    }

    func show(_ state: DictationPresentation) {
        let previous = presentation
        let wasVisible = isVisible && !isDismissing
        let startsListening = state.isHeld && !previous.isHeld
        presentation = state

        guard let look = state.look else {
            dismiss(from: previous, to: state, wasVisible: wasVisible)
            return
        }

        let reduced = reduceMotion()
        if wasVisible, !startsListening, let renderedLook, renderedLook.content.hasSameLayout(as: look.content) {
            update(to: look, reducedMotion: reduced)
            return
        }

        let wasOnScreen = isVisible
        // `render` can replace the content view, and the scale on screen goes away with its layer.
        let onScreenTransform = contentView?.layer.map { ($0.presentation() ?? $0).transform }
        let targetWidth = render(look, crossfades: wasOnScreen && !reduced, reducedMotion: reduced) + Layout.haloInset * 2
        let oldTarget = targetFrame
        var bottomCenter = NSPoint(x: oldTarget.midX, y: oldTarget.minY)
        if !wasVisible || startsListening, let screen = screenFrame() {
            bottomCenter = NSPoint(x: screen.midX, y: screen.minY + 24)
        }
        targetFrame = NSRect(x: bottomCenter.x - targetWidth / 2, y: bottomCenter.y,
                             width: targetWidth, height: oldTarget.height)
        let staysInPlace = abs(targetFrame.midX - oldTarget.midX) < 0.5 && abs(targetFrame.minY - oldTarget.minY) < 0.5
        if reduced || !wasOnScreen || !staysInPlace {
            setFrameImmediately(targetFrame)
        } else if abs(targetWidth - oldTarget.width) > 0.5 {
            runMorph(self, targetFrame)
        }

        if reduced {
            cancelPendingDismiss()
            settleEntrance()
            orderFrontRegardless()
        } else if !wasOnScreen {
            settleEntrance()
            setAlphaImmediately(0)
            orderFrontRegardless()
            fadeIn(duration: Animation.enterDuration, timingFunction: Motion.easeOut)
            if let hostLayer = contentView?.layer {
                playSpringPop(from: hostLayer.scaledAboutCenter(0.90, size: targetFrame.size).caTransform3DValue)
            }
        } else {
            if isDismissing {
                cancelPendingDismiss()
                fadeIn(duration: Animation.enterDuration, timingFunction: Motion.easeOut)
                if let onScreenTransform { playSpringPop(from: onScreenTransform) }
            }
            orderFrontRegardless()
        }
    }

    /// Changes only what a new level can change. A level arrives every 0.1 s, so this must not touch an entrance or
    /// a width morph that still runs.
    private func update(to look: Look, reducedMotion reduced: Bool, advancePhase: Bool = true) {
        applyMaterial()
        showMark(of: look, replacesSymbol: !reduced)
        showBars(of: look, reducedMotion: reduced, advancePhase: advancePhase)
        if reduced { checkmark.animateIn(reducedMotion: true) }
        showEffects(of: look, reducedMotion: reduced)
        renderedLook = look
    }

    /// Goes through a zero-duration animation for the same reason as `setAlphaImmediately`.
    private func setFrameImmediately(_ target: NSRect) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            animator().setFrame(target, display: false)
        }
        setFrame(target, display: false)
    }

    private static func defaultMorphRunner(panel: DictationPanel, target: NSRect) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Animation.morphDuration
            context.timingFunction = Animation.morphCurve
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(target, display: true)
        }
    }

    private func refreshDisplayOptions() {
        let reduced = reduceMotion()
        guard let look = presentation.look else {
            if isDismissing && reduced { hideNow() }
            return
        }
        update(to: look, reducedMotion: reduced, advancePhase: false)
        if reduced {
            setFrameImmediately(targetFrame)
            settleEntrance()
            settleCrossfade()
        }
    }

    private func render(_ look: Look, crossfades: Bool, reducedMotion reduced: Bool) -> CGFloat {
        ignoresMouseEvents = !look.isInteractive
        let oldParts = renderedLook?.parts ?? [:]
        let changed = Part.allCases.filter { oldParts[$0] != look.parts[$0] }
        renderedLook = look
        // The pictures need the old layout, and a move to a new content view comes before every new animation.
        if crossfades { changed.forEach(fadeOutPicture) }
        applyMaterial()
        showMark(of: look, replacesSymbol: crossfades && oldParts[.mark] != nil && look.parts[.mark] != nil)
        let width = lay(out: look)
        let gathers = crossfades && look.parts[.checkmark] != nil && meter.isShown
        if gathers {
            meter.setMode(.gathered(x: -(Layout.gap + Layout.markSize / 2)), reducedMotion: false)
        } else {
            showBars(of: look, reducedMotion: reduced)
        }
        if crossfades {
            let delay = gathers ? Animation.drawDelay : 0
            for part in changed where look.parts[part] != nil && !(view(for: part) is DictationFadingView) {
                view(for: part).layer?.animate("opacity", from: 0, duration: Animation.crossfadeDuration, delay: delay)
            }
            // The checkmark draws itself in, so it needs no fade.
            checkmark.setShown(look.parts[.checkmark] != nil,
                               fadeDuration: look.parts[.checkmark] != nil ? 0 : Animation.crossfadeDuration)
            if gathers {
                // Ease in, so that the bars stay visible until they are close to the checkmark.
                meter.setShown(false, fadeDuration: DictationWaveformView.gatherDuration,
                               timing: CAMediaTimingFunction(name: .easeIn))
            } else {
                meter.setShown(look.parts[.meter] != nil, fadeDuration: Animation.crossfadeDuration)
            }
        } else {
            settleCrossfade()
        }
        if look.parts[.checkmark] != nil, reduced || !crossfades || changed.contains(.checkmark) {
            checkmark.animateIn(reducedMotion: reduced, delay: gathers ? Animation.drawDelay : 0)
        }
        showEffects(of: look, reducedMotion: reduced)
        return width
    }

    private func showMark(of look: Look, replacesSymbol: Bool) {
        // A level update sends the same symbol ten times a second, and a new image would cut a transition that runs.
        if stateSymbol != look.symbol, let image = NSImage(systemSymbolName: look.symbol, accessibilityDescription: nil) {
            if replacesSymbol {
                mark.setSymbolImage(image, contentTransition: .replace)
            } else {
                mark.image = image
            }
        }
        stateSymbol = look.symbol
        mark.contentTintColor = look.symbolColor
        mark.setAccessibilityLabel(look.accessibilityLabel)
        pill.setAccessibilityLabel(look.accessibilityLabel)
    }

    private func showBars(of look: Look, reducedMotion reduced: Bool, advancePhase: Bool = true) {
        switch look.content {
        case .meter(let level, let warning, _):
            meter.setLevel(level, warning: warning, reducedMotion: reduced, advancePhase: advancePhase)
        case .working(let polishing):
            meter.setMode(reduced ? .still : .wave(polishing ? .polishing : .transcribing), reducedMotion: reduced)
        case .pasted, .message:
            settleBars(reducedMotion: reduced)
        }
    }

    /// Bars that already go away keep their movement, for example into the checkmark.
    private func settleBars(reducedMotion reduced: Bool) {
        if meter.isShown || reduced { meter.setMode(.still, reducedMotion: reduced) }
    }

    private func showEffects(of look: Look, reducedMotion reduced: Bool) {
        auroraRim.setMode(look.content.rimMode, reducedMotion: reduced)
        shimmer.setActive(look.content.isPolishing, reducedMotion: reduced)
    }

    private func view(for part: Part) -> NSView {
        switch part {
        case .mark: mark
        case .checkmark: checkmark
        case .meter: meter
        case .meterLabel: meterLabel
        case .message: message
        case .switchButton: switchButton
        }
    }

    /// Leaves a picture of the part that fades out, so that the view can change at once.
    private func fadeOutPicture(of part: Part) {
        let view = view(for: part)
        guard !(view is DictationFadingView) else { return }
        let onScreen = view.layer?.presentation()?.opacity ?? 1
        guard let picture = view.coveringPicture() else { return }
        picture.name = Animation.pictureName
        Motion.withoutAnimation {
            CATransaction.setCompletionBlock { [weak picture] in picture?.removeFromSuperlayer() }
            picture.opacity = 0
            picture.animate("opacity", from: onScreen, duration: Animation.crossfadeDuration)
        }
    }

    private func settleCrossfade() {
        for picture in pill.layer?.sublayers ?? [] where picture.name == Animation.pictureName {
            picture.removeFromSuperlayer()
        }
        for part in Part.allCases { view(for: part).layer?.removeMotion() }
        meter.setShown(renderedLook?.parts[.meter] != nil, fadeDuration: 0)
        checkmark.setShown(renderedLook?.parts[.checkmark] != nil, fadeDuration: 0)
    }

    /// Shows only the views of this look, sets their constraints, and returns the pill width.
    private func lay(out look: Look) -> CGFloat {
        for part in Part.allCases where !(view(for: part) is DictationFadingView) {
            view(for: part).isHidden = look.parts[part] == nil
        }
        // A hidden label still sets a minimum window width from its text, so it must hold none.
        meterLabel.stringValue = look.parts[.meterLabel] ?? ""
        message.stringValue = look.parts[.message] ?? ""
        // Hidden views keep their constraints. This one would hold the pill at the meter width, so AppKit would
        // widen a narrower pill to the right a moment later.
        meterLabelTrailing.isActive = look.parts[.meterLabel] != nil
        messageTrailingAction.isActive = false
        messageTrailingContent.isActive = true
        switch look.content {
        case .working:
            return Layout.aroundContent + DictationWaveformView.clusterWidth
        case .meter(_, _, let label):
            guard label != nil else { return Layout.meterWidth.lowerBound }
            let width = Layout.aroundContent + DictationWaveformView.clusterWidth + Layout.meterToNameGap
                + ceil(meterLabel.intrinsicContentSize.width)
            return min(max(width, Layout.meterWidth.lowerBound), Layout.meterWidth.upperBound)
        case .pasted, .message(_, canSwitchMicrophone: false):
            return min(Layout.aroundContent + ceil(message.intrinsicContentSize.width), Layout.messageMaxWidth)
        case .message(_, canSwitchMicrophone: true):
            messageTrailingContent.isActive = false
            messageTrailingAction.isActive = true
            let buttonWidth = ceil(switchButton.intrinsicContentSize.width)
            let width = Layout.inset + Layout.markSize + Layout.gap
                + ceil(message.intrinsicContentSize.width) + Layout.gap
                + buttonWidth + MeetingControlsPanel.Layout.pillTrailing
            return min(width, Layout.messageMaxWidth)
        }
    }

    private func dismiss(from previous: DictationPresentation, to next: DictationPresentation, wasVisible: Bool) {
        ignoresMouseEvents = true
        let reduced = reduceMotion()
        settleBars(reducedMotion: reduced)
        auroraRim.setMode(.hidden, reducedMotion: reduced)
        shimmer.setActive(false, reducedMotion: reduced)

        let isCancel = (previous.look?.content.isActiveDictation == true) && next == .idle
        guard wasVisible, !reduced, next != .disabled else {
            lastDismissWasCancel = isCancel
            hideNow()
            return
        }

        dismissGeneration &+= 1
        let generation = dismissGeneration
        isDismissing = true
        lastDismissWasCancel = isCancel
        let duration = isCancel ? Animation.cancelDismissDuration : Animation.noticeDismissDuration

        if isCancel, let hostLayer = contentView?.layer {
            let onScreen = (hostLayer.presentation() ?? hostLayer).transform
            let shrunk = hostLayer.scaledAboutCenter(0.82, size: frame.size)
            hostLayer.removeAnimation(forKey: Animation.popKey)
            Motion.withoutAnimation { hostLayer.transform = shrunk.caTransform3DValue }
            let scale = CABasicAnimation(keyPath: "transform")
            scale.fromValue = NSValue(caTransform3D: onScreen)
            scale.toValue = shrunk
            scale.duration = duration
            scale.timingFunction = Animation.cancelCurve
            hostLayer.add(scale, forKey: Animation.dismissKey)
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = isCancel ? Animation.cancelCurve : Motion.easeOut
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dismissGeneration == generation else { return }
                self.hideNow()
            }
        })
    }

    private func hideNow() {
        cancelPendingDismiss()
        orderOut(nil)
        settleEntrance()
        settleCrossfade()
    }

    private func cancelPendingDismiss() {
        dismissGeneration &+= 1
        isDismissing = false
    }

    private func settleEntrance() {
        setAlphaImmediately(1)
        resetScale()
    }

    private func resetScale() {
        guard let hostLayer = contentView?.layer else { return }
        hostLayer.removeAnimation(forKey: Animation.dismissKey)
        hostLayer.removeAnimation(forKey: Animation.popKey)
        Motion.withoutAnimation { hostLayer.transform = CATransform3DIdentity }
    }

    private func playSpringPop(from start: CATransform3D) {
        resetScale()
        guard let hostLayer = contentView?.layer else { return }
        let pop = CASpringAnimation(keyPath: "transform")
        pop.fromValue = NSValue(caTransform3D: start)
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        pop.mass = 0.7
        pop.stiffness = 380
        pop.damping = 20
        pop.duration = pop.settlingDuration
        // When a window goes out and comes back soon, its layer animations start again about 0.25 s after it went out
        // (seen on macOS 27.3). An animation with its own begin time does not play twice.
        pop.beginTime = hostLayer.convertTime(CACurrentMediaTime(), from: nil)
        pop.fillMode = .backwards
        hostLayer.add(pop, forKey: Animation.popKey)
    }

    private func buildMicrophoneMenu() -> NSMenu {
        let menu = NSMenu(title: "Microphone")
        menu.autoenablesItems = false
        for item in microphoneMenuItems(self, #selector(chooseMicrophone(_:))) {
            menu.addItem(item)
        }
        return menu
    }

    @objc private func switchClicked() {
        onMicrophoneMenuWillOpen?()
        let menu = buildMicrophoneMenu()
        presentMenu(menu, switchButton)
        onMicrophoneMenuDidClose?()
    }

    @objc private func chooseMicrophone(_ item: NSMenuItem) {
        guard let option = DictationMicrophoneOption(menuItem: item) else { return }
        onSelectMicrophone?(option.device)
    }

    private func applyMaterial() {
        let reduced = reduceTransparency()
        guard solid != reduced else { return }
        solid = reduced
        pill.removeFromSuperview()
        auroraRim.removeFromSuperview()

        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.layer?.masksToBounds = false
        root.autoresizingMask = [.width, .height]

        let background: NSView
        if reduced {
            background = MeetingPanelFill(color: MeetingControlsPanel.Colors.solid,
                                          radius: Layout.cornerRadius)
            SettingsLayout.fill(pill, in: background)
        } else {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = Layout.cornerRadius
            glass.contentView = pill
            background = glass
        }
        background.wantsLayer = true
        background.translatesAutoresizingMaskIntoConstraints = false
        auroraRim.translatesAutoresizingMaskIntoConstraints = false
        // Place the blurred Aurora halo behind the glass pill so it glows outward without clipping.
        root.addSubview(auroraRim)
        root.addSubview(background)
        NSLayoutConstraint.activate([
            auroraRim.topAnchor.constraint(equalTo: root.topAnchor),
            auroraRim.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            auroraRim.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            auroraRim.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            background.topAnchor.constraint(equalTo: root.topAnchor, constant: Layout.haloInset),
            background.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Layout.haloInset),
            background.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Layout.haloInset),
            background.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Layout.haloInset),
        ])
        contentView = root
    }

    static func focusedScreenFrame() -> NSRect? {
        let screens = NSScreen.screens
        // The pill appears at press time, so it waits less for a slow app than tiling does.
        guard AccessibilityTrust.current() == .wholeMac,
              let window = AccessibilityWindowControl(messagingTimeout: 0.1).focusedWindow(),
              let index = ScreenCoordinates.bestScreenIndex(for: window.frame, screenFrames: screens.map(\.frame)) else {
            return NSScreen.main?.visibleFrame ?? screens.first?.visibleFrame
        }
        return screens[index].visibleFrame
    }
}

private extension DictationPresentation {
    var isHeld: Bool {
        switch self {
        case .startingMicrophone, .listening: true
        default: false
        }
    }

    /// Nil when the panel is hidden.
    var look: DictationPanel.Look? {
        switch self {
        case .disabled, .idle, .loading: return nil
        case .downloadingModel:
            return .init(symbol: "arrow.down.circle", accessibilityLabel: "Downloading the speech model",
                         content: .message("Downloading the speech model…"))
        case .preparingModel:
            return .init(symbol: "hourglass", accessibilityLabel: "Preparing dictation", content: .message("Preparing dictation…"))
        case .startingMicrophone:
            return .init(symbol: "mic.fill", accessibilityLabel: "Starting microphone",
                         content: .meter(level: 0, warning: false, label: "Starting microphone…"),
                         symbolColor: .secondaryLabelColor)
        case .listening(let level, let warning, let microphone):
            let listening = microphone.map { "Dictation listening on \($0)" } ?? "Dictation listening"
            let tint: NSColor = warning
                ? .systemOrange
                : (level > 0.05 ? NSColor(srgbRed: 0.36, green: 0.89, blue: 0.78, alpha: 1) : .secondaryLabelColor)
            return .init(symbol: warning ? "exclamationmark.triangle" : "mic.fill",
                         accessibilityLabel: warning ? "\(listening), ten seconds remaining" : listening,
                         content: .meter(level: level, warning: warning, label: warning ? "10 s left" : microphone),
                         symbolColor: tint)
        case .transcribing: return .init(symbol: "waveform", accessibilityLabel: "Transcribing dictation", content: .working(polishing: false))
        case .polishing: return .init(symbol: "sparkles", accessibilityLabel: "Polishing dictation", content: .working(polishing: true))
        case .pasted:
            return .init(symbol: "checkmark.circle.fill", accessibilityLabel: "Dictation pasted",
                         content: .pasted, symbolColor: .systemGreen)
        case .unpolished:
            return .init(symbol: "exclamationmark.triangle", accessibilityLabel: "Dictation pasted without polish",
                         content: .message("Pasted without polish"))
        case .keyRejected(let provider):
            let reason = "\(provider.title) did not accept the key"
            return .init(symbol: "exclamationmark.triangle", accessibilityLabel: "Dictation pasted without polish. \(reason)",
                         content: .message(reason))
        case .focusChanged:
            return .init(symbol: "hand.raised", accessibilityLabel: "Dictation not pasted because the focus changed",
                         content: .message("Not pasted: the focus changed"))
        case .noSpeech(let microphone, let canSwitchMicrophone):
            return .init(symbol: "mic.slash",
                         accessibilityLabel: microphone.map { "No speech from \($0)" } ?? "No speech",
                         content: .message(microphone.map { "No speech · \($0)" } ?? "No speech",
                                           canSwitchMicrophone: canSwitchMicrophone))
        case .microphoneSwitched(let name):
            return .init(symbol: "mic.fill",
                         accessibilityLabel: "Dictation microphone switched to \(name)",
                         content: .message("Using \(name)"))
        case .stillWorking:
            return .init(symbol: "hourglass", accessibilityLabel: "Still working on the last dictation", content: .message("Still working…"))
        case .error(let problem):
            return .init(symbol: "xmark.octagon", accessibilityLabel: "Dictation problem. \(problem.message)",
                         content: .message(problem.message), symbolColor: .systemRed)
        }
    }
}

#if DEBUG
extension DictationPanel {
    static func preview(_ state: DictationPresentation, reduceTransparency: Bool = false) -> NSViewController {
        let panel = DictationPanel(screenFrame: { nil }, reduceTransparency: { reduceTransparency }, reduceMotion: { false })
        if let look = state.look {
            let width = panel.render(look, crossfades: false, reducedMotion: false) + Layout.haloInset * 2
            panel.setFrame(NSRect(x: 0, y: 0, width: width, height: panel.frame.height), display: false)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        return AppKitPreview.host(contentOf: panel)
    }
}
#endif
