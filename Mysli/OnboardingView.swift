import Cocoa

/// What onboarding asks its owner to do, so that each choice takes the same path as in Settings.
struct OnboardingActions {
    let chooseFolder: () -> Void
    let setReminders: (Bool) -> Void
    let setReminderTime: (Int) -> Void
    let setDictationKey: (DictationKeyMode) -> Void
    /// The language pop-up saves the language itself. This tells what depends on it.
    let meetingLanguageChanged: () -> Void
    let dictationPolishToolChanged: () -> Void
}

@MainActor
final class OnboardingView: NSView {
    /// Calls `check` again and again until the returned closure runs.
    typealias RepeatingCheck = @MainActor (_ check: @escaping @MainActor () -> Void) -> () -> Void
    private static let choiceIconSize: CGFloat = 32
    private static let optionIconSize: CGFloat = 20
    private static let choiceSpacing: CGFloat = 12

    private struct Entrance {
        let view: NSView
        let delay: CFTimeInterval
        let duration: CFTimeInterval
        var rise: CGFloat = 0
        var scale: CGFloat = 1
    }

    let model: Onboarding
    private let settings: Settings
    private let actions: OnboardingActions
    let nextButton = NSButton(title: "", target: nil, action: nil)
    let backButton = NSButton(title: "Back", target: nil, action: nil)
    let skipButton = NSButton(title: "Skip setup", target: nil, action: nil)
    private(set) var toolButtons: [MysliTool: NSButton] = [:]
    private var toolControls: [NSButton] = []
    let dictationKey = DictationKeyPopUp()
    let permissionList: PermissionListView
    /// Built when the flow first shows the step, so that opening setup lays out only the pages it shows.
    private(set) var meetingsStep: OnboardingMeetingsStep?
    private(set) var aiStep: OnboardingAIStep?
    private(set) var screenshotGuide: ScreenshotShortcutGuide?
    var onChange: (() -> Void)?
    /// Set by the owner of the window. The screenshot guide checks macOS again and again only while it is on screen.
    var isOnScreen = false { didSet { updateScreenshotCheck() } }

    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let speechModels: any SpeechModelDownloading
    private let openURL: (URL) -> Void
    private let meetingLanguages: any MeetingLanguageListing
    private let openKeyboardSettings: () -> Void
    private let repeatingCheck: RepeatingCheck
    private var stopScreenshotCheck: (() -> Void)?
    private let welcome = NSView()
    private let tools = SettingsLayout.stack(spacing: 16)
    private let meetings = SettingsLayout.stack(spacing: 0)
    private let ai = SettingsLayout.stack(spacing: 0)
    private let screenshots = SettingsLayout.stack(spacing: 16)
    private let access = SettingsLayout.stack(spacing: 16)
    private lazy var dictationKeyRow = optionRow(
        title: "Dictation key", detail: "Hold this key to dictate. Fn needs Input Monitoring. Control + Option + D does not.",
        icon: MysliTool.neutralIcon(symbolName: "keyboard", size: Self.optionIconSize, description: "Dictation key"),
        control: dictationKey)
    private let dictationNeeds = SettingsLayout.label("", size: 11, secondary: true)
    private let toolsHint = SettingsLayout.label("Select at least one tool. You can change this later in Settings.", size: 12, secondary: true)
    /// The step whose values the view last read, so that a new render of the same step reads nothing again.
    private var enteredStep: Onboarding.Step?
    private var entrance: [Entrance] = []
    private var hasAppeared = false
    private var outgoing: CALayer?
    private let dots = NSStackView()
    private var dotWidths: [NSLayoutConstraint] = []
    private let progress = SmoothProgressIndicator()
    private let progressLabel = SettingsLayout.label("", size: 12, secondary: true)
    private let resumed = SettingsLayout.label("Welcome back. Your setup progress was saved. Continue here.", size: 12)
    private let resumedBanner = NSView()
    private var snapshot = PermissionSnapshot(accessibility: false, screenRecording: false, microphone: .notDetermined,
                                               calendar: .notDetermined, notifications: .notDetermined)

    init(model: Onboarding, settings: Settings, actions: OnboardingActions, permissionActions: PermissionActions,
         apiKeys: APIKeys, shellPaths: ShellToolPaths, meetingLanguages: any MeetingLanguageListing,
         speechModels: any SpeechModelDownloading, openURL: @escaping (URL) -> Void, repeatingCheck: @escaping RepeatingCheck) {
        self.model = model
        self.settings = settings
        self.actions = actions
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.speechModels = speechModels
        self.openURL = openURL
        self.meetingLanguages = meetingLanguages
        self.repeatingCheck = repeatingCheck
        openKeyboardSettings = permissionActions.keyboardSettings
        permissionList = PermissionListView(actions: permissionActions, spacing: 12, inset: 14)
        super.init(frame: .zero)
        SettingsLayout.fill(SettingsBackground(), in: self)
        buildWelcome()
        buildTools()
        buildAccess()
        let footer = NSView()
        addSubview(footer)
        footer.translatesAutoresizingMaskIntoConstraints = false
        let rule = NSBox()
        rule.boxType = .separator
        footer.addSubview(rule)
        rule.translatesAutoresizingMaskIntoConstraints = false
        for (button, action) in [(nextButton, #selector(advance)), (backButton, #selector(back)), (skipButton, #selector(skip))] {
            button.target = self
            button.action = action
            button.bezelStyle = .push
            button.controlSize = .large
            button.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(button)
        }
        nextButton.bezelColor = .controlAccentColor
        nextButton.tintProminence = .primary
        skipButton.isBordered = false
        skipButton.contentTintColor = .secondaryLabelColor
        dots.spacing = 5
        dots.alignment = .centerY
        dots.translatesAutoresizingMaskIntoConstraints = false
        dots.setAccessibilityElement(true)
        dots.setAccessibilityRole(.group)
        footer.addSubview(dots)
        for step in Onboarding.Step.allCases {
            let view = content(for: step)
            let scroll = SettingsLayout.scroll(view)
            scroll.wantsLayer = true
            if view === welcome, let document = scroll.documentView {
                document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor).isActive = true
            }
            scroll.translatesAutoresizingMaskIntoConstraints = false
            addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 48),
                scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -48),
                scroll.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12)
            ])
        }
        NSLayoutConstraint.activate([
            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 64),
            rule.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            rule.topAnchor.constraint(equalTo: footer.topAnchor),
            backButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 24),
            backButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            skipButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 24),
            skipButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            nextButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -24),
            nextButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            nextButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            dots.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            dots.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit { stopScreenshotCheck?() }

    /// Checks the shortcuts every second, for the guide of the screenshot step.
    static func everySecond(_ check: @escaping @MainActor () -> Void) -> () -> Void {
        let timer = Timer(timeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { check() } }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    var controls: [NSView] {
        let footer = [backButton, nextButton].filter(\.isEnabled)
        return switch model.step {
        case .welcome: [nextButton, skipButton]
        case .tools: toolControls + (dictationKeyRow.isHidden ? [] : [dictationKey]) + footer
        case .meetings: (meetingsStep?.controls ?? []) + footer
        case .ai: (aiStep?.controls ?? []) + footer
        case .screenshots: (screenshotGuide?.controls ?? []) + footer
        case .permissions: permissionList.controls.filter(\.isEnabled) + footer
        }
    }

    /// Only a window on screen animates. Test windows stay off screen, so a test that reads the progress bar
    /// straight after a change never sees it in motion.
    private var animates: Bool { window?.isVisible == true }

    func renderPermissions(_ snapshot: PermissionSnapshot) {
        self.snapshot = snapshot
        renderAccess(animated: animates && !access.isHiddenOrHasHiddenAncestor && !Motion.isReduced)
        updateKeyViewLoop()
    }

    func render() {
        buildStepIfNeeded()
        for step in Onboarding.Step.allCases { page(for: step)?.isHidden = step != model.step }
        nextButton.title = switch model.step {
        case .welcome: "Get Started"
        case .permissions: "Finish"
        default: "Continue"
        }
        nextButton.isEnabled = model.canContinue
        nextButton.toolTip = model.canContinue ? nil : toolsHint.stringValue
        toolsHint.isHidden = model.canContinue
        backButton.isHidden = model.step == .welcome
        skipButton.isHidden = model.step != .welcome
        for (tool, button) in toolButtons { button.state = model.selectedTools.contains(tool) ? .on : .off }
        dictationKeyRow.isHidden = !model.selectedTools.contains(.dictation)
        renderDictationKey()
        renderDots()
        if enteredStep != model.step { enterStep() }
        updateScreenshotCheck()
        renderAccess()
        updateKeyViewLoop()
    }

    /// Shows the saved values again, for example after the menu or the folder picker changed one. Writes nothing.
    func showSavedSettings() {
        meetingsStep?.refresh()
        aiStep?.refresh()
        renderDictationKey()
        updateKeyViewLoop()
    }

    private func buildStepIfNeeded() {
        switch model.step {
        case .meetings where meetingsStep == nil:
            let step = OnboardingMeetingsStep(settings: settings, languages: meetingLanguages, actions: actions)
            SettingsLayout.add(step, to: meetings)
            meetingsStep = step
        case .ai where aiStep == nil:
            let step = OnboardingAIStep(settings: settings, apiKeys: apiKeys, shellPaths: shellPaths,
                                        speechModels: speechModels, selectedTools: model.selectedTools, openURL: openURL)
            step.onChange = { [weak self] in self?.updateKeyViewLoop() }
            step.onPolishToolChanged = { [weak self] in self?.actions.dictationPolishToolChanged() }
            step.speechModels.onChange = { [weak self] in self?.updateKeyViewLoop() }
            SettingsLayout.add(step, to: ai)
            aiStep = step
        case .screenshots where screenshotGuide == nil:
            let guide = ScreenshotShortcutGuide(openKeyboardSettings: openKeyboardSettings)
            SettingsLayout.add(SettingsLayout.page(title: "Screenshot shortcuts", subtitle: "macOS uses Shift + Command + 3 or 4 for its own screenshots. Turn off its shortcuts so that Mysli can use them. You can also continue and do this later on the Screenshots page in Settings."), to: screenshots)
            SettingsLayout.add(guide, to: screenshots)
            screenshotGuide = guide
        default: break
        }
    }

    /// Reads the values of a step when it opens. Writes nothing.
    private func enterStep() {
        enteredStep = model.step
        switch model.step {
        case .meetings: meetingsStep?.refresh()
        case .ai:
            aiStep?.configure(for: model.selectedTools)
            aiStep?.lookForTools()
            aiStep?.speechModels.check()
        case .screenshots: showScreenshotConflicts()
        default: break
        }
    }

    private func updateScreenshotCheck() {
        let checking = isOnScreen && model.step == .screenshots
        guard checking != (stopScreenshotCheck != nil) else { return }
        stopScreenshotCheck?()
        stopScreenshotCheck = checking ? repeatingCheck { [weak self] in self?.showScreenshotConflicts() } : nil
    }

    private func showScreenshotConflicts() { screenshotGuide?.show(conflicts: model.screenshotConflicts()) }

    private func renderDictationKey() {
        let mode = settings.dictationKeyMode
        dictationKey.setCarbonTitle(settings.dictationCarbonTitle)
        dictationKey.mode = mode
        let needed = RequiredPermissions(tools: [.dictation], calendarReminders: false, dictationKeyMode: mode).permissions
        dictationNeeds.stringValue = "Needs: \(needed.map(\.title).joined(separator: ", "))"
    }

    /// Shows one dot for each step that applies. The count changes when the chosen tools change.
    private func renderDots() {
        let steps = model.steps
        if dots.arrangedSubviews.count != steps.count {
            for dot in dots.arrangedSubviews { dot.removeFromSuperview() }
            dotWidths = steps.map { _ in
                let dot = NSView()
                dot.wantsLayer = true
                dot.layer?.cornerRadius = 3
                dots.addArrangedSubview(dot)
                dot.heightAnchor.constraint(equalToConstant: 5).isActive = true
                let width = dot.widthAnchor.constraint(equalToConstant: 5)
                width.isActive = true
                return width
            }
        }
        let current = steps.firstIndex(of: model.step) ?? 0
        dots.setAccessibilityLabel("Step \(current + 1) of \(steps.count)")
        for (index, dot) in dots.arrangedSubviews.enumerated() {
            dotWidths[index].constant = index == current ? 18 : 5
            dot.layer?.backgroundColor = Self.dotColor(active: index == current)
        }
    }

    private static func order(of step: Onboarding.Step) -> Int { Onboarding.Step.allCases.firstIndex(of: step) ?? 0 }

    private static func dotColor(active: Bool) -> CGColor {
        (active ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).cgColor
    }

    private func content(for step: Onboarding.Step) -> NSView {
        switch step {
        case .welcome: welcome
        case .tools: tools
        case .meetings: meetings
        case .ai: ai
        case .screenshots: screenshots
        case .permissions: access
        }
    }

    private func page(for step: Onboarding.Step) -> NSScrollView? { content(for: step).enclosingScrollView }

    private func buildWelcome() {
        let content = SettingsLayout.stack(spacing: 16)
        content.alignment = .centerX
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.widthAnchor.constraint(equalToConstant: 96).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 96).isActive = true
        content.addArrangedSubview(icon)
        let title = SettingsLayout.label("Welcome to Mysli", size: 28)
        title.font = .systemFont(ofSize: 28, weight: .bold)
        content.addArrangedSubview(title)
        let tagline = SettingsLayout.label("A daily mix of Mac tools.", secondary: true)
        content.addArrangedSubview(tagline)
        content.setCustomSpacing(6, after: title)
        content.setCustomSpacing(20, after: tagline)
        let icons = NSStackView()
        icons.alignment = .top
        icons.spacing = 12
        icons.distribution = .fillEqually
        for tool in MysliTool.allCases {
            let square = NSImageView(image: tool.icon(size: 36))
            square.widthAnchor.constraint(equalToConstant: 36).isActive = true
            square.heightAnchor.constraint(equalToConstant: 36).isActive = true
            let label = NSTextField(labelWithString: tool.title)
            label.font = .systemFont(ofSize: 11)
            let column = SettingsLayout.stack([square, label], spacing: 8)
            column.alignment = .centerX
            icons.addArrangedSubview(column)
        }
        content.addArrangedSubview(icons)
        content.setCustomSpacing(16, after: icons)
        let detail = SettingsLayout.label("Choose the tools you want. Mysli asks only for the permissions those tools need. You can change everything later in Settings.")
        detail.alignment = .center
        content.addArrangedSubview(detail)
        let toolDelays: [CFTimeInterval] = [0.14, 0.185, 0.225, 0.26, 0.29, 0.315]
        assert(toolDelays.count == icons.arrangedSubviews.count)
        entrance = [Entrance(view: icon, delay: 0, duration: 0.5, scale: 0.94),
                    Entrance(view: title, delay: 0.06, duration: 0.45, rise: 10),
                    Entrance(view: tagline, delay: 0.06, duration: 0.45, rise: 10)]
            + zip(icons.arrangedSubviews, toolDelays).map { Entrance(view: $0, delay: $1, duration: 0.4, rise: 8) }
            + [Entrance(view: detail, delay: 0.26, duration: 0.4)]
        for part in entrance { part.view.wantsLayer = true }
        content.translatesAutoresizingMaskIntoConstraints = false
        welcome.addSubview(content)
        NSLayoutConstraint.activate([
            content.centerYAnchor.constraint(equalTo: welcome.centerYAnchor),
            content.topAnchor.constraint(greaterThanOrEqualTo: welcome.topAnchor),
            content.bottomAnchor.constraint(lessThanOrEqualTo: welcome.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: welcome.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: welcome.trailingAnchor, constant: -16),
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 460)
        ])
    }

    private func buildTools() {
        SettingsLayout.add(SettingsLayout.page(title: "Choose your tools", subtitle: "Mysli turns off the tools you do not choose. You can turn them on later in Settings."), to: tools)
        dictationKey.onChoose = { [weak self] mode in
            self?.actions.setDictationKey(mode)
            self?.render()
        }
        var rows: [NSView] = []
        for (index, tool) in MysliTool.allCases.enumerated() {
            let detail = switch tool {
            case .screenshots: "Capture with Shift + Command + 3 and 4, then draw, crop, or combine."
            case .clipboard: "Search and paste recent copies with Shift + Command + C."
            case .windows: "Tile windows with Control + Option and the arrow keys."
            case .keepAwake: "Keep the Mac awake for a set time."
            case .meetings: "Record calls on this Mac. The summary tool you choose gets the transcript and your typed notes."
            case .dictation: "Hold a key to dictate. Send the words to Claude, then paste them."
            }
            let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(toolChanged(_:)))
            button.tag = index
            button.setAccessibilityLabel(tool.title)
            toolButtons[tool] = button
            toolControls.append(button)
            let needs: NSTextField
            if tool == .dictation {
                needs = dictationNeeds
            } else {
                let needed = RequiredPermissions(tools: [tool], calendarReminders: false).permissions.map(\.title)
                needs = SettingsLayout.label("Needs: \(needed.isEmpty ? "nothing" : needed.joined(separator: ", "))",
                                             size: 11, secondary: true)
            }
            let row = choiceRow(title: tool.title, detail: detail, needs: needs,
                                icon: tool.icon(size: Self.choiceIconSize), button: button)
            if tool == .dictation {
                let dictation = SettingsLayout.stack(spacing: 4)
                for child in [row, dictationKeyRow] { SettingsLayout.add(child, to: dictation) }
                rows.append(dictation)
            } else {
                rows.append(row)
            }
        }
        SettingsLayout.add(SettingsLayout.group(rows), to: tools)
        SettingsLayout.add(toolsHint, to: tools)
    }

    private func choiceRow(title: String, detail: String, needs: NSTextField, icon: NSImage, button: NSButton) -> ClickableButtonRow {
        let copy = Self.copy(title: title, labels: [SettingsLayout.label(detail, size: 12, secondary: true), needs])
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = ClickableButtonRow(views: [Self.icon(icon, size: Self.choiceIconSize), copy, button], button: button)
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = Self.choiceSpacing
        row.setCustomSpacing(16, after: copy)
        row.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
        return row
    }

    /// A choice that belongs to the tool row above it, indented below that row's icon.
    private func optionRow(title: String, detail: String, icon: NSImage, control: NSPopUpButton) -> NSStackView {
        let copy = Self.copy(title: title, labels: [SettingsLayout.label(detail, size: 12, secondary: true)])
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        control.widthAnchor.constraint(equalToConstant: SettingsLayout.popUpWidth).isActive = true
        let row = NSStackView(views: [Self.icon(icon, size: Self.optionIconSize), copy, control])
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = Self.choiceSpacing
        row.setCustomSpacing(16, after: copy)
        row.edgeInsets = NSEdgeInsets(top: 3, left: Self.choiceIconSize + Self.choiceSpacing, bottom: 3, right: 0)
        return row
    }

    private static func copy(title: String, labels: [NSTextField]) -> NSStackView {
        let heading = SettingsLayout.label(title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let copy = SettingsLayout.stack(spacing: 2)
        for label in [heading] + labels { SettingsLayout.add(label, to: copy) }
        copy.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        copy.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return copy
    }

    private static func icon(_ image: NSImage, size: CGFloat) -> NSImageView {
        let view = NSImageView(image: image)
        view.imageScaling = .scaleProportionallyDown
        view.widthAnchor.constraint(equalToConstant: size).isActive = true
        view.heightAnchor.constraint(equalToConstant: size).isActive = true
        return view
    }

    private func buildAccess() {
        resumed.textColor = .controlAccentColor
        let resumeIcon = NSImageView(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)!)
        resumeIcon.contentTintColor = .controlAccentColor
        resumeIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let bannerRow = NSStackView(views: [resumeIcon, resumed])
        bannerRow.spacing = 8
        resumedBanner.wantsLayer = true
        resumedBanner.layer?.cornerRadius = 8
        SettingsLayout.fill(bannerRow, in: resumedBanner, inset: 10)
        SettingsLayout.add(resumedBanner, to: access)
        SettingsLayout.add(SettingsLayout.page(title: "Allow access", subtitle: "Only for the tools you chose. Each row updates when you allow it in System Settings."), to: access)
        progress.style = .bar
        progress.isIndeterminate = false
        progress.setAccessibilityLabel("Permissions allowed")
        let progressRow = NSStackView(views: [progress, progressLabel])
        progressRow.spacing = 12
        progressLabel.setContentHuggingPriority(.required, for: .horizontal)
        SettingsLayout.add(progressRow, to: access)
        SettingsLayout.add(permissionList, to: access)
        SettingsLayout.add(SettingsLayout.label("You can finish now and allow the rest later. Settings shows what is missing on its Permissions page.", size: 12, secondary: true), to: access)
    }

    private func renderAccess(animated: Bool = false) {
        resumedBanner.isHidden = !model.wasResumed
        resumedBanner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        let required = model.requiredPermissions.permissions
        permissionList.show(model.requiredPermissions.permissions)
        permissionList.render(snapshot)
        let allowed = required.filter { snapshot.status(for: $0) == .granted }.count
        progress.maxValue = Double(max(1, required.count))
        let value = Double(required.isEmpty ? 1 : allowed)
        if animated, value != progress.doubleValue {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                context.timingFunction = Motion.easeInOut
                progress.animator().doubleValue = value
            }
        } else {
            progress.doubleValue = value
        }
        progressLabel.stringValue = required.isEmpty ? "No access needed" : "\(allowed) of \(required.count) allowed"
    }

    private func updateKeyViewLoop() {
        let views = controls
        for (view, next) in zip(views, views.dropFirst() + views.prefix(1)) { view.nextKeyView = next }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        render()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !hasAppeared else { return }
        hasAppeared = true
        // Unlike the other motion, this does not wait for the window to be on screen: the window
        // comes on screen in the same turn of the run loop, and the entrance starts with it.
        if model.step == .welcome, !Motion.isReduced { playEntrance() }
    }

    private func playEntrance() {
        for part in entrance {
            guard let layer = part.view.layer else { continue }
            layer.animate("opacity", from: 0, duration: part.duration, delay: part.delay)
            if part.rise != 0 {
                let below = part.view.superview?.isFlipped == true ? part.rise : -part.rise
                layer.animate("transform.translation.y", from: below, duration: part.duration, delay: part.delay)
            }
            if part.scale != 1 {
                // The first layout comes later, so the view has no bounds yet.
                layer.animate("transform", from: layer.scaledAboutCenter(part.scale, size: part.view.fittingSize),
                              duration: part.duration, delay: part.delay)
            }
        }
    }

    @objc private func toolChanged(_ sender: NSButton) {
        model.setTool(MysliTool.allCases[sender.tag], enabled: sender.state == .on)
        render()
    }

    @objc private func advance() { changeStep(model.advance) }
    @objc private func back() { changeStep(model.back) }
    @objc private func skip() { changeStep(model.skip) }

    private func changeStep(_ change: () -> Void) {
        let from = model.step
        let stepsBefore = model.steps
        outgoing?.removeFromSuperlayer()
        outgoing = animates ? page(for: from)?.coveringPicture() : nil
        change()
        render()
        if model.isFinished || model.step == from {
            outgoing?.removeFromSuperlayer()
            outgoing = nil
        } else if outgoing != nil {
            // New dots have no old frames to move from.
            animateStep(from: from, dotsFrom: stepsBefore == model.steps ? stepsBefore.firstIndex(of: from) : nil)
        }
        onChange?()
        window?.makeFirstResponder(controls.first)
    }

    private func animateStep(from: Onboarding.Step, dotsFrom: Int?) {
        let still = Motion.isReduced
        let shift: CGFloat = still ? 0 : Self.order(of: model.step) > Self.order(of: from) ? -16 : 16
        outgoing?.fadeAway(duration: Motion.quick, dx: shift)
        let pages = Onboarding.Step.allCases.compactMap { page(for: $0)?.layer }
        for layer in pages + entrance.compactMap(\.view.layer) { layer.removeMotion() }
        guard let entering = page(for: model.step)?.layer else { return }
        entering.animate("opacity", from: 0, duration: still ? Motion.quick : Motion.standard)
        guard !still else { return }
        entering.animate("transform.translation.x", from: -shift, duration: Motion.standard)
        if let dotsFrom { animateDots(from: dotsFrom) }
    }

    /// Call after `render()` and before the next layout, while the dots still have their old frames.
    private func animateDots(from old: Int) {
        let before = dots.arrangedSubviews.map { ($0.layer?.bounds, $0.layer?.position) }
        dots.layoutSubtreeIfNeeded()
        for (index, (dot, (bounds, position))) in zip(dots.arrangedSubviews, before).enumerated() {
            guard let layer = dot.layer, let bounds, let position else { continue }
            layer.animate("bounds", from: NSValue(rect: bounds), duration: Motion.standard, timing: Motion.easeInOut)
            layer.animate("position", from: NSValue(point: position), duration: Motion.standard, timing: Motion.easeInOut)
            layer.animate("backgroundColor", from: Self.dotColor(active: index == old), duration: Motion.standard,
                          timing: Motion.easeInOut)
        }
    }
}

/// A choice row whose whole area activates its button. The button stays the only control for VoiceOver and the keyboard.
final class ClickableButtonRow: NSStackView {
    private let button: NSButton

    init(views: [NSView], button: NSButton) {
        self.button = button
        super.init(frame: .zero)
        for view in views { addArrangedSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit.isDescendant(of: button) ? hit : self
    }

    override func mouseDown(with event: NSEvent) { button.highlight(button.isEnabled) }

    override func mouseUp(with event: NSEvent) {
        button.highlight(false)
        guard button.isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        button.performClick(nil)
    }
}

/// `animator()` moves `doubleValue` only when the class names an animation for it.
private final class SmoothProgressIndicator: NSProgressIndicator {
    override static func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "doubleValue" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }
}
