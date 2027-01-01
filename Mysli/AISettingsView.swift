import Cocoa

/// Adaptive AI settings: choose a summary tool and see only the models, API key, or
/// command-line tool setup that it needs. Dictation follows the summary tool when compatible, or can
/// use a separate tool. Any saved API key for an unselected provider stays tucked in a collapsed
/// `OtherSavedAPIKeysView` disclosure so it can still be removed without cluttering the page.
///
/// Reads `Settings` and `APIKeys` at `refresh()` and after each key or shell-path change without
/// writing any preference until the user interacts with a control.
@MainActor
final class AISettingsView: NSStackView {
    @MainActor
    private final class CLIRow {
        let cli: SummaryCLI
        let view: NSView
        let status: NSTextField
        let detail: NSTextField

        init(cli: SummaryCLI) {
            self.cli = cli
            status = SettingsLayout.label("", secondary: true)
            detail = SettingsLayout.label("", size: 11, secondary: true)
            view = SettingsLayout.row(cli.productName, secondLine: detail, control: status)
        }

        func render(shellPaths: ShellToolPaths, installedNote: String) {
            let path = cli.installedPath(shellPath: shellPaths.path(for:))
            status.stringValue = path == nil ? "Not installed" : "Installed"
            if let path {
                let displayPath = (path as NSString).abbreviatingWithTildeInPath
                detail.stringValue = installedNote.isEmpty
                    ? "Found at \(displayPath)."
                    : "Found at \(displayPath). \(installedNote)"
            } else {
                detail.stringValue = "⚠️ \(cli.setUpHint)"
            }
        }
    }

    @MainActor
    private final class DictationCLICard: NSStackView {
        let row = CLIRow(cli: .claude)
        let pathNote = SettingsNote()

        init() {
            super.init(frame: .zero)
            orientation = .vertical
            alignment = .leading
            spacing = 8
            SettingsLayout.add(SettingsLayout.group([row.view]), to: self)
            SettingsLayout.add(pathNote, to: self)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    }

    /// Defers constructing an optional section until it is first shown or inspected, avoiding
    /// unneeded `NSGlassEffectView` / `NSSecureTextField` allocations when building search catalogs.
    @MainActor
    private final class LazyViewSlot<Content: NSView>: NSStackView {
        private let build: () -> Content
        private(set) var made: Content?

        var content: Content {
            if let made { return made }
            let view = build()
            view.isHidden = isHidden
            SettingsLayout.add(view, to: self)
            made = view
            return view
        }

        init(build: @escaping () -> Content) {
            self.build = build
            super.init(frame: .zero)
            orientation = .vertical
            alignment = .leading
            spacing = 0
            isHidden = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        func hide(_ reset: ((Content) -> Void)? = nil) {
            isHidden = true
            if let made {
                reset?(made)
                made.isHidden = true
            }
        }

        func show(_ configure: (Content) -> Void) {
            let view = content
            configure(view)
            view.isHidden = false
            isHidden = false
        }
    }

    let summaryTool = NSPopUpButton()
    let summaryModel = NSPopUpButton()
    let summaryDictationModel = NSPopUpButton()
    let useDifferentDictationTool = NSSwitch()
    let dictationPolishTool = NSPopUpButton()
    let dictationModel = NSPopUpButton()
    let summaryToolMissing = SettingsNote()
    let dictationToolMissing = SettingsNote()
    let summaryCLISection = SettingsLayout.stack(spacing: 8)
    private(set) var searchDestinations: [SettingsSearchDestination] = []

    var summaryAPIKeys: SettingsAPIKeysView { summaryAPIKeysSlot.content }
    var dictationAPIKeys: SettingsAPIKeysView { dictationAPIKeysSlot.content }
    var ollamaSection: OllamaSettingsView { ollamaSlot.content }
    var dictationCLISection: NSView { dictationCLISlot }
    var otherSavedKeysSection: OtherSavedAPIKeysView { otherSavedKeysSlot.content }
    var otherSavedKeysDisclosure: NSButton { otherSavedKeysSlot.content.disclosure }
    var otherSavedKeyRemoveButtons: [LLMProvider: NSButton] { otherSavedKeysSlot.content.removeButtons }

    /// Runs after a choice of the user and after each change of the keys or shell paths.
    var onChange: (() -> Void)?
    /// Runs after the user changes the dictation polish tool.
    var onPolishToolChanged: (() -> Void)?

    private let settings: Settings
    private let apiKeys: APIKeys
    private let shellPaths: ShellToolPaths
    private let ollamaModels: OllamaModels
    private let onDeviceAvailable: @MainActor () -> Bool

    private let summarySolutionDetail = SettingsLayout.label("", size: 11, secondary: true)
    private let differentDictationDetail = SettingsLayout.label("", size: 11, secondary: true)
    private let dictationNote = SettingsNote()
    private let summaryCLIPATHNote = SettingsNote()

    private let summarySolutionRow: NSView
    private let summaryModelRow: NSView
    private let summaryDictationModelRow: NSView
    private let differentDictationRow: NSView
    private let dictationOverrideSeparator = AISettingsView.separator()
    private let dictationToolRow: NSView
    private let dictationModelRow: NSView

    private let summaryCLIRows: [SummaryCLI: CLIRow]
    private let summaryCLISeparator = AISettingsView.separator()

    private let summaryAPIKeysSlot: LazyViewSlot<SettingsAPIKeysView>
    private let compatibleSlot: LazyViewSlot<CompatibleSettingsView>
    private let ollamaSlot: LazyViewSlot<OllamaSettingsView>
    private let dictationAPIKeysSlot: LazyViewSlot<SettingsAPIKeysView>
    private let dictationCLISlot: LazyViewSlot<DictationCLICard>
    private let otherSavedKeysSlot: LazyViewSlot<OtherSavedAPIKeysView>

    /// In-memory only: keeps the Dictation picker expanded when the user toggles the override on or
    /// searches for Polish tool, without writing any preference until they pick a tool.
    private var dictationOverrideRequested = false

    var canUnifyDictation: Bool {
        guard let matching = settings.summaryTool.matchingPolishTool else { return false }
        return matching.isOffered(onDeviceAvailable: onDeviceAvailable()) || polishTool == matching
    }

    var showsSeparateDictation: Bool {
        guard let matching = settings.summaryTool.matchingPolishTool else { return true }
        return dictationOverrideRequested || polishTool != matching
    }

    var visibleSummaryCLIs: [SummaryCLI] { settings.summaryTool.clis }

    var activeProviders: Set<LLMProvider> {
        var result: Set<LLMProvider> = []
        if let provider = settings.summaryTool.provider { result.insert(provider) }
        if let provider = polishTool.provider { result.insert(provider) }
        return result
    }

    var inactiveSavedProviders: Set<LLMProvider> {
        apiKeys.saved.union(apiKeys.unreadable).subtracting(activeProviders)
    }

    var controls: [NSView] {
        var result: [NSView] = [summaryTool]
        if showsSummaryModel {
            result.append(summaryModel)
            if !showsSeparateDictation { result.append(summaryDictationModel) }
            result += summaryAPIKeysSlot.made?.controls ?? []
        }
        if settings.summaryTool == .compatible { result += compatibleSlot.content.controls }
        if settings.summaryTool == .ollama { result += ollamaSection.controls }
        if canUnifyDictation { result.append(useDifferentDictationTool) }
        if showsSeparateDictation {
            result.append(dictationPolishTool)
            if showsDictationModel { result.append(dictationModel) }
            result += dictationAPIKeysSlot.made?.controls ?? []
        }
        result += otherSavedKeysSlot.made?.controls ?? []
        return result
    }

    private var showsSummaryModel: Bool { settings.summaryTool.provider != nil && settings.summaryTool != .compatible }
    private var showsDictationModel: Bool { polishTool.provider != nil }
    private var showsDictationCLI: Bool {
        showsSeparateDictation && polishTool == .claudeCode && !settings.summaryTool.clis.contains(.claude)
    }
    private var polishTool: DictationPolishTool { settings.dictationPolishToolInEffect(keys: apiKeys) }

    init(settings: Settings, apiKeys: APIKeys, shellPaths: ShellToolPaths, ollamaModels: OllamaModels,
         onDeviceAvailable: @escaping @MainActor () -> Bool = { false },
         openURL: @escaping (URL) -> Void) {
        self.settings = settings
        self.apiKeys = apiKeys
        self.shellPaths = shellPaths
        self.ollamaModels = ollamaModels
        self.onDeviceAvailable = onDeviceAvailable

        summarySolutionRow = SettingsLayout.row("Summary tool", secondLine: summarySolutionDetail, control: summaryTool)
        summaryModelRow = SettingsLayout.row("Summary model", control: summaryModel)
        summaryDictationModelRow = SettingsLayout.row("Polish model", detail: "Used for dictation polish.",
                                                      control: summaryDictationModel)
        differentDictationRow = SettingsLayout.row("Use a different tool for dictation",
                                                   secondLine: differentDictationDetail,
                                                   control: useDifferentDictationTool)
        dictationToolRow = SettingsLayout.row("Polish tool", control: dictationPolishTool)
        dictationModelRow = SettingsLayout.row("Polish model", control: dictationModel)

        let agyRow = CLIRow(cli: .antigravity)
        let claudeRow = CLIRow(cli: .claude)
        summaryCLIRows = [.antigravity: agyRow, .claude: claudeRow]

        summaryAPIKeysSlot = LazyViewSlot {
            let view = SettingsAPIKeysView(keys: apiKeys, openURL: openURL)
            view.setVisibleProviders([])
            return view
        }
        var onConnectionChange: (() -> Void)?
        compatibleSlot = LazyViewSlot {
            let view = CompatibleSettingsView(settings: settings, keys: apiKeys)
            view.onChange = { onConnectionChange?() }
            return view
        }
        ollamaSlot = LazyViewSlot {
            let view = OllamaSettingsView(settings: settings, models: ollamaModels)
            view.onChange = { onConnectionChange?() }
            return view
        }
        dictationAPIKeysSlot = LazyViewSlot {
            let view = SettingsAPIKeysView(keys: apiKeys, openURL: openURL)
            view.setVisibleProviders([])
            return view
        }
        dictationCLISlot = LazyViewSlot { DictationCLICard() }
        var onOtherKeysChange: (() -> Void)?
        var otherKeysFocusFallback: (() -> NSView?)?
        otherSavedKeysSlot = LazyViewSlot {
            let view = OtherSavedAPIKeysView(apiKeys: apiKeys)
            view.onChange = { onOtherKeysChange?() }
            view.focusFallback = { otherKeysFocusFallback?() }
            return view
        }

        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8

        onConnectionChange = { [weak self] in self?.onChange?() }
        onOtherKeysChange = { [weak self] in self?.onChange?() }
        otherKeysFocusFallback = { [weak self] in
            self?.controls.first { !$0.isHiddenOrHasHiddenAncestor }
        }

        configureControls()
        buildLayout(agyRow: agyRow, claudeRow: claudeRow)
        buildSearchDestinations()

        // Refresh lazily built key views before `onChange` runs, because they register their own
        // `apiKeys` observers after this one and `updateKeyViewLoop()` reads their `controls`.
        apiKeys.addObserver { [weak self] in
            guard let self else { return }
            summaryAPIKeysSlot.made?.refresh()
            dictationAPIKeysSlot.made?.refresh()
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

    /// Shows the saved choices and looks at the command-line tools again. Writes nothing. It only reads the
    /// last answer of the login shell, because it runs at each update of the page and a shell takes time.
    func refresh() {
        refreshKeyDependents()
    }

    /// Asks the login shell for the tools again, and Ollama for its models when it is the summary tool. Call
    /// it when the page comes on screen. The page updates itself after an answer.
    func lookForTools() {
        Task { [shellPaths] in await shellPaths.lookUp() }
        if settings.summaryTool == .ollama { ollamaModels.refresh() }
    }

    /// The summary tool in words, with its model when it has one.
    static func summaryToolInWords(_ settings: Settings) -> String {
        let tool = settings.summaryTool
        if tool == .ollama { return settings.ollamaChoice.inWords }
        guard let provider = tool.provider else { return tool.title }
        return "\(tool.title) with \(settings.summaryModel(for: provider).title)"
    }

    /// The dictation polish tool in effect in words, with its model when it has one.
    static func polishToolInWords(_ settings: Settings, keys: APIKeys) -> String {
        let tool = settings.dictationPolishToolInEffect(keys: keys)
        guard let provider = tool.provider else { return tool.title }
        return "\(tool.title) with \(settings.dictationModel(for: provider).title)"
    }

    private func configureControls() {
        summaryTool.autoenablesItems = false
        dictationPolishTool.autoenablesItems = false
        let popUps: [(NSPopUpButton, Selector, String)] = [
            (summaryTool, #selector(summaryToolChanged), "Summary tool"),
            (summaryModel, #selector(summaryModelChanged), "Summary model"),
            (summaryDictationModel, #selector(dictationModelChanged(_:)), "Polish model"),
            (dictationPolishTool, #selector(dictationPolishToolChanged), "Polish tool"),
            (dictationModel, #selector(dictationModelChanged(_:)), "Polish model")
        ]
        for (popUp, action, label) in popUps {
            popUp.target = self
            popUp.action = action
            popUp.setAccessibilityLabel(label)
        }
        useDifferentDictationTool.target = self
        useDifferentDictationTool.action = #selector(useDifferentDictationToolChanged)
        useDifferentDictationTool.setAccessibilityLabel("Use a different tool for dictation")
    }

    private func buildLayout(agyRow: CLIRow, claudeRow: CLIRow) {
        let summaryStack = SettingsLayout.stack(spacing: 6)
        for view in [summarySolutionRow, summaryModelRow, summaryDictationModelRow] {
            SettingsLayout.add(view, to: summaryStack)
        }
        let summaryCLIStack = SettingsLayout.stack(spacing: 6)
        for view in [agyRow.view, summaryCLISeparator, claudeRow.view] {
            SettingsLayout.add(view, to: summaryCLIStack)
        }
        SettingsLayout.add(SettingsLayout.group([summaryCLIStack]), to: summaryCLISection)
        SettingsLayout.add(summaryCLIPATHNote, to: summaryCLISection)

        let dictationStack = SettingsLayout.stack(spacing: 6)
        for view in [differentDictationRow, dictationOverrideSeparator, dictationToolRow, dictationModelRow] {
            SettingsLayout.add(view, to: dictationStack)
        }

        for view in [
            SettingsLayout.group([summaryStack]), summaryToolMissing, summaryAPIKeysSlot, compatibleSlot, ollamaSlot, summaryCLISection,
            SettingsLayout.sectionTitle("Dictation"),
            SettingsLayout.group([dictationStack]), dictationToolMissing, dictationNote,
            dictationAPIKeysSlot, dictationCLISlot, otherSavedKeysSlot
        ] {
            SettingsLayout.add(view, to: self)
        }
    }

    private func buildSearchDestinations() {
        searchDestinations = [
            .init(item: .init(page: .ai, title: "Summary tool",
                              keywords: ["summary tool provider claude antigravity automatic agy gemini ollama local apple on-device intelligence meetings ai solution"]),
                  view: summarySolutionRow, control: summaryTool),
            .init(item: .init(page: .ai, title: "Summary model",
                              keywords: ["model sonnet haiku opus fable gemini hydrogen argon carbon flash lite"]),
                  view: summaryModelRow, control: summaryModel,
                  isAvailable: { [weak self] in self?.showsSummaryModel == true }),
            .init(item: .init(page: .ai, title: "Ollama model", keywords: ["summary local llm refresh"]),
                  isAvailable: { [weak self] in self?.settings.summaryTool == .ollama },
                  target: { [unowned self] in .init(view: ollamaSection.modelRow, control: ollamaSection.model) }),
            .init(item: .init(page: .ai, title: "Ollama port", keywords: ["local llm server address"]),
                  isAvailable: { [weak self] in self?.settings.summaryTool == .ollama },
                  target: { [unowned self] in .init(view: ollamaSection.portRow, control: ollamaSection.port) }),
            .init(item: .init(page: .ai, title: "Use a different tool for dictation",
                              keywords: ["dictation override separate polish tool"]),
                  view: differentDictationRow, control: useDifferentDictationTool,
                  isAvailable: { [weak self] in self?.canUnifyDictation == true }),
            .init(item: .init(page: .ai, title: "Polish tool",
                              keywords: ["provider claude gemini api code apple on-device intelligence local dictation polish"]),
                  view: dictationToolRow, control: dictationPolishTool,
                  reveal: { [weak self] in self?.revealSeparateDictation() }),
            .init(item: .init(page: .ai, title: "Polish model",
                              keywords: ["model haiku sonnet gemini hydrogen flash lite claude api dictation"]),
                  isAvailable: { [weak self] in self?.showsDictationModel == true },
                  target: { [unowned self] in
                      showsSeparateDictation
                          ? .init(view: dictationModelRow, control: dictationModel)
                          : .init(view: summaryDictationModelRow, control: summaryDictationModel)
                  })
        ]
        for provider in LLMProvider.allCases {
            searchDestinations.append(.init(
                item: .init(page: .ai, title: provider.title, detail: provider.keyUsage,
                            keywords: [provider.searchWords]),
                isAvailable: { [weak self] in
                    guard let self else { return false }
                    return activeProviders.contains(provider) || inactiveSavedProviders.contains(provider)
                },
                target: { [unowned self] in
                    if let keys = summaryAPIKeysSlot.made, keys.visibleProviders.contains(provider),
                       let target = keys.searchTarget(for: provider) {
                        return target
                    }
                    if let keys = dictationAPIKeysSlot.made, keys.visibleProviders.contains(provider),
                       let target = keys.searchTarget(for: provider) {
                        return target
                    }
                    if let target = otherSavedKeysSlot.content.searchTarget(for: provider) {
                        return target
                    }
                    return .init(view: summarySolutionRow, control: summaryTool)
                }
            ))
        }
        for cli in [SummaryCLI.claude, .antigravity] {
            searchDestinations.append(.init(
                item: .init(page: .ai, title: cli.productName,
                            keywords: ["cli command line terminal install \(cli.rawValue)"]),
                isAvailable: { [weak self] in
                    guard let self else { return false }
                    return settings.summaryTool.clis.contains(cli) || (cli == .claude && showsDictationCLI)
                },
                target: { [unowned self] in
                    if settings.summaryTool.clis.contains(cli), let row = summaryCLIRows[cli] {
                        return .init(view: row.view)
                    }
                    return .init(view: dictationCLISlot.content.row.view)
                }
            ))
        }
    }

    private func revealSeparateDictation() {
        guard canUnifyDictation, !showsSeparateDictation else { return }
        dictationOverrideRequested = true
        refreshKeyDependents()
        onChange?()
    }

    /// Updates all dynamic controls, API key cards, CLI cards, and notes for the current state. Writes nothing.
    private func refreshKeyDependents() {
        let hasKey: (LLMProvider) -> Bool = apiKeys.saved.contains
        let keyRejected: (LLMProvider) -> Bool = { [apiKeys] in apiKeys.keyState(for: $0) == .rejected }
        let tool = polishTool
        let summary = settings.summaryTool
        let separate = showsSeparateDictation

        refreshSummarySection(summary: summary, polish: tool, unified: !separate,
                              hasKey: hasKey, keyRejected: keyRejected)
        refreshDictationSection(summary: summary, polish: tool, separate: separate,
                                hasKey: hasKey, keyRejected: keyRejected)
        refreshOtherSavedKeys()
    }

    private func refreshSummarySection(summary: SummaryTool, polish: DictationPolishTool, unified: Bool,
                                       hasKey: (LLMProvider) -> Bool, keyRejected: (LLMProvider) -> Bool) {
        let onDeviceReady = onDeviceAvailable()
        summaryTool.removeAllItems()
        for option in SummaryTool.explicitChoices {
            let offered = option.isOffered(onDeviceAvailable: onDeviceReady)
            guard offered || option == summary else { continue }
            summaryTool.addItem(withTitle: option.title)
            summaryTool.lastItem?.representedObject = option
            summaryTool.lastItem?.isEnabled = offered
        }
        summaryTool.menu?.addItem(.separator())
        summaryTool.addItem(withTitle: SummaryTool.automatic.title)
        summaryTool.lastItem?.representedObject = SummaryTool.automatic
        summaryTool.select(summaryTool.itemArray.first { $0.representedObject as? SummaryTool == summary })

        summarySolutionDetail.stringValue = Self.summarySolutionDescription(for: summary, unified: unified)
        summaryModelRow.isHidden = !showsSummaryModel
        summaryDictationModelRow.isHidden = !(showsSummaryModel && unified)
        summaryModel.removeAllItems()
        if summary == .compatible { compatibleSlot.show { $0.refresh() } } else { compatibleSlot.hide { $0.key.stringValue = "" } }
        if let provider = summary.provider, provider != .compatible {
            let choices = LLMModel.summaryChoices(for: provider)
            summaryModel.addItems(withTitles: choices.map(\.title))
            summaryModel.selectItem(at: choices.firstIndex(of: settings.summaryModel(for: provider)) ?? -1)
            populateDictationModel(summaryDictationModel, for: provider)
            summaryAPIKeysSlot.show { keysView in
                keysView.setVisibleProviders([provider])
                keysView.setShowsFooterNote(true)
            }
        } else {
            summaryAPIKeysSlot.hide { $0.setVisibleProviders([]) }
        }
        if summary == .ollama { ollamaSlot.show { $0.refresh() } } else { ollamaSlot.hide() }

        summaryToolMissing.show(Self.summaryWarning(for: summary, unified: unified,
                                                    hasKey: hasKey, keyRejected: keyRejected,
                                                    shellPaths: shellPaths, onDeviceAvailable: onDeviceReady))

        let summaryCLIs = summary.clis
        summaryCLISection.isHidden = summaryCLIs.isEmpty
        if !summaryCLIs.isEmpty {
            for cli in [SummaryCLI.antigravity, .claude] {
                guard let row = summaryCLIRows[cli] else { continue }
                let visible = summaryCLIs.contains(cli)
                row.view.isHidden = !visible
                if visible {
                    let note: String = switch (cli, summary, unified, polish) {
                    case (.claude, .claude, true, _): "Also polishes dictation with Haiku."
                    case (.claude, .automatic, _, .claudeCode): "Also used for dictation with Haiku."
                    default: ""
                    }
                    row.render(shellPaths: shellPaths, installedNote: note)
                }
            }
            summaryCLISeparator.isHidden = summaryCLIs.count < 2
            summaryCLIPATHNote.show(Self.cliPathNote(for: summaryCLIs))
        }
    }

    private func refreshDictationSection(summary: SummaryTool, polish: DictationPolishTool, separate: Bool,
                                         hasKey: (LLMProvider) -> Bool, keyRejected: (LLMProvider) -> Bool) {
        let onDeviceReady = onDeviceAvailable()
        differentDictationRow.isHidden = !canUnifyDictation
        useDifferentDictationTool.state = separate ? .on : .off
        if canUnifyDictation {
            differentDictationDetail.stringValue = separate
                ? "Choose a separate tool for dictation polish below."
                : Self.unifiedDictationSummary(for: summary)
        }
        dictationOverrideSeparator.isHidden = !(canUnifyDictation && separate)
        dictationToolRow.isHidden = !separate
        dictationModelRow.isHidden = !(separate && polish.provider != nil)

        dictationPolishTool.removeAllItems()
        for option in DictationPolishTool.allCases {
            let offered = option.isOffered(onDeviceAvailable: onDeviceReady)
            guard offered || option == polish else { continue }
            dictationPolishTool.addItem(withTitle: option.title)
            dictationPolishTool.lastItem?.representedObject = option
            dictationPolishTool.lastItem?.isEnabled = offered
        }
        dictationPolishTool.select(dictationPolishTool.itemArray.first { $0.representedObject as? DictationPolishTool == polish })

        dictationModel.removeAllItems()
        if let provider = polish.provider { populateDictationModel(dictationModel, for: provider) }

        dictationToolMissing.show(separate ? MissingToolNote.dictation(for: polish, hasKey: hasKey, keyRejected: keyRejected,
                                                                       shellPaths: shellPaths, onDeviceAvailable: onDeviceReady) : nil)
        dictationNote.show(separate ? Self.dictationDescription(for: polish) : nil)

        if separate, let provider = polish.provider, provider != summary.provider {
            dictationAPIKeysSlot.show { keysView in
                keysView.setVisibleProviders([provider])
                keysView.setShowsFooterNote(summary.provider == nil)
            }
        } else {
            dictationAPIKeysSlot.hide { $0.setVisibleProviders([]) }
        }

        if showsDictationCLI {
            dictationCLISlot.show { card in
                card.row.render(shellPaths: shellPaths, installedNote: "Polishes dictation with Haiku.")
                card.pathNote.show(summaryCLISection.isHidden ? Self.cliPathNote(for: [.claude]) : nil)
            }
        } else {
            dictationCLISlot.hide()
        }
    }

    private func refreshOtherSavedKeys() {
        let inactive = inactiveSavedProviders
        if inactive.isEmpty {
            otherSavedKeysSlot.hide { $0.update(inactiveProviders: []) }
        } else {
            otherSavedKeysSlot.show { $0.update(inactiveProviders: inactive) }
        }
    }

    private func populateDictationModel(_ popUp: NSPopUpButton, for provider: LLMProvider) {
        popUp.removeAllItems()
        let choices = LLMModel.dictationChoices(for: provider)
        popUp.addItems(withTitles: choices.map(\.title))
        popUp.selectItem(at: choices.firstIndex(of: settings.dictationModel(for: provider)) ?? -1)
    }

    private static func cliPathNote(for clis: [SummaryCLI]) -> String {
        let toolNames = clis.count == 1 ? clis[0].rawValue : "each tool"
        return "\(Bundle.main.appName) looks for \(toolNames) in /opt/homebrew/bin, /usr/local/bin, and ~/.local/bin, and then in the PATH of your login shell."
    }

    private static func summarySolutionDescription(for tool: SummaryTool, unified: Bool) -> String {
        switch tool {
        case .automatic:
            "For meeting summaries. Tries Antigravity, then Claude Code, and never uses an API key."
        case .antigravity:
            "For meeting summaries. Antigravity does not polish dictation."
        case .claude, .claudeAPI, .geminiAPI:
            unified ? "For meeting summaries and dictation polish." : "For meeting summaries."
        case .compatible:
            "Sends meeting text to the HTTPS server you save. Use a server you trust. Dictation stays separate."
        case .ollama:
            "For meeting summaries with a model that runs on this Mac. Ollama does not polish dictation."
        case .appleOnDevice:
            unified
                ? "For meeting summaries and dictation polish on this Mac with Apple Intelligence. Nothing leaves this Mac."
                : "For meeting summaries on this Mac with Apple Intelligence. Nothing leaves this Mac."
        }
    }

    private static func unifiedDictationSummary(for tool: SummaryTool) -> String {
        switch tool {
        case .claudeAPI: "Currently uses Claude API."
        case .geminiAPI: "Currently uses Gemini API."
        case .claude: "Currently uses Claude Code with Haiku."
        case .appleOnDevice: "Currently uses Apple on-device."
        case .antigravity, .ollama, .compatible, .automatic: ""
        }
    }

    private static func dictationDescription(for tool: DictationPolishTool) -> String {
        switch tool {
        case .claudeAPI: "Polishes dictated text using your Claude API key."
        case .geminiAPI: "Polishes dictated text using your Gemini API key."
        case .claudeCode: "Polishes dictated text using the claude CLI with Haiku on this Mac."
        case .appleOnDevice: "Polishes text on this Mac with Apple Intelligence without sending it anywhere."
        case .localOnly: "Cleans text on this Mac without any AI model."
        }
    }

    private static func summaryWarning(for tool: SummaryTool, unified: Bool,
                                       hasKey: (LLMProvider) -> Bool,
                                       keyRejected: (LLMProvider) -> Bool,
                                       shellPaths: ShellToolPaths,
                                       onDeviceAvailable: Bool) -> String? {
        // `OllamaSettingsView` shows what is wrong.
        if tool == .ollama { return nil }
        if tool == .appleOnDevice {
            guard !onDeviceAvailable else { return nil }
            return unified
                ? "⚠️ \(tool.title) is not available on this Mac, so meetings get a transcript without a summary and dictated text is pasted without polish. Turn on Apple Intelligence in System Settings, or choose another summary tool."
                : "⚠️ \(tool.title) is not available on this Mac, so meetings get a transcript but no summary. Turn on Apple Intelligence in System Settings, or choose another summary tool."
        }
        if let provider = tool.provider {
            if keyRejected(provider) {
                return "⚠️ \(provider.title) did not accept the saved API key. Remove it and save a new one below."
            }
            guard !hasKey(provider) else { return nil }
            return unified
                ? "⚠️ No API key is saved for \(provider.title), so meetings get a transcript without a summary and dictated text is pasted without polish."
                : "⚠️ No API key is saved for \(provider.title), so meetings get a transcript but no summary."
        }
        let clis = tool.clis
        guard !clis.contains(where: { $0.installedPath(shellPath: shellPaths.path(for:)) != nil }) else { return nil }
        if clis.count == 1, let cli = clis.first {
            return unified
                ? "⚠️ \(cli.productName) is not installed, so meetings get a transcript without a summary and dictated text is pasted without polish."
                : "⚠️ \(cli.productName) is not installed, so meetings get a transcript but no summary."
        }
        return "⚠️ Neither Antigravity nor Claude Code is installed, so meetings get a transcript but no summary."
    }

    private static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    @objc private func summaryToolChanged() {
        guard let newTool = summaryTool.selectedItem?.representedObject as? SummaryTool else { return }
        let previousMatching = settings.summaryTool.matchingPolishTool
        let wasUnified = previousMatching != nil && polishTool == previousMatching && !dictationOverrideRequested
        let hadNoStoredPolishTool = settings.dictationPolishTool == nil
        settings.summaryTool = newTool
        if let newMatching = newTool.matchingPolishTool {
            if wasUnified || hadNoStoredPolishTool {
                if settings.dictationPolishTool != newMatching {
                    settings.dictationPolishTool = newMatching
                    onPolishToolChanged?()
                }
                dictationOverrideRequested = false
            } else if polishTool == newMatching {
                dictationOverrideRequested = false
            }
        } else {
            dictationOverrideRequested = false
        }
        if newTool == .ollama { ollamaModels.refresh() }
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

    @objc private func useDifferentDictationToolChanged() {
        guard let matching = settings.summaryTool.matchingPolishTool else { return }
        if useDifferentDictationTool.state == .on {
            dictationOverrideRequested = true
        } else {
            dictationOverrideRequested = false
            if settings.dictationPolishTool != matching {
                settings.dictationPolishTool = matching
                onPolishToolChanged?()
            }
        }
        refreshKeyDependents()
        onChange?()
    }

    @objc private func dictationPolishToolChanged() {
        guard let tool = dictationPolishTool.selectedItem?.representedObject as? DictationPolishTool else { return }
        settings.dictationPolishTool = tool
        if settings.summaryTool.matchingPolishTool == tool {
            dictationOverrideRequested = true
        }
        refreshKeyDependents()
        onPolishToolChanged?()
        onChange?()
    }

    @objc private func dictationModelChanged(_ sender: NSPopUpButton) {
        let provider: LLMProvider? = sender === summaryDictationModel
            ? settings.summaryTool.provider
            : polishTool.provider
        guard let provider else { return }
        let choices = LLMModel.dictationChoices(for: provider)
        guard choices.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.setDictationModel(choices[sender.indexOfSelectedItem])
        refreshKeyDependents()
        onChange?()
    }
}
