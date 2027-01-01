import Cocoa

/// The AI step of onboarding: explicit tool choices (no Automatic) that reveal only what the
/// chosen option needs, plus the state of the speech models. Never writes a preference until
/// the user clicks an option or changes a model.
@MainActor
final class OnboardingAIStep: NSStackView {
    static let dictationOptions: [DictationPolishTool] = [.claudeAPI, .geminiAPI, .claudeCode, .appleOnDevice, .localOnly]

    let speechModels: SpeechModelRow
    let summaryAPIKeys: SettingsAPIKeysView
    let dictationAPIKeys: SettingsAPIKeysView
    let summaryModel = NSPopUpButton()
    let summaryDictationModel = NSPopUpButton()
    let dictationModel = NSPopUpButton()
    private(set) var summaryOptionButtons: [SummaryTool: NSButton] = [:]
    private(set) var dictationOptionButtons: [DictationPolishTool: NSButton] = [:]
    let summarySection = SettingsLayout.stack(spacing: 12)
    let summaryChooseHint = SettingsNote("Choose an option above to see what it needs. You can also continue and set this up later in Settings.")
    let summaryModelGroup: SettingsGlass
    var summaryCLIGroup: SettingsGlass { summaryCLICard.view }
    let dictationSection = SettingsLayout.stack(spacing: 12)
    let dictationModelGroup: SettingsGlass
    var dictationCLIGroup: SettingsGlass { dictationCLICard.view }
    /// Runs after a user choice or after a change of API keys or CLI paths.
    var onChange: (() -> Void)?
    /// Runs after the user changes the dictation polish tool.
    var onPolishToolChanged: (() -> Void)?

    private let settings: Settings
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let onDeviceAvailable: @MainActor () -> Bool
    /// Ollama needs a server and a model that setup cannot offer, so setup shows it only to a user who
    /// already chose it. It then stays after a click on another tool, so that the user can go back.
    private let summaryOptions: [SummaryTool]
    private var offeredSummaryOptions: [SummaryTool] = []
    private let summaryOptionsContainer = SettingsLayout.stack(spacing: 0)
    private var offeredDictationOptions: [DictationPolishTool] = []
    private var lastOnDeviceAvailable: Bool?
    private let dictationOptionsContainer = SettingsLayout.stack(spacing: 0)
    private var selectedTools: Set<MysliTool>
    private let subtitleLabel = SettingsLayout.label("", secondary: true)
    private let summaryClaudeAPIDetail = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryGeminiAPIDetail = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryClaudeCodeDetail = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryAppleOnDeviceDetail = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryCLIBadges: [SummaryCLI: NSTextField]
    private let dictationClaudeBadge = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryDictationModelRow: NSView
    private let summaryCLICard = CLISetupCard()
    private let dictationSectionTitle = SettingsLayout.sectionTitle("Dictation")
    private let dictationCLICard = CLISetupCard(title: SummaryCLI.claude.productName)

    private var hasMeetings: Bool { selectedTools.contains(.meetings) }
    private var hasDictation: Bool { selectedTools.contains(.dictation) }

    private var selectedSummaryTool: SummaryTool? {
        offeredSummaryOptions.contains(settings.summaryTool) ? settings.summaryTool : nil
    }

    private var dictationTool: DictationPolishTool { settings.dictationPolishToolInEffect(keys: apiKeys) }

    /// True when dictation has its own choices: without Meetings, with Antigravity, or when the polish tool
    /// in effect differs from the one that the summary tool sets, for example on Show Setup Again.
    private var showsSeparateDictation: Bool {
        guard hasDictation else { return false }
        guard hasMeetings else { return true }
        guard let summary = selectedSummaryTool else { return false }
        guard let matching = summary.matchingPolishTool else { return true }
        return dictationTool != matching
    }

    /// True when the summary tool also polishes dictation.
    private var summaryPolishesDictation: Bool { hasDictation && !showsSeparateDictation }

    var controls: [NSView] {
        var result: [NSView] = []
        if hasMeetings {
            result += offeredSummaryOptions.compactMap { summaryOptionButtons[$0] }
            if selectedSummaryTool?.provider != nil && selectedSummaryTool != .compatible {
                result += summaryAPIKeys.controls
                result.append(summaryModel)
                if summaryPolishesDictation {
                    result.append(summaryDictationModel)
                }
            }
        }
        if showsSeparateDictation {
            result += offeredDictationOptions.compactMap { dictationOptionButtons[$0] }
            if dictationTool.provider != nil {
                result += dictationAPIKeys.controls
                result.append(dictationModel)
            }
        }
        return result + speechModels.controls
    }

    init(settings: Settings, apiKeys: APIKeys, shellPaths: ShellToolPaths, speechModels: any SpeechModelDownloading,
         selectedTools: Set<MysliTool> = [.meetings, .dictation],
         onDeviceAvailable: @escaping @MainActor () -> Bool = { false },
         openURL: @escaping (URL) -> Void) {
        self.settings = settings
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.onDeviceAvailable = onDeviceAvailable
        let showsOllama = settings.summaryTool == .ollama
        summaryOptions = SummaryTool.explicitChoices.filter { $0 != .ollama || showsOllama }
        self.selectedTools = selectedTools
        self.speechModels = SpeechModelRow(models: speechModels, place: .setup)
        summaryAPIKeys = SettingsAPIKeysView(keys: apiKeys, openURL: openURL)
        dictationAPIKeys = SettingsAPIKeysView(keys: apiKeys, openURL: openURL)
        summaryCLIBadges = [
            .claude: SettingsLayout.label("", size: 12, secondary: true),
            .antigravity: SettingsLayout.label("", size: 12, secondary: true)
        ]

        summaryModel.setAccessibilityLabel("Summary model")
        summaryDictationModel.setAccessibilityLabel("Polish model")
        dictationModel.setAccessibilityLabel("Polish model")

        let summaryModelRow = SettingsLayout.row("Summary model", control: summaryModel)
        summaryDictationModelRow = SettingsLayout.row("Polish model", detail: "Used for dictation polish.",
                                                      control: summaryDictationModel)
        let summaryModelsStack = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(summaryModelRow, to: summaryModelsStack)
        SettingsLayout.add(summaryDictationModelRow, to: summaryModelsStack)
        summaryModelGroup = SettingsLayout.group([summaryModelsStack])

        dictationModelGroup = SettingsLayout.group([
            SettingsLayout.row("Polish model", detail: "Used for dictation polish.", control: dictationModel)
        ])

        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 16

        summaryModel.target = self
        summaryModel.action = #selector(summaryModelChanged)
        for popUp in [summaryDictationModel, dictationModel] {
            popUp.target = self
            popUp.action = #selector(dictationModelChanged(_:))
        }

        let header = SettingsLayout.stack(spacing: 8)
        let heading = SettingsLayout.label("Choose your AI tools", size: 28)
        heading.font = .systemFont(ofSize: 28, weight: .bold)
        SettingsLayout.add(heading, to: header)
        SettingsLayout.add(subtitleLabel, to: header)

        buildSummarySection()
        buildDictationSection()

        for view in [header, summarySection, dictationSection, self.speechModels] {
            SettingsLayout.add(view, to: self)
        }

        // The key views registered their observers first, so their controls are current when `onChange` runs.
        apiKeys.addObserver { [weak self] in
            guard let self else { return }
            refresh()
            onChange?()
        }
        shellPaths.addObserver { [weak self] in
            guard let self else { return }
            refresh()
            onChange?()
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Updates the step for the currently selected tools without writing any preference.
    func configure(for selectedTools: Set<MysliTool>) {
        self.selectedTools = selectedTools
        refresh()
    }

    /// Shows the saved values and current CLI / API key states. Writes nothing.
    func refresh() {
        rebuildSummaryOptionsIfNeeded()
        rebuildDictationOptionsIfNeeded()
        updateCopy()
        updateCLIBadges()
        refreshSummarySection()
        refreshDictationSection()
    }

    /// Asks the login shell for the tools again. Call it when the step comes on screen.
    func lookForTools() {
        Task { [shellPaths] in await shellPaths.lookUp() }
    }

    private func buildSummarySection() {
        for view in [
            summaryOptionsContainer,
            summaryChooseHint,
            summaryAPIKeys,
            summaryModelGroup,
            summaryCLIGroup
        ] {
            SettingsLayout.add(view, to: summarySection)
        }
    }

    private func rebuildSummaryOptionsIfNeeded() {
        let available = onDeviceAvailable()
        let options = summaryOptions.filter { $0.isOffered(onDeviceAvailable: available) }
        guard options != offeredSummaryOptions else { return }
        offeredSummaryOptions = options
        summaryOptionButtons.removeAll()
        for view in summaryOptionsContainer.arrangedSubviews {
            summaryOptionsContainer.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let rows: [NSView] = offeredSummaryOptions.enumerated().map { index, tool in
            let button = NSButton(radioButtonWithTitle: "", target: self, action: #selector(summaryOptionClicked(_:)))
            button.tag = index
            button.setAccessibilityLabel(Self.optionTitle(for: tool))
            summaryOptionButtons[tool] = button
            let detail: NSTextField = switch tool {
            case .claudeAPI: summaryClaudeAPIDetail
            case .geminiAPI: summaryGeminiAPIDetail
            case .claude: summaryClaudeCodeDetail
            case .antigravity: SettingsLayout.label("Use the agy CLI on this Mac.", size: 12, secondary: true)
            case .compatible: SettingsLayout.label("Set the HTTPS server, model and key in \(SettingsPage.ai.settingsPath).", size: 12, secondary: true)
            case .ollama: SettingsLayout.label("Use an Ollama model on this Mac. Choose the model in \(SettingsPage.ai.settingsPath).", size: 12, secondary: true)
            case .appleOnDevice: summaryAppleOnDeviceDetail
            case .automatic: SettingsLayout.label("", size: 12, secondary: true)
            }
            let badge: NSTextField? = switch tool {
            case .claude: summaryCLIBadges[.claude]
            case .antigravity: summaryCLIBadges[.antigravity]
            case .claudeAPI, .geminiAPI, .compatible, .ollama, .appleOnDevice, .automatic: nil
            }
            return Self.radioRow(title: Self.optionTitle(for: tool), detail: detail, badge: badge, button: button)
        }
        SettingsLayout.add(SettingsLayout.group(rows), to: summaryOptionsContainer)
    }

    private func buildDictationSection() {
        for view in [
            dictationSectionTitle,
            dictationOptionsContainer,
            dictationAPIKeys,
            dictationModelGroup,
            dictationCLIGroup
        ] {
            SettingsLayout.add(view, to: dictationSection)
        }
    }

    private func rebuildDictationOptionsIfNeeded() {
        let available = onDeviceAvailable()
        guard lastOnDeviceAvailable != available else { return }
        lastOnDeviceAvailable = available
        offeredDictationOptions = Self.dictationOptions.filter { $0.isOffered(onDeviceAvailable: available) }
        dictationOptionButtons.removeAll()
        for view in dictationOptionsContainer.arrangedSubviews {
            dictationOptionsContainer.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let rows: [NSView] = offeredDictationOptions.enumerated().map { index, choice in
            let title = switch choice {
            case .claudeAPI: LLMProvider.anthropic.title
            case .geminiAPI: LLMProvider.google.title
            case .claudeCode: SummaryCLI.claude.productName
            case .appleOnDevice: choice.title
            case .localOnly: "Local only"
            }
            let detailText = switch choice {
            case .claudeAPI: "Use your own Anthropic API key."
            case .geminiAPI: "Use your own Google AI Studio API key."
            case .claudeCode: "Use the claude CLI with Haiku on this Mac."
            case .appleOnDevice: "Polish on this Mac with Apple Intelligence. Nothing leaves this Mac."
            case .localOnly: "Clean text on this Mac without sending it anywhere."
            }
            let button = NSButton(radioButtonWithTitle: "", target: self, action: #selector(dictationOptionClicked(_:)))
            button.tag = index
            button.setAccessibilityLabel(title)
            dictationOptionButtons[choice] = button
            let badge = choice == .claudeCode ? dictationClaudeBadge : nil
            return Self.radioRow(title: title, detail: SettingsLayout.label(detailText, size: 12, secondary: true),
                                 badge: badge, button: button)
        }
        SettingsLayout.add(SettingsLayout.group(rows), to: dictationOptionsContainer)
    }

    private func updateCopy() {
        if hasMeetings && hasDictation {
            subtitleLabel.stringValue = "Meetings get a summary, and dictated words get polish, from the tools you choose here. You can change this later in Settings."
        } else if hasMeetings {
            subtitleLabel.stringValue = "Meetings get a summary from the tool you choose here. You can change this later in Settings."
        } else {
            subtitleLabel.stringValue = "Choose how dictated words are polished. You can change this later in Settings."
        }
        let polishes = summaryPolishesDictation
        summaryClaudeAPIDetail.stringValue = polishes
            ? "Use your own Anthropic API key. Also polishes dictation."
            : "Use your own Anthropic API key."
        summaryGeminiAPIDetail.stringValue = polishes
            ? "Use your own Google AI Studio API key. Also polishes dictation."
            : "Use your own Google AI Studio API key."
        summaryClaudeCodeDetail.stringValue = polishes
            ? "Use the claude CLI on this Mac. Also polishes dictation with Haiku."
            : "Use the claude CLI on this Mac."
        summaryAppleOnDeviceDetail.stringValue = polishes
            ? "Use Apple Intelligence on this Mac. Also polishes dictation. Nothing leaves this Mac."
            : "Use Apple Intelligence on this Mac. Nothing leaves this Mac."
    }

    private func updateCLIBadges() {
        for cli in [SummaryCLI.claude, .antigravity] {
            let status = installedPath(of: cli) == nil ? "Not installed" : "Installed"
            summaryCLIBadges[cli]?.stringValue = status
            if cli == .claude { dictationClaudeBadge.stringValue = status }
        }
    }

    private func refreshSummarySection() {
        summarySection.isHidden = !hasMeetings
        let chosen = selectedSummaryTool
        for tool in offeredSummaryOptions {
            summaryOptionButtons[tool]?.state = tool == chosen ? .on : .off
        }
        summaryChooseHint.isHidden = chosen != nil

        if let provider = chosen?.provider, provider != .compatible {
            summaryAPIKeys.setVisibleProviders([provider])
            summaryAPIKeys.isHidden = false
            summaryModel.removeAllItems()
            let choices = LLMModel.summaryChoices(for: provider)
            summaryModel.addItems(withTitles: choices.map(\.title))
            summaryModel.selectItem(at: choices.firstIndex(of: settings.summaryModel(for: provider)) ?? -1)
            summaryDictationModelRow.isHidden = !summaryPolishesDictation
            if summaryPolishesDictation {
                populateDictationModel(summaryDictationModel, for: provider)
            }
            summaryModelGroup.isHidden = false
        } else {
            summaryAPIKeys.setVisibleProviders([])
            summaryAPIKeys.isHidden = true
            summaryModelGroup.isHidden = true
        }

        if let cli = chosen?.clis.first, chosen?.provider == nil {
            let note = cli == .claude && summaryPolishesDictation ? "Also polishes dictation with Haiku." : ""
            summaryCLICard.render(cli: cli, path: installedPath(of: cli), installedNote: note)
            summaryCLIGroup.isHidden = false
        } else {
            summaryCLIGroup.isHidden = true
        }
    }

    private func refreshDictationSection() {
        let showSection = showsSeparateDictation
        dictationSection.isHidden = !showSection
        dictationSectionTitle.isHidden = !hasMeetings
        let choice = dictationTool
        for option in offeredDictationOptions {
            dictationOptionButtons[option]?.state = option == choice ? .on : .off
        }

        if showSection, let provider = choice.provider {
            dictationAPIKeys.setVisibleProviders([provider])
            dictationAPIKeys.isHidden = false
            populateDictationModel(dictationModel, for: provider)
            dictationModelGroup.isHidden = false
        } else {
            dictationAPIKeys.setVisibleProviders([])
            dictationAPIKeys.isHidden = true
            dictationModelGroup.isHidden = true
        }

        let showClaudeCode = showSection && choice == .claudeCode
        if showClaudeCode {
            dictationCLICard.render(cli: .claude, path: installedPath(of: .claude), installedNote: "Polishes dictation with Haiku.")
        }
        dictationCLIGroup.isHidden = !showClaudeCode
    }

    private func populateDictationModel(_ popUp: NSPopUpButton, for provider: LLMProvider) {
        popUp.removeAllItems()
        let choices = LLMModel.dictationChoices(for: provider)
        popUp.addItems(withTitles: choices.map(\.title))
        popUp.selectItem(at: choices.firstIndex(of: settings.dictationModel(for: provider)) ?? -1)
    }

    private func installedPath(of cli: SummaryCLI) -> String? {
        cli.installedPath(shellPath: shellPaths.path(for:))
    }

    @objc private func summaryOptionClicked(_ sender: NSButton) {
        guard offeredSummaryOptions.indices.contains(sender.tag) else { return }
        let tool = offeredSummaryOptions[sender.tag]
        settings.summaryTool = tool
        if hasDictation, let matching = tool.matchingPolishTool {
            settings.dictationPolishTool = matching
            onPolishToolChanged?()
        }
        refresh()
        onChange?()
    }

    @objc private func dictationOptionClicked(_ sender: NSButton) {
        guard offeredDictationOptions.indices.contains(sender.tag) else { return }
        settings.dictationPolishTool = offeredDictationOptions[sender.tag]
        onPolishToolChanged?()
        refresh()
        onChange?()
    }

    @objc private func summaryModelChanged() {
        guard let provider = selectedSummaryTool?.provider else { return }
        let choices = LLMModel.summaryChoices(for: provider)
        guard choices.indices.contains(summaryModel.indexOfSelectedItem) else { return }
        settings.setSummaryModel(choices[summaryModel.indexOfSelectedItem])
        onChange?()
    }

    @objc private func dictationModelChanged(_ sender: NSPopUpButton) {
        let provider: LLMProvider? = sender === summaryDictationModel
            ? selectedSummaryTool?.provider
            : dictationTool.provider
        guard let provider else { return }
        let choices = LLMModel.dictationChoices(for: provider)
        guard choices.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.setDictationModel(choices[sender.indexOfSelectedItem])
        refresh()
        onChange?()
    }

    private static func optionTitle(for tool: SummaryTool) -> String {
        switch tool {
        case .claudeAPI: LLMProvider.anthropic.title
        case .geminiAPI: LLMProvider.google.title
        case .claude: SummaryCLI.claude.productName
        case .antigravity: SummaryCLI.antigravity.productName
        case .compatible, .ollama, .appleOnDevice, .automatic: tool.title
        }
    }

    private static func radioRow(title: String, detail: NSTextField, badge: NSTextField?, button: NSButton) -> NSStackView {
        let heading = SettingsLayout.label(title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let copy = SettingsLayout.stack(spacing: 2)
        SettingsLayout.add(heading, to: copy)
        SettingsLayout.add(detail, to: copy)
        copy.setHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        copy.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        var views: [NSView] = [button, copy]
        if let badge {
            badge.setContentHuggingPriority(.required, for: .horizontal)
            badge.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(badge)
        }
        let row = ClickableButtonRow(views: views, button: button)
        row.distribution = .fill
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
        return row
    }
}

@MainActor
private final class CLISetupCard {
    let view: SettingsGlass
    private let title = SettingsLayout.label("")
    private let status = SettingsLayout.label("", size: 12, secondary: true)
    private let detail = SettingsLayout.label("", size: 12, secondary: true)

    init(title initialTitle: String = "") {
        title.stringValue = initialTitle
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.required, for: .horizontal)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
        let top = NSStackView(views: [title, status])
        top.alignment = .centerY
        top.distribution = .fill
        top.spacing = 12
        let stack = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(top, to: stack)
        SettingsLayout.add(detail, to: stack)
        view = SettingsLayout.group([stack])
    }

    func render(cli: SummaryCLI, path: String?, installedNote: String = "") {
        title.stringValue = cli.productName
        status.stringValue = path == nil ? "Not installed" : "Installed"
        if let path {
            let displayPath = (path as NSString).abbreviatingWithTildeInPath
            detail.stringValue = installedNote.isEmpty ? "Found at \(displayPath)." : "Found at \(displayPath). \(installedNote)"
        } else {
            detail.stringValue = "⚠️ \(cli.productName) is not installed. \(cli.setUpHint) "
                + "You can continue now and set this up later in \(SettingsPage.ai.settingsPath)."
        }
    }
}
