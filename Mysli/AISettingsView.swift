import Cocoa

/// Every AI choice: the summary tool and its model, the dictation polish tool and its model, the API
/// keys, and whether each command-line tool is installed. The AI page of Settings shows one. It reads
/// `Settings` and `APIKeys` again at `refresh()` and after each change of the keys or of the shell paths.
@MainActor
final class AISettingsView: NSStackView {
    let summaryTool = NSPopUpButton()
    let summaryModel = NSPopUpButton()
    let dictationPolishTool = NSPopUpButton()
    let dictationModel = NSPopUpButton()
    let apiKeyRows: SettingsAPIKeysView
    private let settings: Settings
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let onDeviceAvailable: @MainActor () -> Bool
    private let summaryToolMissing = SettingsNote()
    private let dictationToolMissing = SettingsNote()
    private let dictationNote = SettingsNote()
    private var cliRows: [(cli: SummaryCLI, status: NSTextField, detail: NSTextField)] = []
    private var conditionalRows: [(view: NSView, isShown: () -> Bool)] = []
    private(set) var searchDestinations: [SettingsSearchDestination] = []
    /// Runs after a choice of the user and after each change of the keys.
    var onChange: (() -> Void)?
    /// Runs after the user changes the dictation polish tool.
    var onPolishToolChanged: (() -> Void)?

    var controls: [NSView] {
        [summaryTool] + (showsSummaryModel ? [summaryModel] : [])
            + [dictationPolishTool] + (showsDictationModel ? [dictationModel] : [])
            + apiKeyRows.controls
    }

    private var showsSummaryModel: Bool { settings.summaryTool.provider != nil }
    private var showsDictationModel: Bool { polishTool.provider != nil }
    private var polishTool: DictationPolishTool { settings.dictationPolishToolInEffect(keys: apiKeys) }

    init(settings: Settings, apiKeys: APIKeys, shellPaths: ShellToolPaths,
         onDeviceAvailable: @escaping @MainActor () -> Bool = { false },
         openURL: @escaping (URL) -> Void) {
        self.settings = settings
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.onDeviceAvailable = onDeviceAvailable
        apiKeyRows = SettingsAPIKeysView(keys: apiKeys, openURL: openURL)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        dictationPolishTool.autoenablesItems = false
        let popUps: [(NSPopUpButton, Selector, String)] = [
            (summaryTool, #selector(summaryToolChanged), "Summary tool"),
            (summaryModel, #selector(summaryModelChanged), "Summary model"),
            (dictationPolishTool, #selector(dictationPolishToolChanged), "Polish tool"),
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
        for (cli, status, detail) in cliRows {
            let path = cli.installedPath(shellPath: shellPaths.path(for:))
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

    /// The dictation polish tool in effect in words, with its model when it has one.
    static func polishToolInWords(_ settings: Settings, keys: APIKeys) -> String {
        let tool = settings.dictationPolishToolInEffect(keys: keys)
        guard let provider = tool.provider else { return tool.title }
        return "\(tool.title) with \(settings.dictationModel(for: provider).title)"
    }

    private static func usage(of cli: SummaryCLI) -> String {
        switch cli {
        case .claude: "For summaries with Automatic or Claude Code, and for dictation when Polish tool is Claude Code."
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
        let dictation = SettingsLayout.stack(spacing: 6)
        SettingsLayout.add(row("Polish tool", control: dictationPolishTool,
                               keywords: ["provider claude gemini api code apple on-device intelligence local dictation polish"]), to: dictation)
        SettingsLayout.add(row("Polish model", control: dictationModel,
                               keywords: ["model haiku sonnet gemini hydrogen flash lite claude api dictation"],
                               shownWhen: { [unowned self] in showsDictationModel }), to: dictation)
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
            SettingsLayout.sectionTitle("Dictation"), SettingsLayout.group([dictation]), dictationToolMissing,
            dictationNote,
            SettingsLayout.sectionTitle("API keys"), apiKeyRows,
            SettingsLayout.sectionTitle("Command-line tools"), tools,
            SettingsNote("\(Bundle.main.appName) looks for each tool in /opt/homebrew/bin, /usr/local/bin, and ~/.local/bin, and then in the PATH of your login shell.")
        ] {
            SettingsLayout.add(view, to: self)
        }
    }

    /// Selects the polish tool too: without a stored choice, the Anthropic key decides it.
    private func refreshKeyDependents() {
        let hasKey: (LLMProvider) -> Bool = apiKeys.saved.contains
        let keyRejected: (LLMProvider) -> Bool = { [apiKeys] in apiKeys.keyState(for: $0) == .rejected }
        let onDeviceReady = onDeviceAvailable()
        let tool = polishTool
        dictationPolishTool.removeAllItems()
        for option in DictationPolishTool.allCases {
            let offered: Bool = switch option {
            case .claudeAPI, .geminiAPI, .claudeCode, .localOnly: true
            case .appleOnDevice: onDeviceReady
            }
            guard offered || option == tool else { continue }
            dictationPolishTool.addItem(withTitle: option.title)
            dictationPolishTool.lastItem?.representedObject = option
            dictationPolishTool.lastItem?.isEnabled = offered
        }
        dictationPolishTool.select(dictationPolishTool.itemArray.first { $0.representedObject as? DictationPolishTool == tool })
        dictationNote.show(onDeviceReady || tool == .appleOnDevice
            ? "Claude API and Gemini API use your saved key. Claude Code uses the claude CLI with Haiku. Apple on-device polishes text on this Mac without sending it anywhere. Local only cleans text on this Mac without any model."
            : "Claude API and Gemini API use your saved key. Claude Code uses the claude CLI with Haiku. Local only cleans text on this Mac without sending it anywhere.")
        summaryToolMissing.show(MissingToolNote.summary(for: settings.summaryTool, hasKey: hasKey, shellPaths: shellPaths))
        dictationToolMissing.show(MissingToolNote.dictation(for: tool, hasKey: hasKey, keyRejected: keyRejected,
                                                            shellPaths: shellPaths, onDeviceAvailable: onDeviceReady))
        summaryModel.removeAllItems()
        if let provider = settings.summaryTool.provider {
            let choices = LLMModel.summaryChoices(for: provider)
            summaryModel.addItems(withTitles: choices.map(\.title))
            summaryModel.selectItem(at: choices.firstIndex(of: settings.summaryModel(for: provider)) ?? -1)
        }
        dictationModel.removeAllItems()
        if let provider = tool.provider {
            let choices = LLMModel.dictationChoices(for: provider)
            dictationModel.addItems(withTitles: choices.map(\.title))
            dictationModel.selectItem(at: choices.firstIndex(of: settings.dictationModel(for: provider)) ?? -1)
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

    @objc private func dictationPolishToolChanged() {
        guard let tool = dictationPolishTool.selectedItem?.representedObject as? DictationPolishTool else { return }
        settings.dictationPolishTool = tool
        refreshKeyDependents()
        onPolishToolChanged?()
        onChange?()
    }

    @objc private func dictationModelChanged() {
        guard let provider = polishTool.provider else { return }
        let choices = LLMModel.dictationChoices(for: provider)
        guard choices.indices.contains(dictationModel.indexOfSelectedItem) else { return }
        settings.setDictationModel(choices[dictationModel.indexOfSelectedItem])
        onChange?()
    }
}
