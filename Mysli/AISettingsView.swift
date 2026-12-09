import Cocoa

/// Every AI choice: the summary tool and its model, the dictation polish model, the API keys, and
/// whether each command-line tool is installed. The AI page of Settings shows one, and onboarding
/// can show another. Each one reads `Settings` and `APIKeys` again at `refresh()` and after each
/// change of the keys or of the shell paths, so two of them stay correct side by side.
@MainActor
final class AISettingsView: NSStackView {
    enum Place { case setup, settings }

    let summaryTool = NSPopUpButton()
    let summaryModel = NSPopUpButton()
    let dictationModel = NSPopUpButton()
    let apiKeyRows: SettingsAPIKeysView
    private let settings: Settings
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let place: Place
    private let summaryToolMissing = SettingsNote()
    private let dictationToolMissing = SettingsNote()
    private var cliRows: [(cli: SummaryCLI, status: NSTextField, detail: NSTextField)] = []
    private var conditionalRows: [(view: NSView, isShown: () -> Bool)] = []
    private(set) var searchDestinations: [SettingsSearchDestination] = []
    /// Runs after a choice of the user and after each change of the keys.
    var onChange: (() -> Void)?

    var controls: [NSView] {
        [summaryTool] + (showsSummaryModel ? [summaryModel] : []) + (showsDictationModel ? [dictationModel] : [])
            + apiKeyRows.controls
    }

    private var showsSummaryModel: Bool { settings.summaryTool.provider != nil }
    private var showsDictationModel: Bool { apiKeys.saved.contains(.anthropic) }

    init(settings: Settings, apiKeys: APIKeys, shellPaths: ShellToolPaths, place: Place,
         openURL: @escaping (URL) -> Void) {
        self.settings = settings
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.place = place
        apiKeyRows = SettingsAPIKeysView(keys: apiKeys, openURL: openURL)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        let popUps: [(NSPopUpButton, Selector, String)] = [
            (summaryTool, #selector(summaryToolChanged), "Summary tool"),
            (summaryModel, #selector(summaryModelChanged), "Summary model"),
            (dictationModel, #selector(dictationModelChanged), "Polish model")
        ]
        for (popUp, action, label) in popUps {
            popUp.target = self
            popUp.action = action
            popUp.setAccessibilityLabel(label)
        }
        for tool in SummaryTool.allCases {
            summaryTool.addItem(withTitle: tool.title)
            summaryTool.lastItem?.representedObject = tool
        }
        for model in AnthropicModel.dictationChoices {
            dictationModel.addItem(withTitle: model.title)
            dictationModel.lastItem?.representedObject = model
        }
        buildSections()
        // The key rows added their observer first, so their controls are current when `onChange` runs.
        apiKeys.addObserver { [weak self] in
            guard let self else { return }
            refreshKeyDependents()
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

    /// Shows the saved choices and looks for the command-line tools again. Writes nothing. It only reads the
    /// last answer of the login shell, because it runs at each update of the page and a shell takes time.
    func refresh() {
        summaryTool.select(summaryTool.itemArray.first { $0.representedObject as? SummaryTool == settings.summaryTool })
        dictationModel.select(dictationModel.itemArray.first { $0.representedObject as? AnthropicModel == settings.dictationModel })
        for (cli, status, detail) in cliRows {
            let path = cli.installedPath()
            status.stringValue = path == nil ? "Not installed" : "Installed"
            detail.stringValue = path.map { "\(Self.usage(of: cli)) Found at \(($0 as NSString).abbreviatingWithTildeInPath)." }
                ?? "\(Self.usage(of: cli)) \(cli.setUpHint)"
        }
        refreshKeyDependents()
    }

    /// Asks the login shell for the tools again. Call it when the page comes on screen. The page updates
    /// itself when the answer changes a path.
    func lookForTools() {
        Task { [shellPaths] in await shellPaths.lookUp() }
    }

    /// The summary tool in words, with its model when it has one.
    static func summaryToolInWords(_ settings: Settings) -> String {
        let tool = settings.summaryTool
        guard let provider = tool.provider else { return tool.title }
        return "\(tool.title) with \(settings.summaryModel(for: provider).title)"
    }

    /// What polishes dictation, in words, by the rule of `DictationClaudeLauncher`: the Claude API
    /// while a Claude API key is saved, and Claude Code with Haiku otherwise.
    static func polishToolInWords(_ settings: Settings, hasClaudeKey: Bool) -> String {
        if hasClaudeKey { return "\(LLMProvider.anthropic.title) with \(settings.dictationModel.title)" }
        let claude = SummaryCLI.claude
        return claude.installedPath() == nil ? "None" : "\(claude.productName) with Haiku"
    }

    private static func usage(of cli: SummaryCLI) -> String {
        switch cli {
        case .claude: "For summaries with Automatic or Claude Code, and for dictation polish while no Claude API key is saved."
        case .antigravity: "For summaries with Automatic or Antigravity."
        }
    }

    private func buildSections() {
        /// A row with `shownWhen` hides while it is false, and search skips it while it is hidden.
        func row(_ title: String, control: NSView, keywords: [String], shownWhen: (() -> Bool)? = nil) -> NSView {
            let view = SettingsLayout.row(title, control: control)
            if let shownWhen { conditionalRows.append((view, shownWhen)) }
            searchDestinations.append(.init(item: .init(page: .ai, title: title, keywords: keywords),
                                            view: view, control: control,
                                            isAvailable: shownWhen == nil ? { true } : { !view.isHidden }))
            return view
        }
        let summary = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(row("Summary tool", control: summaryTool,
                               keywords: ["provider claude antigravity automatic agy gemini meetings"]), to: summary)
        SettingsLayout.add(row("Summary model", control: summaryModel,
                               keywords: ["model sonnet haiku opus fable gemini hydrogen argon carbon flash lite"],
                               shownWhen: { [unowned self] in showsSummaryModel }), to: summary)
        let dictationModelRow = SettingsLayout.row("Polish model", detail: "Used with your Claude API key.", control: dictationModel)
        let dictationGroup = SettingsLayout.group([dictationModelRow])
        conditionalRows.append((dictationGroup, { [unowned self] in showsDictationModel }))
        searchDestinations.append(.init(item: .init(page: .ai, title: "Polish model", detail: "Used with your Claude API key.",
                                                    keywords: ["model haiku sonnet claude api dictation"]),
                                        view: dictationModelRow, control: dictationModel,
                                        isAvailable: { !dictationGroup.isHidden }))
        searchDestinations += apiKeyRows.searchDestinations
        let tools = SettingsLayout.group([SummaryCLI.claude, .antigravity].map { cli in
            let status = SettingsLayout.label("", secondary: true)
            let detail = SettingsLayout.label("", size: 11, secondary: true)
            cliRows.append((cli, status, detail))
            let view = SettingsLayout.row(cli.productName, secondLine: detail, control: status)
            searchDestinations.append(.init(item: .init(page: .ai, title: cli.productName,
                                                        keywords: ["cli command line terminal install \(cli.rawValue)"]),
                                            view: view))
            return view
        })
        for view in [
            SettingsLayout.sectionTitle("Meeting summaries"), SettingsLayout.group([summary]), summaryToolMissing,
            SettingsNote("Automatic tries Antigravity (Google), then Claude Code (Anthropic), and never uses an API key. An explicit choice uses only that tool. Changes apply when the next job starts."),
            SettingsLayout.sectionTitle("Dictation"), dictationGroup,
            SettingsNote("Dictation uses the Claude API while a Claude API key is saved, and Claude Code with Haiku otherwise."),
            dictationToolMissing,
            SettingsLayout.sectionTitle("API keys"), apiKeyRows,
            SettingsLayout.sectionTitle("Command-line tools"), tools,
            SettingsNote("Mysli looks for each tool in /opt/homebrew/bin, /usr/local/bin, and ~/.local/bin, and then in the PATH of your login shell.")
        ] {
            SettingsLayout.add(view, to: self)
        }
    }

    private func refreshKeyDependents() {
        let hasKey: (LLMProvider) -> Bool = apiKeys.saved.contains
        let later = place == .setup ? " You can continue now and set this up later in \(SettingsPage.ai.settingsPath)." : ""
        summaryToolMissing.show(MissingToolNote.summary(for: settings.summaryTool, hasKey: hasKey).map { $0 + later })
        dictationToolMissing.show(MissingToolNote.dictation(hasKey: hasKey, keyRejected: apiKeys.claudeKey == .rejected)
            .map { $0 + later })
        summaryModel.removeAllItems()
        if let provider = settings.summaryTool.provider {
            let choices = LLMModel.summaryChoices(for: provider)
            summaryModel.addItems(withTitles: choices.map(\.title))
            summaryModel.selectItem(at: choices.firstIndex(of: settings.summaryModel(for: provider)) ?? -1)
        }
        for row in conditionalRows { row.view.isHidden = !row.isShown() }
    }

    @objc private func summaryToolChanged() {
        guard let tool = summaryTool.selectedItem?.representedObject as? SummaryTool else { return }
        settings.summaryTool = tool
        refreshKeyDependents()
        onChange?()
    }

    @objc private func summaryModelChanged() {
        guard let provider = settings.summaryTool.provider else { return }
        let choices = LLMModel.summaryChoices(for: provider)
        guard choices.indices.contains(summaryModel.indexOfSelectedItem) else { return }
        settings.setSummaryModel(choices[summaryModel.indexOfSelectedItem])
        onChange?()
    }

    @objc private func dictationModelChanged() {
        guard let model = dictationModel.selectedItem?.representedObject as? AnthropicModel else { return }
        settings.dictationModel = model
        onChange?()
    }
}
