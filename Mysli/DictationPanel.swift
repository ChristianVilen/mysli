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
        static let spinnerWidth: CGFloat = 96
        static let meterWidth: ClosedRange<CGFloat> = 136...340
        static let messageMaxWidth: CGFloat = 460
    }

    private enum Animation {
        static let morphDuration: TimeInterval = 0.28
        static let morphCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.08, 0.36, 1.0)
        static let enterDuration: TimeInterval = 0.18
        static let cancelDismissDuration: TimeInterval = 0.18
        static let cancelCurve = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
        static let noticeDismissDuration: TimeInterval = 0.16
        static let popKey = "dictation.pop"
        static let dismissKey = "dictation.dismiss"
    }

    /// What the pill shows for one presentation.
    fileprivate struct Look {
        enum Content {
            case spinner(shimmer: Bool = false)
            case meter(level: Float, warning: Bool, label: String?)
            case pasted
            case message(String, canSwitchMicrophone: Bool = false)

            var phaseTag: Int {
                switch self {
                case .meter: 1
                case .spinner(false): 2
                case .spinner(true): 3
                case .pasted: 4
                case .message: 5
                }
            }

            var isActiveDictation: Bool {
                switch self {
                case .meter, .spinner: true
                case .pasted, .message: false
                }
            }

            var rimMode: DictationAuroraRimView.Mode {
                switch self {
                case .meter(let level, let warning, _): .aurora(level: level, warning: warning)
                case .pasted: .pasted
                case .spinner, .message: .hidden
                }
            }

            var isPolishing: Bool {
                if case .spinner(let shimmer) = self { return shimmer }
                return false
            }
        }

        let symbol: String
        let accessibilityLabel: String
        let content: Content
        var symbolColor = NSColor.labelColor

        var isInteractive: Bool {
            if case .message(_, let canSwitch) = content { return canSwitch }
            return false
        }
    }

    let meter = DictationWaveformView()
    let auroraRim = DictationAuroraRimView(pillInset: Layout.haloInset, cornerRadius: Layout.cornerRadius)
    let shimmer = DictationShimmerView()
    let checkmark = DictationCheckmarkView()
    lazy var switchButton = MeetingPanelButton(target: self, action: #selector(switchClicked))
    private let mark = NSImageView()
    private let progress = NSProgressIndicator()
    private let meterLabel = NSTextField.makeLabel(size: NSFont.smallSystemFontSize, color: .secondaryLabelColor)
    private let message = NSTextField.makeLabel(size: 13)
    private let pill = NSView()
    private let contentArea = NSLayoutGuide()
    private lazy var messageTrailingContent = message.trailingAnchor.constraint(lessThanOrEqualTo: contentArea.trailingAnchor)
    private lazy var messageTrailingAction = message.trailingAnchor.constraint(lessThanOrEqualTo: switchButton.leadingAnchor, constant: -Layout.gap)
    private let screenFrame: @MainActor () -> NSRect?
    private let reduceTransparency: () -> Bool
    private let reduceMotion: () -> Bool
    private let presentMenu: (NSMenu, NSView) -> Void
    private var solid: Bool?
    private var presentation = DictationPresentation.disabled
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
         presentMenu: @escaping (NSMenu, NSView) -> Void = { menu, anchor in
             _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
         }) {
        self.screenFrame = screenFrame
        self.reduceTransparency = reduceTransparency
        self.reduceMotion = reduceMotion
        self.presentMenu = presentMenu
        super.init(contentRect: NSRect(x: 0, y: 0, width: Layout.meterWidth.lowerBound + Layout.haloInset * 2,
                                       height: Layout.pillHeight + Layout.haloInset * 2))
        // WindowServer traces the blurred Aurora halo's faint alpha edge into a dark rim if window shadow is on.
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        pill.wantsLayer = true
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = true
        message.lineBreakMode = .byTruncatingTail
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        for view in [shimmer, mark, checkmark, meter, progress, meterLabel, message, switchButton] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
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
            meterLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentArea.trailingAnchor),
            meterLabel.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            message.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            messageTrailingContent,
            message.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            switchButton.trailingAnchor.constraint(equalTo: pill.trailingAnchor,
                                                   constant: -MeetingControlsPanel.Layout.pillTrailing),
            switchButton.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            progress.centerXAnchor.constraint(equalTo: contentArea.centerXAnchor),
            progress.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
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

        cancelPendingDismiss()
        let reduced = reduceMotion()
        let phaseChanged = previous.look?.content.phaseTag != look.content.phaseTag
        let oldWidth = frame.width
        let targetWidth = render(look, reducedMotion: reduced, animateEntry: phaseChanged || !wasVisible) + Layout.haloInset * 2
        let reposition = (!wasVisible || startsListening)
        let origin: NSPoint
        if reposition, let screen = screenFrame() {
            origin = NSPoint(x: screen.midX - targetWidth / 2, y: screen.minY + 24)
        } else {
            origin = NSPoint(x: frame.midX - targetWidth / 2, y: frame.minY)
        }
        let targetFrame = NSRect(origin: origin, size: NSSize(width: targetWidth, height: frame.height))

        if wasVisible && !reposition && !reduced && abs(targetWidth - oldWidth) > 0.5 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Animation.morphDuration
                context.timingFunction = Animation.morphCurve
                context.allowsImplicitAnimation = true
                animator().setFrame(targetFrame, display: true)
            }
        } else {
            setFrame(targetFrame, display: false)
        }

        if wasVisible && phaseChanged {
            pill.layer?.animate("opacity", from: Float(0.35), duration: reduced ? Motion.quick : 0.16)
        }

        if !wasVisible {
            if reduced {
                setAlphaImmediately(1)
                orderFrontRegardless()
            } else {
                setAlphaImmediately(0)
                orderFrontRegardless()
                fadeIn(duration: Animation.enterDuration, timingFunction: Motion.easeOut)
                playSpringPop(fromScale: 0.90, size: targetFrame.size)
            }
        } else {
            orderFrontRegardless()
            if case .pasted = look.content, phaseChanged, !reduced {
                playSpringPop(fromScale: 0.92, size: targetFrame.size)
            }
        }
    }

    private func refreshDisplayOptions() {
        let reduced = reduceMotion()
        guard let look = presentation.look else {
            if isDismissing && reduced {
                cancelPendingDismiss()
                orderOut(nil)
            }
            return
        }
        applyMaterial()
        auroraRim.setMode(look.content.rimMode, reducedMotion: reduced)
        shimmer.setActive(look.content.isPolishing, reducedMotion: reduced)
        if case .meter(let level, let warning, _) = look.content {
            meter.setLevel(level, warning: warning, reducedMotion: reduced, advancePhase: false)
        }
        if progress.isHidden || reduced { progress.stopAnimation(nil) }
        else { progress.startAnimation(nil) }
    }

    private func render(_ look: Look, reducedMotion reduced: Bool, animateEntry: Bool) -> CGFloat {
        ignoresMouseEvents = !look.isInteractive
        stateSymbol = look.symbol
        mark.image = NSImage(systemSymbolName: look.symbol, accessibilityDescription: look.accessibilityLabel)
        mark.contentTintColor = look.symbolColor
        pill.setAccessibilityLabel(look.accessibilityLabel)
        let width = lay(out: look.content, reducedMotion: reduced, animateEntry: animateEntry)
        if progress.isHidden || reduced { progress.stopAnimation(nil) }
        else { progress.startAnimation(nil) }
        auroraRim.setMode(look.content.rimMode, reducedMotion: reduced)
        shimmer.setActive(look.content.isPolishing, reducedMotion: reduced)
        applyMaterial()
        return width
    }

    /// Shows only the views of this content, sets their constraints, and returns the pill width.
    private func lay(out content: Look.Content, reducedMotion reduced: Bool, animateEntry: Bool) -> CGFloat {
        for view in [meter, progress, meterLabel, message, switchButton, checkmark] as [NSView] {
            view.isHidden = true
        }
        mark.isHidden = false
        // A hidden label still sets a minimum window width from its text, so it must hold none.
        meterLabel.stringValue = ""
        message.stringValue = ""
        messageTrailingAction.isActive = false
        messageTrailingContent.isActive = true
        switch content {
        case .spinner:
            progress.isHidden = false
            return Layout.spinnerWidth
        case .meter(let level, let warning, let label):
            meter.isHidden = false
            meter.setLevel(level, warning: warning, reducedMotion: reduced)
            guard let label else { return Layout.meterWidth.lowerBound }
            meterLabel.stringValue = label
            meterLabel.isHidden = false
            let width = Layout.aroundContent + DictationWaveformView.clusterWidth + Layout.meterToNameGap
                + ceil(meterLabel.intrinsicContentSize.width)
            return min(max(width, Layout.meterWidth.lowerBound), Layout.meterWidth.upperBound)
        case .pasted:
            mark.isHidden = true
            checkmark.isHidden = false
            if animateEntry || reduced {
                checkmark.animateIn(reducedMotion: reduced)
            }
            message.stringValue = "Pasted"
            message.isHidden = false
            return min(Layout.aroundContent + ceil(message.intrinsicContentSize.width), Layout.messageMaxWidth)
        case .message(let text, let canSwitchMicrophone):
            message.stringValue = text
            message.isHidden = false
            guard canSwitchMicrophone else {
                return min(Layout.aroundContent + ceil(message.intrinsicContentSize.width), Layout.messageMaxWidth)
            }
            switchButton.isHidden = false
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
        progress.stopAnimation(nil)
        let reduced = reduceMotion()
        auroraRim.setMode(.hidden, reducedMotion: reduced)
        shimmer.setActive(false, reducedMotion: reduced)

        let isCancel = (previous.look?.content.isActiveDictation == true) && next == .idle
        guard wasVisible, !reduced, next != .disabled else {
            cancelPendingDismiss()
            lastDismissWasCancel = isCancel
            orderOut(nil)
            return
        }

        dismissGeneration &+= 1
        let generation = dismissGeneration
        isDismissing = true
        lastDismissWasCancel = isCancel
        let duration = isCancel ? Animation.cancelDismissDuration : Animation.noticeDismissDuration

        if isCancel, let hostLayer = contentView?.layer {
            let shrunk = hostLayer.scaledAboutCenter(0.82, size: frame.size)
            Motion.withoutAnimation { hostLayer.transform = shrunk.caTransform3DValue }
            let scale = CABasicAnimation(keyPath: "transform")
            scale.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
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
                self.isDismissing = false
                self.orderOut(nil)
                self.resetPresentationLayer()
            }
        })
    }

    private func cancelPendingDismiss() {
        dismissGeneration &+= 1
        isDismissing = false
        resetPresentationLayer()
    }

    private func resetPresentationLayer() {
        setAlphaImmediately(1)
        guard let hostLayer = contentView?.layer else { return }
        hostLayer.removeAnimation(forKey: Animation.dismissKey)
        hostLayer.removeAnimation(forKey: Animation.popKey)
        Motion.withoutAnimation { hostLayer.transform = CATransform3DIdentity }
    }

    private func playSpringPop(fromScale: CGFloat, size: CGSize) {
        guard let hostLayer = contentView?.layer else { return }
        let pop = CASpringAnimation(keyPath: "transform")
        pop.fromValue = hostLayer.scaledAboutCenter(fromScale, size: size)
        pop.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        pop.mass = 0.7
        pop.stiffness = 380
        pop.damping = 20
        pop.duration = pop.settlingDuration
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
        case .transcribing: return .init(symbol: "waveform", accessibilityLabel: "Transcribing dictation", content: .spinner())
        case .polishing: return .init(symbol: "sparkles", accessibilityLabel: "Polishing dictation", content: .spinner(shimmer: true))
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
            let width = panel.render(look, reducedMotion: false, animateEntry: true) + Layout.haloInset * 2
            panel.setFrame(NSRect(x: 0, y: 0, width: width, height: panel.frame.height), display: false)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        return AppKitPreview.host(contentOf: panel)
    }
}
#endif
