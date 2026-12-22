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

    let model: Onboarding
    private let settings: Settings
    private let actions: OnboardingActions
    let nextButton = NSButton(title: "", target: nil, action: nil)
    let backButton = NSButton(title: "Back", target: nil, action: nil)
    let skipButton = NSButton(title: "Skip setup", target: nil, action: nil)
    private(set) var toolButtons: [MysliTool: OnboardingCheckmarkButton] = [:]
    private(set) var toolCards: [MysliTool: SettingsGlass] = [:]
    private var coreToolControls: [NSButton] = []
    private var utilityToolControls: [NSButton] = []
    let optionalUtilitiesToggle = NSButton(title: "", target: nil, action: nil)
    private let optionalUtilitiesStack = SettingsLayout.stack(spacing: 8)
    private(set) var isOptionalUtilitiesExpanded = false
    let dictationKey = DictationKeyPopUp()
    private let permissionActions: PermissionActions
    private lazy var permissionListLazy = SettingsLazy { [unowned self] in
        PermissionListView(actions: permissionActions, spacing: 12, inset: 14)
    }
    var permissionList: PermissionListView { permissionListLazy.value }
    private var accessBuilt = false
    let meshBackdrop = OnboardingMeshBackdropView()
    let completionRing = OnboardingCompletionRing()
    /// Built when the flow first shows the step, so that opening setup lays out only the pages it shows.
    private(set) var meetingsStep: OnboardingMeetingsStep?
    private(set) var knowledgeBaseStep: OnboardingKnowledgeBaseStep?
    private(set) var aiStep: OnboardingAIStep?
    private(set) var screenshotGuide: SystemShortcutConflictGuide?
    var onChange: (() -> Void)?
    /// Set by the owner of the window. The screenshot guide checks macOS again and again only while it is on screen.
    var isOnScreen = false {
        didSet {
            updateScreenshotCheck()
            updateMeshAnimation()
        }
    }

    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let speechModels: any SpeechModelDownloading
    private let onDeviceAvailable: @MainActor () -> Bool
    private let openURL: (URL) -> Void
    private let meetingLanguages: any MeetingLanguageListing
    private let makeKnowledgeBaseStep: @MainActor () -> OnboardingKnowledgeBaseStep
    private let openKeyboardSettings: () -> Void
    private let repeatingCheck: RepeatingCheck
    private var stopScreenshotCheck: (() -> Void)?
    private let tools = SettingsLayout.stack(spacing: 14)
    private let meetings = SettingsLayout.stack(spacing: 0)
    private let knowledgeBase = SettingsLayout.stack(spacing: 0)
    private let ai = SettingsLayout.stack(spacing: 0)
    private let screenshots = SettingsLayout.stack(spacing: 16)
    private let access = SettingsLayout.stack(spacing: 16)
    private let dictationKeySeparator: NSBox = {
        let box = NSBox()
        box.boxType = .separator
        return box
    }()
    private lazy var dictationKeyRow = optionRow(
        title: "Dictation key", detail: dictationKeyDetail,
        icon: MysliTool.neutralIcon(symbolName: "keyboard", size: Self.optionIconSize, description: "Dictation key"),
        control: dictationKey)
    let dictationKeyDetail = SettingsLayout.label("", size: 12, secondary: true)
    private let dictationNeeds = SettingsLayout.label("", size: 11, secondary: true)
    private let toolsHint = SettingsLayout.label("Select at least one tool. You can change this later in Settings.", size: 12, secondary: true)
    /// The step whose values the view last read, so that a new render of the same step reads nothing again.
    private var enteredStep: Onboarding.Step?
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
         speechModels: any SpeechModelDownloading, onDeviceAvailable: @escaping @MainActor () -> Bool = { false },
         makeKnowledgeBaseStep: (@MainActor () -> OnboardingKnowledgeBaseStep)? = nil,
         openURL: @escaping (URL) -> Void, repeatingCheck: @escaping RepeatingCheck) {
        self.model = model
        self.settings = settings
        self.actions = actions
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.speechModels = speechModels
        self.onDeviceAvailable = onDeviceAvailable
        self.openURL = openURL
        self.meetingLanguages = meetingLanguages
        self.makeKnowledgeBaseStep = makeKnowledgeBaseStep ?? { OnboardingKnowledgeBaseStep(settings: settings, apiKeys: apiKeys) }
        self.repeatingCheck = repeatingCheck
        self.permissionActions = permissionActions
        openKeyboardSettings = permissionActions.keyboardSettings
        super.init(frame: .zero)
        SettingsLayout.fill(SettingsBackground(), in: self)
        SettingsLayout.fill(meshBackdrop, in: self)
        buildTools()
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
            scroll.translatesAutoresizingMaskIntoConstraints = false
            addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 48),
                scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -48),
                scroll.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                scroll.bottomAnchor.constraint(equalTo: footer.topAnchor)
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
        let leadingFooter = model.step == .tools ? skipButton : backButton
        let footer = [leadingFooter, nextButton].filter(\.isEnabled)
        return switch model.step {
        case .tools:
            coreToolControls
                + (dictationKeyRow.isHidden ? [] : [dictationKey])
                + [optionalUtilitiesToggle]
                + (isOptionalUtilitiesExpanded ? utilityToolControls : [])
                + footer
        case .meetings: (meetingsStep?.controls ?? []) + footer
        case .knowledgeBase: (knowledgeBaseStep?.controls ?? []) + footer
        case .ai: (aiStep?.controls ?? []) + footer
        case .screenshots: (screenshotGuide?.controls ?? []) + footer
        case .permissions: (permissionListLazy.made?.controls.filter(\.isEnabled) ?? []) + footer
        }
    }

    /// Only a window on screen animates. Test windows stay off screen, so a test that reads the progress bar
    /// straight after a change never sees it in motion.
    private var animates: Bool { window?.isVisible == true }

    func renderPermissions(_ snapshot: PermissionSnapshot) {
        self.snapshot = snapshot
        guard accessBuilt else { return }
        renderAccess(animated: animates && !access.isHiddenOrHasHiddenAncestor && !Motion.isReduced)
        updateKeyViewLoop()
    }

    func render(animatedTool: MysliTool? = nil) {
        buildStepIfNeeded()
        for step in Onboarding.Step.allCases { page(for: step)?.isHidden = step != model.step }
        nextButton.title = model.step == .permissions ? "Finish" : "Continue"
        nextButton.isEnabled = model.canContinue
        nextButton.toolTip = model.canContinue ? nil : toolsHint.stringValue
        toolsHint.isHidden = model.canContinue
        backButton.isHidden = model.step == .tools
        skipButton.isHidden = model.step != .tools
        let canAnimateTool = animates && !tools.isHiddenOrHasHiddenAncestor
        for (tool, button) in toolButtons {
            let selected = model.selectedTools.contains(tool)
            button.setChecked(selected, animated: tool == animatedTool && canAnimateTool)
            toolCards[tool]?.setTint(selected ? tool.onboardingTint : nil)
        }
        let dictationSelected = model.selectedTools.contains(.dictation)
        dictationKeyRow.isHidden = !dictationSelected
        dictationKeySeparator.isHidden = !dictationSelected
        if !isOptionalUtilitiesExpanded && !model.selectedTools.isDisjoint(with: MysliTool.utilityTools) {
            isOptionalUtilitiesExpanded = true
        }
        renderOptionalUtilities()
        meshBackdrop.isHidden = model.step != .tools
        updateMeshAnimation()
        renderDictationKey()
        renderDots()
        if enteredStep != model.step { enterStep() }
        updateScreenshotCheck()
        if model.step == .permissions { renderAccess() }
        updateKeyViewLoop()
    }

    func updateDisplayOptions() {
        updateMeshAnimation()
    }

    /// Shows the saved values again, for example after the menu or the folder picker changed one. Writes nothing.
    func showSavedSettings() {
        meetingsStep?.refresh()
        knowledgeBaseStep?.refresh()
        aiStep?.refresh()
        renderDictationKey()
        updateKeyViewLoop()
    }

    func setOptionalUtilitiesExpanded(_ expanded: Bool) {
        isOptionalUtilitiesExpanded = expanded
        renderOptionalUtilities()
        updateKeyViewLoop()
    }

    private func buildStepIfNeeded() {
        switch model.step {
        case .meetings where meetingsStep == nil:
            let step = OnboardingMeetingsStep(settings: settings, languages: meetingLanguages, actions: actions)
            SettingsLayout.add(step, to: meetings)
            meetingsStep = step
        case .knowledgeBase where knowledgeBaseStep == nil:
            let step = makeKnowledgeBaseStep()
            let existing = step.onChange
            step.onChange = { [weak self] in
                existing?()
                self?.updateKeyViewLoop()
            }
            SettingsLayout.add(step, to: knowledgeBase)
            knowledgeBaseStep = step
        case .ai where aiStep == nil:
            let step = OnboardingAIStep(settings: settings, apiKeys: apiKeys, shellPaths: shellPaths,
                                        speechModels: speechModels, selectedTools: model.selectedTools,
                                        onDeviceAvailable: onDeviceAvailable, openURL: openURL)
            step.onChange = { [weak self] in self?.updateKeyViewLoop() }
            step.onPolishToolChanged = { [weak self] in self?.actions.dictationPolishToolChanged() }
            step.speechModels.onChange = { [weak self] in self?.updateKeyViewLoop() }
            SettingsLayout.add(step, to: ai)
            aiStep = step
        case .screenshots where screenshotGuide == nil:
            let guide = SystemShortcutConflictGuide(spec: .screenshots, openKeyboardSettings: openKeyboardSettings)
            SettingsLayout.add(SettingsLayout.page(title: "Screenshot shortcuts", subtitle: "macOS uses Shift + Command + 3 or 4 for its own screenshots. Turn off its shortcuts so that \(Bundle.main.appName) can use them. You can also continue and do this later on the Screenshots page in Settings."), to: screenshots)
            SettingsLayout.add(guide, to: screenshots)
            screenshotGuide = guide
        case .permissions where !accessBuilt:
            accessBuilt = true
            buildAccess()
        default: break
        }
    }

    /// Reads the values of a step when it opens. Writes nothing.
    private func enterStep() {
        enteredStep = model.step
        switch model.step {
        case .meetings: meetingsStep?.refresh()
        case .knowledgeBase: knowledgeBaseStep?.refresh()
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
        let alternative = settings.keyCombination(for: .dictation).map { " \($0.spokenName) does not." } ?? ""
        dictationKeyDetail.stringValue = "Hold this key to dictate. Fn needs Input Monitoring.\(alternative)"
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

    private func updateMeshAnimation() {
        meshBackdrop.update(reduceMotion: Motion.isReduced, isVisible: isOnScreen && model.step == .tools)
    }

    private func content(for step: Onboarding.Step) -> NSView {
        switch step {
        case .tools: tools
        case .meetings: meetings
        case .knowledgeBase: knowledgeBase
        case .ai: ai
        case .screenshots: screenshots
        case .permissions: access
        }
    }

    private func page(for step: Onboarding.Step) -> NSScrollView? { content(for: step).enclosingScrollView }

    private func buildTools() {
        let appName = Bundle.main.appName
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.widthAnchor.constraint(equalToConstant: 44).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 44).isActive = true
        let title = SettingsLayout.label("Welcome to \(appName)", size: 24)
        title.font = .systemFont(ofSize: 24, weight: .bold)
        let subtitle = SettingsLayout.label("Start with Meetings and Dictation, and turn on any extra Mac utilities you want. \(appName) asks only for the permissions your tools need, and you can change everything later in Settings.", secondary: true)
        let headerCopy = SettingsLayout.stack(spacing: 4)
        SettingsLayout.add(title, to: headerCopy)
        SettingsLayout.add(subtitle, to: headerCopy)
        headerCopy.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        headerCopy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [icon, headerCopy])
        header.alignment = .top
        header.spacing = 14
        SettingsLayout.add(header, to: tools)

        dictationKey.onChoose = { [weak self] mode in
            self?.actions.setDictationKey(mode)
            self?.render()
        }
        func makeToolCard(for tool: MysliTool, index: Int) -> (SettingsGlass, OnboardingCheckmarkButton) {
            let detail = switch tool {
            case .meetings: "Record calls on this Mac. Summarize with your chosen AI and optional knowledge base context."
            case .dictation: "Hold a key to dictate. Transcribe speech on this Mac, optionally polish it, and paste it."
            case .launcher: "Launch apps, find local files, search menus, insert emoji & symbols, run calculations, and trigger \(appName) actions with Command + Space."
            case .screenshots: "Capture with Shift + Command + 3 and 4, then draw, crop, or combine."
            case .clipboard: "Search and paste recent copies with Shift + Command + C."
            case .windows: "Tile windows with Control + Option and the arrow keys."
            case .keepAwake: "Keep the Mac awake for a set time."
            }
            let button = OnboardingCheckmarkButton(title: tool.title, accent: tool.onboardingTint, target: self, action: #selector(toolChanged(_:)))
            button.tag = index
            toolButtons[tool] = button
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
            let card = SettingsGlass(radius: 12)
            toolCards[tool] = card
            if tool == .dictation {
                let dictation = SettingsLayout.stack(spacing: 8)
                for child in [row, dictationKeySeparator, dictationKeyRow] { SettingsLayout.add(child, to: dictation) }
                SettingsLayout.fill(dictation, in: card.content, inset: 12)
            } else {
                SettingsLayout.fill(row, in: card.content, inset: 12)
            }
            return (card, button)
        }

        let coreStack = SettingsLayout.stack(spacing: 8)
        for (index, tool) in MysliTool.allCases.enumerated() {
            let (card, button) = makeToolCard(for: tool, index: index)
            if tool.tier == .core {
                coreToolControls.append(button)
                SettingsLayout.add(card, to: coreStack)
            } else {
                utilityToolControls.append(button)
                SettingsLayout.add(card, to: optionalUtilitiesStack)
            }
        }
        SettingsLayout.add(coreStack, to: tools)

        optionalUtilitiesToggle.isBordered = false
        optionalUtilitiesToggle.alignment = .left
        optionalUtilitiesToggle.imagePosition = .imageLeading
        optionalUtilitiesToggle.imageHugsTitle = true
        optionalUtilitiesToggle.font = .systemFont(ofSize: 13, weight: .semibold)
        optionalUtilitiesToggle.contentTintColor = .secondaryLabelColor
        optionalUtilitiesToggle.target = self
        optionalUtilitiesToggle.action = #selector(toggleOptionalUtilities)
        tools.addArrangedSubview(optionalUtilitiesToggle)
        SettingsLayout.add(optionalUtilitiesStack, to: tools)
        SettingsLayout.add(toolsHint, to: tools)
        renderOptionalUtilities()
    }

    private func renderOptionalUtilities() {
        let count = MysliTool.utilityTools.count
        let selectedCount = MysliTool.utilityTools.filter { model.selectedTools.contains($0) }.count
        let suffix = selectedCount > 0 ? " · \(selectedCount) selected" : ""
        optionalUtilitiesToggle.title = "More Mac utilities (\(count))\(suffix)"
        let symbol = isOptionalUtilitiesExpanded ? "chevron.down" : "chevron.right"
        optionalUtilitiesToggle.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        optionalUtilitiesToggle.setAccessibilityExpanded(isOptionalUtilitiesExpanded)
        optionalUtilitiesStack.isHidden = !isOptionalUtilitiesExpanded
    }

    @objc private func toggleOptionalUtilities() {
        setOptionalUtilitiesExpanded(!isOptionalUtilitiesExpanded)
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
    private func optionRow(title: String, detail: NSTextField, icon: NSImage, control: NSPopUpButton) -> NSStackView {
        let copy = Self.copy(title: title, labels: [detail])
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
        let progressRow = NSStackView(views: [progress, completionRing, progressLabel])
        progressRow.alignment = .centerY
        progressRow.spacing = 10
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
        let allGranted = !required.isEmpty && allowed == required.count
        completionRing.setComplete(allGranted, animated: animated)
    }

    private func updateKeyViewLoop() {
        let views = controls
        for (view, next) in zip(views, views.dropFirst() + views.prefix(1)) { view.nextKeyView = next }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderDots()
        if model.step == .permissions {
            resumedBanner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        }
    }

    @objc private func toolChanged(_ sender: NSButton) {
        let tool = MysliTool.allCases[sender.tag]
        model.setTool(tool, enabled: sender.state == .on)
        render(animatedTool: tool)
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
        // Without this, a step that is longer than the window looks as if it ends at the footer.
        if animates { page(for: model.step)?.flashScrollers() }
    }

    private func animateStep(from: Onboarding.Step, dotsFrom: Int?) {
        let still = Motion.isReduced
        let shift: CGFloat = still ? 0 : Self.order(of: model.step) > Self.order(of: from) ? -16 : 16
        outgoing?.fadeAway(duration: Motion.quick, dx: shift)
        let pages = Onboarding.Step.allCases.compactMap { page(for: $0)?.layer }
        for layer in pages { layer.removeMotion() }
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
