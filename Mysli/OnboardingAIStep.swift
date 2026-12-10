import Cocoa

/// The AI step of onboarding: explicit tool choices (no Automatic) that reveal only what the
/// chosen option needs, plus the state of the speech models. Never writes a preference until
/// the user clicks an option or changes a model.
@MainActor
final class OnboardingAIStep: NSStackView {
    enum DictationChoice: Equatable, CaseIterable {
        case claudeAPI
        case claudeCode
    }

    static let summaryOptions: [SummaryTool] = [.claudeAPI, .geminiAPI, .claude, .antigravity]

    let speechModels: SpeechModelRow
    let summaryAPIKeys: SettingsAPIKeysView
    let dictationAPIKeys: SettingsAPIKeysView
    let summaryModel = NSPopUpButton()
    let summaryDictationModel = OnboardingAIStep.makeDictationModelPopUp()
    let dictationModel = OnboardingAIStep.makeDictationModelPopUp()
    private(set) var summaryOptionButtons: [SummaryTool: NSButton] = [:]
    private(set) var dictationOptionButtons: [DictationChoice: NSButton] = [:]
    let summarySection = SettingsLayout.stack(spacing: 12)
    let summaryChooseHint = SettingsNote("Choose an option above to see what it needs. You can also continue and set this up later in Settings.")
    let summaryModelGroup: SettingsGlass
    var summaryCLIGroup: SettingsGlass { summaryCLICard.view }
    let dictationSection = SettingsLayout.stack(spacing: 12)
    let dictationChooseHint = SettingsNote("Choose an option above to see what it needs. You can also continue and set this up later in Settings.")
    let dictationModelGroup: SettingsGlass
    var dictationCLIGroup: SettingsGlass { dictationCLICard.view }
    /// Runs after a user choice or after a change of API keys or CLI paths.
    var onChange: (() -> Void)?

    private let settings: Settings
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private var selectedTools: Set<MysliTool>
    private var chosenDictation: DictationChoice?
    private let subtitleLabel = SettingsLayout.label("", secondary: true)
    private let summaryClaudeAPIDetail = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryClaudeCodeDetail = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryCLIBadges: [SummaryCLI: NSTextField]
    private let dictationClaudeBadge = SettingsLayout.label("", size: 12, secondary: true)
    private let summaryDictationModelRow: NSView
    private let summaryCLICard = CLISetupCard()
    private let dictationSectionTitle = SettingsLayout.sectionTitle("Dictation")
    private let dictationCLICard = CLISetupCard(title: SummaryCLI.claude.productName)

    private var hasMeetings: Bool { selectedTools.contains(.meetings) }
    private var hasDictation: Bool { selectedTools.contains(.dictation) }

    private var selectedSummaryTool: SummaryTool? {
        Self.summaryOptions.contains(settings.summaryTool) ? settings.summaryTool : nil
    }

    private var effectiveDictationChoice: DictationChoice? {
        if let chosenDictation { return chosenDictation }
        return apiKeys.saved.contains(.anthropic) ? .claudeAPI : nil
    }

    private var showsSeparateDictation: Bool {
        guard hasDictation else { return false }
        if !hasMeetings { return true }
        return selectedSummaryTool == .geminiAPI || selectedSummaryTool == .antigravity
    }

    var controls: [NSView] {
        var result: [NSView] = []
        if hasMeetings {
            result += Self.summaryOptions.compactMap { summaryOptionButtons[$0] }
            if selectedSummaryTool?.provider != nil {
                result += summaryAPIKeys.controls
                result.append(summaryModel)
                if selectedSummaryTool == .claudeAPI, hasDictation {
                    result.append(summaryDictationModel)
                }
            }
        }
        if showsSeparateDictation {
            result += DictationChoice.allCases.compactMap { dictationOptionButtons[$0] }
            if effectiveDictationChoice == .claudeAPI {
                result += dictationAPIKeys.controls
                result.append(dictationModel)
            }
        }
        return result + speechModels.controls
    }

    init(settings: Settings, apiKeys: APIKeys, shellPaths: ShellToolPaths, speechModels: any SpeechModelDownloading,
         selectedTools: Set<MysliTool> = [.meetings, .dictation], openURL: @escaping (URL) -> Void) {
        self.settings = settings
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.selectedTools = selectedTools
        self.speechModels = SpeechModelRow(models: speechModels, place: .setup)
        summaryAPIKeys = SettingsAPIKeysView(keys: apiKeys, openURL: openURL)
        dictationAPIKeys = SettingsAPIKeysView(keys: apiKeys, providers: [.anthropic], openURL: openURL)
        summaryCLIBadges = [
            .claude: SettingsLayout.label("", size: 12, secondary: true),
            .antigravity: SettingsLayout.label("", size: 12, secondary: true)
        ]

        summaryModel.setAccessibilityLabel("Summary model")

        let summaryModelRow = SettingsLayout.row("Summary model", control: summaryModel)
        summaryDictationModelRow = SettingsLayout.row("Polish model", detail: "Used with your Claude API key.",
                                                      control: summaryDictationModel)
        let summaryModelsStack = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(summaryModelRow, to: summaryModelsStack)
        SettingsLayout.add(summaryDictationModelRow, to: summaryModelsStack)
        summaryModelGroup = SettingsLayout.group([summaryModelsStack])

        dictationModelGroup = SettingsLayout.group([
            SettingsLayout.row("Polish model", detail: "Used with your Claude API key.", control: dictationModel)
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
        updateCopy()
        updateCLIBadges()
        refreshSummarySection()
        refreshDictationSection()
        syncDictationModelPopUps()
    }

    /// Asks the login shell for the tools again. Call it when the step comes on screen.
    func lookForTools() {
        Task { [shellPaths] in await shellPaths.lookUp() }
    }

    private func buildSummarySection() {
        let rows: [NSView] = Self.summaryOptions.enumerated().map { index, tool in
            let button = NSButton(radioButtonWithTitle: "", target: self, action: #selector(summaryOptionClicked(_:)))
            button.tag = index
            button.setAccessibilityLabel(Self.optionTitle(for: tool))
            summaryOptionButtons[tool] = button
            let detail: NSTextField = switch tool {
            case .claudeAPI: summaryClaudeAPIDetail
            case .geminiAPI: SettingsLayout.label("Use your own Google AI Studio API key.", size: 12, secondary: true)
            case .claude: summaryClaudeCodeDetail
            case .antigravity: SettingsLayout.label("Use the agy CLI on this Mac.", size: 12, secondary: true)
            case .automatic: SettingsLayout.label("", size: 12, secondary: true)
            }
            let badge: NSTextField? = switch tool {
            case .claude: summaryCLIBadges[.claude]
            case .antigravity: summaryCLIBadges[.antigravity]
            case .claudeAPI, .geminiAPI, .automatic: nil
            }
            return Self.radioRow(title: Self.optionTitle(for: tool), detail: detail, badge: badge, button: button)
        }
        for view in [
            SettingsLayout.group(rows),
            summaryChooseHint,
            summaryAPIKeys,
            summaryModelGroup,
            summaryCLIGroup
        ] {
            SettingsLayout.add(view, to: summarySection)
        }
    }

    private func buildDictationSection() {
        let rows: [NSView] = DictationChoice.allCases.enumerated().map { index, choice in
            let title = switch choice {
            case .claudeAPI: LLMProvider.anthropic.title
            case .claudeCode: SummaryCLI.claude.productName
            }
            let detailText = switch choice {
            case .claudeAPI: "Use your own Anthropic API key."
            case .claudeCode: "Use the claude CLI with Haiku on this Mac."
            }
            let button = NSButton(radioButtonWithTitle: "", target: self, action: #selector(dictationOptionClicked(_:)))
            button.tag = index
            button.setAccessibilityLabel(title)
            dictationOptionButtons[choice] = button
            let badge = choice == .claudeCode ? dictationClaudeBadge : nil
            return Self.radioRow(title: title, detail: SettingsLayout.label(detailText, size: 12, secondary: true),
                                 badge: badge, button: button)
        }
        for view in [
            dictationSectionTitle,
            SettingsLayout.group(rows),
            dictationChooseHint,
            dictationAPIKeys,
            dictationModelGroup,
            dictationCLIGroup
        ] {
            SettingsLayout.add(view, to: dictationSection)
        }
    }

    private func updateCopy() {
        if hasMeetings && hasDictation {
            subtitleLabel.stringValue = "Meetings get a summary, and dictated words get polish, from the tools you choose here. You can change this later in Settings."
        } else if hasMeetings {
            subtitleLabel.stringValue = "Meetings get a summary from the tool you choose here. You can change this later in Settings."
        } else {
            subtitleLabel.stringValue = "Dictated words get polish from Claude. You can change this later in Settings."
        }
        summaryClaudeAPIDetail.stringValue = hasDictation
            ? "Use your own Anthropic API key. Also polishes dictation."
            : "Use your own Anthropic API key."
        summaryClaudeCodeDetail.stringValue = hasDictation
            ? "Use the claude CLI on this Mac. Also polishes dictation with Haiku."
            : "Use the claude CLI on this Mac."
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
        for tool in Self.summaryOptions {
            summaryOptionButtons[tool]?.state = tool == chosen ? .on : .off
        }
        summaryChooseHint.isHidden = chosen != nil

        if let provider = chosen?.provider {
            summaryAPIKeys.setVisibleProviders([provider])
            summaryAPIKeys.isHidden = false
            summaryModel.removeAllItems()
            let choices = LLMModel.summaryChoices(for: provider)
            summaryModel.addItems(withTitles: choices.map(\.title))
            summaryModel.selectItem(at: choices.firstIndex(of: settings.summaryModel(for: provider)) ?? -1)
            summaryDictationModelRow.isHidden = !(chosen == .claudeAPI && hasDictation)
            summaryModelGroup.isHidden = false
        } else {
            summaryAPIKeys.setVisibleProviders([])
            summaryAPIKeys.isHidden = true
            summaryModelGroup.isHidden = true
        }

        if let cli = chosen?.clis.first, chosen?.provider == nil {
            let note = cli == .claude && hasDictation ? "Also polishes dictation with Haiku." : ""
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
        let choice = effectiveDictationChoice
        for option in DictationChoice.allCases {
            dictationOptionButtons[option]?.state = option == choice ? .on : .off
        }
        dictationChooseHint.isHidden = hasMeetings || choice != nil

        let showClaudeAPI = showSection && choice == .claudeAPI
        dictationAPIKeys.setVisibleProviders(showClaudeAPI ? [.anthropic] : [])
        dictationAPIKeys.isHidden = !showClaudeAPI
        dictationModelGroup.isHidden = !showClaudeAPI

        let showClaudeCode = showSection && choice == .claudeCode
        if showClaudeCode {
            let note = apiKeys.saved.contains(.anthropic)
                ? "A Claude API key is currently saved, so dictation uses the Claude API until you remove that key in \(SettingsPage.ai.settingsPath)."
                : "Polishes dictation with Haiku."
            dictationCLICard.render(cli: .claude, path: installedPath(of: .claude), installedNote: note)
        }
        dictationCLIGroup.isHidden = !showClaudeCode
    }

    private func syncDictationModelPopUps() {
        for popUp in [summaryDictationModel, dictationModel] {
            popUp.select(popUp.itemArray.first { $0.representedObject as? AnthropicModel == settings.dictationModel })
        }
    }

    private func installedPath(of cli: SummaryCLI) -> String? {
        cli.installedPath(shellPath: shellPaths.path(for:))
    }

    @objc private func summaryOptionClicked(_ sender: NSButton) {
        guard Self.summaryOptions.indices.contains(sender.tag) else { return }
        settings.summaryTool = Self.summaryOptions[sender.tag]
        refresh()
        onChange?()
    }

    @objc private func dictationOptionClicked(_ sender: NSButton) {
        guard DictationChoice.allCases.indices.contains(sender.tag) else { return }
        chosenDictation = DictationChoice.allCases[sender.tag]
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
        guard let model = sender.selectedItem?.representedObject as? AnthropicModel else { return }
        settings.dictationModel = model
        syncDictationModelPopUps()
        onChange?()
    }

    private static func optionTitle(for tool: SummaryTool) -> String {
        switch tool {
        case .claudeAPI: LLMProvider.anthropic.title
        case .geminiAPI: LLMProvider.google.title
        case .claude: SummaryCLI.claude.productName
        case .antigravity: SummaryCLI.antigravity.productName
        case .automatic: tool.title
        }
    }

    private static func makeDictationModelPopUp() -> NSPopUpButton {
        let popUp = NSPopUpButton()
        popUp.setAccessibilityLabel("Polish model")
        for model in AnthropicModel.dictationChoices {
            popUp.addItem(withTitle: model.title)
            popUp.lastItem?.representedObject = model
        }
        return popUp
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
