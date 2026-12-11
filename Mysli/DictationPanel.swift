import Cocoa
import ApplicationServices

@MainActor
final class DictationPanel: FloatingPanel {
    private enum Layout {
        static let inset: CGFloat = 16
        static let markSize: CGFloat = 18
        static let gap: CGFloat = 10
        /// The pill width without the content after the mark.
        static let aroundContent = inset + markSize + gap + inset
        static let spinnerWidth: CGFloat = 96
        static let meterWidth: ClosedRange<CGFloat> = 154...280
        static let messageMaxWidth: CGFloat = 380
        static let actionMessageMaxWidth: CGFloat = 460
        /// With a microphone name, the meter moves up and the name sits below it.
        static let meterLift: CGFloat = 7
        static let nameDrop: CGFloat = 8
    }

    /// What the pill shows for one presentation.
    fileprivate struct Look {
        enum Content {
            case spinner
            case meter(level: Float, microphone: String?)
            case message(String, canSwitchMicrophone: Bool = false)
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

    let meter = NSLevelIndicator()
    lazy var switchButton = MeetingPanelButton(target: self, action: #selector(switchClicked))
    private let mark = NSImageView()
    private let progress = NSProgressIndicator()
    private let microphoneName = NSTextField.makeLabel(size: NSFont.smallSystemFontSize, color: .secondaryLabelColor)
    private let message = NSTextField.makeLabel(size: 13)
    private let pill = NSView()
    private let contentArea = NSLayoutGuide()
    private lazy var meterCenter = meter.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
    private lazy var messageTrailingContent = message.trailingAnchor.constraint(lessThanOrEqualTo: contentArea.trailingAnchor)
    private lazy var messageTrailingAction = message.trailingAnchor.constraint(lessThanOrEqualTo: switchButton.leadingAnchor, constant: -Layout.gap)
    private let screenFrame: @MainActor () -> NSRect?
    private let reduceTransparency: () -> Bool
    private let reduceMotion: () -> Bool
    private let presentMenu: (NSMenu, NSView) -> Void
    private var solid: Bool?
    private var presentation = DictationPresentation.disabled
    private var displayObserver: NSObjectProtocol?
    private var didSelectMicrophone = false
    private(set) var stateSymbol = ""

    var microphoneMenuItems: () -> [NSMenuItem] = { [] }
    var onMicrophoneMenuWillOpen: (() -> Void)?
    var onMicrophoneMenuDidClose: ((Bool) -> Void)?
    var onSelectMicrophone: ((DictationMicrophoneOption) -> Void)?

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
        super.init(contentRect: NSRect(x: 0, y: 0, width: Layout.meterWidth.lowerBound,
                                       height: MeetingControlsPanel.Layout.pillHeight))
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        RecordingAudioMeterView.configure(meter, accessibilityLabel: "Dictation microphone level")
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
        for view in [mark, meter, progress, microphoneName, message, switchButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            pill.addSubview(view)
        }
        // The pill's label already holds this text for VoiceOver.
        microphoneName.setAccessibilityElement(false)
        message.setAccessibilityElement(false)
        pill.addLayoutGuide(contentArea)
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: Layout.inset),
            mark.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: Layout.markSize),
            mark.heightAnchor.constraint(equalToConstant: Layout.markSize),
            contentArea.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: Layout.gap),
            contentArea.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -Layout.inset),
            meter.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            meter.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
            meterCenter,
            microphoneName.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            microphoneName.trailingAnchor.constraint(lessThanOrEqualTo: contentArea.trailingAnchor),
            microphoneName.centerYAnchor.constraint(equalTo: pill.centerYAnchor, constant: Layout.nameDrop),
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
            MainActor.assumeIsolated { if let self { self.show(self.presentation) } }
        }
    }

    isolated deinit {
        if let displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayObserver) }
    }

    func show(_ state: DictationPresentation) {
        let startsListening: Bool
        if case .listening = state {
            if case .listening = presentation { startsListening = false }
            else { startsListening = true }
        } else { startsListening = false }
        presentation = state
        guard render(state) else {
            orderOut(nil)
            return
        }
        if (!isVisible || startsListening), let screen = screenFrame() {
            setFrameOrigin(NSPoint(x: screen.midX - frame.width / 2, y: screen.minY + 24))
        }
        orderFrontRegardless()
    }

    private func render(_ state: DictationPresentation) -> Bool {
        guard let look = state.look else {
            ignoresMouseEvents = true
            progress.stopAnimation(nil)
            return false
        }
        ignoresMouseEvents = !look.isInteractive
        stateSymbol = look.symbol
        mark.image = NSImage(systemSymbolName: look.symbol, accessibilityDescription: look.accessibilityLabel)
        mark.contentTintColor = look.symbolColor
        pill.setAccessibilityLabel(look.accessibilityLabel)
        let width = lay(out: look.content)
        setFrame(NSRect(x: frame.midX - width / 2, y: frame.minY, width: width, height: frame.height), display: false)
        if progress.isHidden || reduceMotion() { progress.stopAnimation(nil) }
        else { progress.startAnimation(nil) }
        applyMaterial()
        return true
    }

    /// Shows only the views of this content, sets their constraints, and returns the pill width.
    private func lay(out content: Look.Content) -> CGFloat {
        for view in [meter, progress, microphoneName, message, switchButton] as [NSView] { view.isHidden = true }
        // A hidden label still sets a minimum window width from its text, so it must hold none.
        microphoneName.stringValue = ""
        message.stringValue = ""
        meterCenter.constant = 0
        messageTrailingAction.isActive = false
        messageTrailingContent.isActive = true
        switch content {
        case .spinner:
            progress.isHidden = false
            return Layout.spinnerWidth
        case .meter(let level, let name):
            meter.isHidden = false
            meter.doubleValue = Double(level)
            guard let name else { return Layout.meterWidth.lowerBound }
            microphoneName.stringValue = name
            microphoneName.isHidden = false
            meterCenter.constant = -Layout.meterLift
            let width = Layout.aroundContent + ceil(microphoneName.intrinsicContentSize.width)
            return min(max(width, Layout.meterWidth.lowerBound), Layout.meterWidth.upperBound)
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
            return min(width, Layout.actionMessageMaxWidth)
        }
    }

    private func buildMicrophoneMenu() -> NSMenu {
        let menu = NSMenu(title: "Microphone")
        menu.autoenablesItems = false
        for item in microphoneMenuItems() {
            if item.isEnabled && !item.isSeparatorItem {
                item.target = self
                item.action = #selector(chooseMicrophone(_:))
            }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func switchClicked() {
        didSelectMicrophone = false
        onMicrophoneMenuWillOpen?()
        let menu = buildMicrophoneMenu()
        presentMenu(menu, switchButton)
        onMicrophoneMenuDidClose?(didSelectMicrophone)
    }

    @objc private func chooseMicrophone(_ item: NSMenuItem) {
        guard let option = DictationMicrophoneOption(menuItem: item) else { return }
        didSelectMicrophone = true
        onSelectMicrophone?(option)
    }

    private func applyMaterial() {
        let reduced = reduceTransparency()
        guard solid != reduced else { return }
        solid = reduced
        pill.removeFromSuperview()
        let background: NSView
        if reduced {
            background = MeetingPanelFill(color: MeetingControlsPanel.Colors.solid,
                                          radius: MeetingControlsPanel.Layout.cornerRadius)
            SettingsLayout.fill(pill, in: background)
        } else {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = MeetingControlsPanel.Layout.cornerRadius
            glass.contentView = pill
            background = glass
        }
        background.frame = NSRect(origin: .zero, size: frame.size)
        contentView = background
    }

    static func focusedScreenFrame() -> NSRect? {
        let screens = NSScreen.screens
        // The pill appears at press time, so it waits less for a slow app than tiling does.
        guard AXIsProcessTrusted(),
              let window = AccessibilityWindowControl(messagingTimeout: 0.1).focusedWindow(),
              let index = ScreenCoordinates.bestScreenIndex(for: window.frame, screenFrames: screens.map(\.frame)) else {
            return NSScreen.main?.visibleFrame ?? screens.first?.visibleFrame
        }
        return screens[index].visibleFrame
    }
}

private extension DictationPresentation {
    /// Nil when the panel is hidden.
    var look: DictationPanel.Look? {
        switch self {
        case .disabled, .idle, .loading: return nil
        case .downloadingModel:
            return .init(symbol: "arrow.down.circle", accessibilityLabel: "Downloading the speech model",
                         content: .message("Downloading the speech model…"))
        case .preparingModel:
            return .init(symbol: "hourglass", accessibilityLabel: "Preparing dictation", content: .message("Preparing dictation…"))
        case .listening(let level, let warning, let microphone):
            let listening = microphone.map { "Dictation listening on \($0)" } ?? "Dictation listening"
            return .init(symbol: warning ? "exclamationmark.triangle" : "mic.fill",
                         accessibilityLabel: warning ? "\(listening), ten seconds remaining" : listening,
                         content: .meter(level: level, microphone: microphone))
        case .transcribing: return .init(symbol: "waveform", accessibilityLabel: "Transcribing dictation", content: .spinner)
        case .polishing: return .init(symbol: "sparkles", accessibilityLabel: "Polishing dictation", content: .spinner)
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
                         accessibilityLabel: microphone.map { "Didn't hear anything from \($0)" } ?? "Didn't hear anything",
                         content: .message(microphone.map { "Didn't hear anything · \($0)" } ?? "Didn't hear anything",
                                           canSwitchMicrophone: canSwitchMicrophone))
        case .microphoneSwitched(let name):
            return .init(symbol: "mic.fill",
                         accessibilityLabel: "Dictation microphone switched to \(name)",
                         content: .message("Using \(name)"))
        case .error:
            return .init(symbol: "xmark.octagon", accessibilityLabel: "Dictation unavailable",
                         content: .message("Dictation unavailable"), symbolColor: .systemRed)
        }
    }
}

#if DEBUG
extension DictationPanel {
    static func preview(_ state: DictationPresentation) -> NSViewController {
        let panel = DictationPanel(screenFrame: { nil }, reduceTransparency: { true }, reduceMotion: { false })
        _ = panel.render(state)
        return AppKitPreview.host(contentOf: panel)
    }
}
#endif
