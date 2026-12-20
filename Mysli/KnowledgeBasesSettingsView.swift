import Cocoa

/// Settings → App → Knowledge Bases page. Manages one or more user-configured knowledge bases
/// without writing preferences on open or refresh.
@MainActor
final class KnowledgeBasesSettingsView: NSView {
    let addLocalFolderButton = NSButton(title: "Add Local Folder…", target: nil, action: nil)
    let addNotionButton = NSButton(title: "Add Notion…", target: nil, action: nil)
    let addConfluenceButton = NSButton(title: "Add Confluence…", target: nil, action: nil)
    private let listStack = SettingsLayout.stack(spacing: 12)
    private let emptyCard: SettingsGlass
    private let privacyNote: SettingsNote

    private let settings: Settings
    private let apiKeys: APIKeys
    private let detector: any KnowledgeBaseSetupDetecting
    private let knownWordsFile: KnownWordsFile
    private let tokens: any KnowledgeBaseTokenStoring
    private let transport: any HTTPTransport
    private let makeStore: @Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore
    private let chooseFolder: SettingsWindowController.Picker
    private var rowControls: [NSView] = []
    private(set) var editorSheet: KnowledgeBaseEditorSheetController?
    private(set) var cloudEditorSheet: KnowledgeBaseCloudEditorSheetController?
    private(set) var glossarySheet: KnowledgeBaseGlossarySheetController?
    private(set) var lastTokenRemovalTask: Task<Void, Never>?

    var onChange: (() -> Void)?

    var controls: [NSView] {
        [addLocalFolderButton, addNotionButton, addConfluenceButton] + rowControls
    }

    init(settings: Settings,
         apiKeys: APIKeys,
         detector: any KnowledgeBaseSetupDetecting,
         knownWordsFile: KnownWordsFile,
         tokens: any KnowledgeBaseTokenStoring = InMemoryKnowledgeBaseTokenStore(),
         transport: any HTTPTransport = URLSessionTransport(),
         makeStore: (@Sendable (KnowledgeBaseProfile) -> any KnowledgeBaseStore)? = nil,
         chooseFolder: @escaping SettingsWindowController.Picker = SettingsWindowController.folderPicker) {
        self.settings = settings
        self.apiKeys = apiKeys
        self.detector = detector
        self.knownWordsFile = knownWordsFile
        self.tokens = tokens
        self.transport = transport
        self.makeStore = makeStore ?? KnowledgeBaseStoreFactory.maker(tokens: tokens, transport: transport)
        self.chooseFolder = chooseFolder
        emptyCard = SettingsLayout.group([
            SettingsLayout.label("No knowledge bases configured yet.", size: 13),
            SettingsLayout.label(
                "Add a local Markdown folder, Notion workspace, or Confluence space to pull relevant background into meeting summaries, widen Ask across your notes, and import glossary terms into Known Words.",
                size: 11, secondary: true
            ),
        ])
        privacyNote = SettingsNote(
            "\(Bundle.main.appName) only reads and writes Markdown files inside folders you choose (never running git commands), and stores cloud API tokens only in the macOS Keychain. Summary context is off by default for each knowledge base; turning it on sends bounded relevant excerpts (up to 16 KiB) to your chosen summary tool."
        )
        super.init(frame: .zero)
        buildView()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var searchDestinations: [SettingsSearchDestination] {
        [
            .init(item: .init(
                page: .knowledgeBases,
                title: "Add Local Folder…",
                detail: "Connect a local Markdown vault or documentation folder.",
                keywords: ["knowledge base", "second brain", "vault", "obsidian", "markdown", "docs", "glossary", "ai setup"]
            )) { [unowned self] in
                .init(view: addLocalFolderButton, control: addLocalFolderButton)
            },
            .init(item: .init(
                page: .knowledgeBases,
                title: "Add Notion…",
                detail: "Connect a Notion workspace or database with an integration token in Keychain.",
                keywords: ["knowledge base", "notion", "cloud", "wiki", "token", "database"]
            )) { [unowned self] in
                .init(view: addNotionButton, control: addNotionButton)
            },
            .init(item: .init(
                page: .knowledgeBases,
                title: "Add Confluence…",
                detail: "Connect a Confluence Cloud space using HTTPS URL, email, and API token in Keychain.",
                keywords: ["knowledge base", "confluence", "atlassian", "cloud", "wiki", "space", "token"]
            )) { [unowned self] in
                .init(view: addConfluenceButton, control: addConfluenceButton)
            }
        ]
    }

    func refresh() {
        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        rowControls = []

        let profiles = settings.knowledgeBases
        emptyCard.isHidden = !profiles.isEmpty

        for profile in profiles {
            let card = makeCard(for: profile)
            SettingsLayout.add(card, to: listStack)
        }
    }

    static func meetingsSummaryText(for settings: Settings) -> String {
        let all = settings.knowledgeBases
        guard !all.isEmpty else { return "None configured" }
        let enabled = settings.enabledKnowledgeBases
        let contextCount = settings.summaryContextKnowledgeBases.count
        if enabled.isEmpty {
            return "\(all.count) configured (disabled)"
        }
        if contextCount > 0 {
            return "\(enabled.count) active (\(contextCount) used for summary context)"
        }
        return "\(enabled.count) active (Ask only)"
    }

    private func buildView() {
        for (button, action, label) in [
            (addLocalFolderButton, #selector(addLocalFolderClicked), "Add local knowledge base folder"),
            (addNotionButton, #selector(addNotionClicked), "Add Notion knowledge base"),
            (addConfluenceButton, #selector(addConfluenceClicked), "Add Confluence knowledge base"),
        ] {
            button.bezelStyle = .rounded
            button.keyEquivalent = ""
            button.target = self
            button.action = action
            button.setAccessibilityLabel(label)
        }

        let cloudButtons = NSStackView(views: [addNotionButton, addConfluenceButton])
        cloudButtons.orientation = .horizontal
        cloudButtons.spacing = 6

        let headerRow = SettingsLayout.group([
            SettingsLayout.row(
                "Local Markdown vault",
                detail: "Connect an Obsidian vault, documentation folder, or plain Markdown directory.",
                control: addLocalFolderButton
            ),
            SettingsLayout.row(
                "Cloud workspaces",
                detail: "Connect a Notion workspace or Confluence Cloud space with tokens stored in Keychain.",
                control: cloudButtons
            )
        ])

        let content = SettingsLayout.stack(spacing: 12)
        SettingsLayout.add(headerRow, to: content)
        SettingsLayout.add(emptyCard, to: content)
        SettingsLayout.add(listStack, to: content)
        SettingsLayout.add(privacyNote, to: content)
        SettingsLayout.fill(content, in: self)
    }

    private func makeCard(for profile: KnowledgeBaseProfile) -> SettingsGlass {
        let enabledSwitch = NSSwitch()
        enabledSwitch.state = profile.isEnabled ? .on : .off
        enabledSwitch.setAccessibilityLabel("Enable \(profile.displayName)")
        enabledSwitch.target = self
        enabledSwitch.action = #selector(toggleEnabled(_:))
        enabledSwitch.identifier = NSUserInterfaceItemIdentifier(profile.id.uuidString)

        let titleSuffix = profile.isDefault ? " · Default" : ""
        let headerRow = SettingsLayout.row(
            "\(profile.displayName)\(titleSuffix)",
            detail: "\(profile.kind.kindLabel) · \(profile.kind.displayLocation)",
            control: enabledSwitch
        )

        let summaryContextSwitch = NSSwitch()
        summaryContextSwitch.state = profile.useForSummaryContext ? .on : .off
        summaryContextSwitch.isEnabled = profile.isEnabled
        summaryContextSwitch.setAccessibilityLabel("Use \(profile.displayName) for meeting summary context")
        summaryContextSwitch.target = self
        summaryContextSwitch.action = #selector(toggleSummaryContext(_:))
        summaryContextSwitch.identifier = NSUserInterfaceItemIdentifier(profile.id.uuidString)

        let summaryContextRow = SettingsLayout.row(
            "Use for summary context",
            detail: "Send up to 16 KiB of matching pages and glossary terms to the summary tool.",
            control: summaryContextSwitch
        )

        let askSwitch = NSSwitch()
        askSwitch.state = profile.useForAsk ? .on : .off
        askSwitch.isEnabled = profile.isEnabled
        askSwitch.setAccessibilityLabel("Use \(profile.displayName) in Ask")
        askSwitch.target = self
        askSwitch.action = #selector(toggleAsk(_:))
        askSwitch.identifier = NSUserInterfaceItemIdentifier(profile.id.uuidString)

        let askRow = SettingsLayout.row(
            "Include in Ask",
            detail: "Allow the meeting viewer's Ask bar to search this knowledge base when selected.",
            control: askSwitch
        )

        let configureButton = NSButton(title: "Configure…", target: self, action: #selector(configureClicked(_:)))
        configureButton.keyEquivalent = ""
        configureButton.identifier = NSUserInterfaceItemIdentifier(profile.id.uuidString)
        configureButton.setAccessibilityLabel("Configure \(profile.displayName)")

        let importButton = NSButton(title: "Import Terms…", target: self, action: #selector(importTermsClicked(_:)))
        importButton.keyEquivalent = ""
        importButton.identifier = NSUserInterfaceItemIdentifier(profile.id.uuidString)
        importButton.isEnabled = profile.isEnabled && !profile.glossaryFiles.isEmpty
        importButton.toolTip = profile.glossaryFiles.isEmpty
            ? (profile.kind.isCloud
                ? "Add glossary page IDs in Configure… first."
                : "Add glossary or people files in Configure… first.")
            : "Review terms from configured glossary \(profile.kind.isCloud ? "pages" : "files") and add them to Known Words."
        importButton.setAccessibilityLabel("Import glossary terms from \(profile.displayName)")

        let defaultButton = NSButton(title: "Make Default", target: self, action: #selector(makeDefaultClicked(_:)))
        defaultButton.keyEquivalent = ""
        defaultButton.identifier = NSUserInterfaceItemIdentifier(profile.id.uuidString)
        defaultButton.isHidden = profile.isDefault || !profile.isEnabled
        defaultButton.setAccessibilityLabel("Make \(profile.displayName) default")

        let removeButton = NSButton(title: "Remove", target: self, action: #selector(removeClicked(_:)))
        removeButton.keyEquivalent = ""
        removeButton.identifier = NSUserInterfaceItemIdentifier(profile.id.uuidString)
        removeButton.setAccessibilityLabel("Remove \(profile.displayName)")

        let buttons = NSStackView(views: [configureButton, importButton, defaultButton, removeButton])
        buttons.spacing = 6
        buttons.detachesHiddenViews = true

        let unit = profile.kind.isCloud ? ("page", "pages") : ("file", "files")
        var metaParts: [String] = []
        if !profile.instructionsFiles.isEmpty {
            let n = profile.instructionsFiles.count
            metaParts.append("\(n) instruction \(n == 1 ? unit.0 : unit.1)")
        }
        if !profile.glossaryFiles.isEmpty {
            let n = profile.glossaryFiles.count
            metaParts.append("\(n) glossary \(n == 1 ? unit.0 : unit.1)")
        }
        if let dest = profile.meetingsDestination, !dest.isEmpty {
            metaParts.append("Meetings: \(dest)")
        }
        let emptyMeta = profile.kind.isCloud
            ? "Token stored in Keychain. Configure optional glossary or destination IDs."
            : "No skill, glossary, or meetings folder set yet."
        let metaText = metaParts.isEmpty ? emptyMeta : metaParts.joined(separator: " · ")

        let actionsRow = SettingsLayout.row("Setup", detail: metaText, control: buttons)

        rowControls.append(contentsOf: [enabledSwitch, summaryContextSwitch, askSwitch, configureButton, importButton])
        if !defaultButton.isHidden { rowControls.append(defaultButton) }
        rowControls.append(removeButton)

        return SettingsLayout.group([headerRow, summaryContextRow, askRow, actionsRow])
    }

    private func profileID(for control: NSControl) -> UUID? {
        control.identifier.flatMap { UUID(uuidString: $0.rawValue) }
    }

    private func profile(for control: NSControl) -> KnowledgeBaseProfile? {
        guard let id = profileID(for: control) else { return nil }
        return settings.knowledgeBases.first { $0.id == id }
    }

    private func updateProfiles(for control: NSControl, _ transform: (UUID, inout [KnowledgeBaseProfile]) -> Void) {
        guard let id = profileID(for: control) else { return }
        var profiles = settings.knowledgeBases
        transform(id, &profiles)
        settings.knowledgeBases = profiles
        refresh()
        onChange?()
    }

    @objc private func addLocalFolderClicked() {
        guard let parent = window else { return }
        chooseFolder(parent, nil) { [weak self] url in
            guard let self, let url else { return }
            let draft = KnowledgeBaseProfile(
                name: url.lastPathComponent,
                kind: .localFolder(path: url.path),
                isEnabled: true,
                isDefault: self.settings.knowledgeBases.isEmpty,
                useForSummaryContext: false,
                useForAsk: true
            )
            self.openEditorSheet(profile: draft, isNew: true, folderURL: url)
        }
    }

    @objc private func addNotionClicked() {
        let draft = KnowledgeBaseProfile(
            name: "",
            kind: .notion(workspaceName: "", rootID: ""),
            isEnabled: true,
            isDefault: settings.knowledgeBases.isEmpty,
            useForSummaryContext: false,
            useForAsk: true
        )
        openCloudEditorSheet(profile: draft, isNew: true)
    }

    @objc private func addConfluenceClicked() {
        let draft = KnowledgeBaseProfile(
            name: "",
            kind: .confluence(baseURL: "", spaceKey: "", email: ""),
            isEnabled: true,
            isDefault: settings.knowledgeBases.isEmpty,
            useForSummaryContext: false,
            useForAsk: true
        )
        openCloudEditorSheet(profile: draft, isNew: true)
    }

    @objc private func toggleEnabled(_ sender: NSSwitch) {
        updateProfiles(for: sender) { id, list in
            if let index = list.firstIndex(where: { $0.id == id }) { list[index].isEnabled = sender.state == .on }
        }
    }

    @objc private func toggleSummaryContext(_ sender: NSSwitch) {
        updateProfiles(for: sender) { id, list in
            if let index = list.firstIndex(where: { $0.id == id }) { list[index].useForSummaryContext = sender.state == .on }
        }
    }

    @objc private func toggleAsk(_ sender: NSSwitch) {
        updateProfiles(for: sender) { id, list in
            if let index = list.firstIndex(where: { $0.id == id }) { list[index].useForAsk = sender.state == .on }
        }
    }

    @objc private func makeDefaultClicked(_ sender: NSButton) {
        updateProfiles(for: sender) { id, list in
            for index in list.indices { list[index].isDefault = (list[index].id == id) }
        }
    }

    @objc private func configureClicked(_ sender: NSButton) {
        guard let target = profile(for: sender) else { return }
        if let url = target.kind.localFolderURL {
            openEditorSheet(profile: target, isNew: false, folderURL: url)
        } else if target.kind.isCloud {
            openCloudEditorSheet(profile: target, isNew: false)
        }
    }

    @objc private func importTermsClicked(_ sender: NSButton) {
        guard let parent = window, glossarySheet == nil, let target = profile(for: sender) else { return }
        let controller = KnowledgeBaseGlossarySheetController(
            profile: target,
            store: makeStore(target),
            knownWords: knownWordsFile,
            onDismiss: { [weak self, weak parent] sheetWindow in
                parent?.endSheet(sheetWindow)
                self?.glossarySheet = nil
            }
        )
        glossarySheet = controller
        if let sheetWindow = controller.window {
            parent.beginSheet(sheetWindow)
        }
    }

    @objc private func removeClicked(_ sender: NSButton) {
        guard let target = profile(for: sender) else { return }
        updateProfiles(for: sender) { id, list in
            list.removeAll { $0.id == id }
        }
        if target.kind.isCloud {
            let tokens = self.tokens
            let profileID = target.id
            lastTokenRemovalTask = Task {
                try? await tokens.removeAsync(for: profileID)
            }
        }
    }

    private func saveProfile(_ saved: KnowledgeBaseProfile) {
        var list = settings.knowledgeBases
        if saved.isDefault {
            for index in list.indices { list[index].isDefault = false }
        }
        if let index = list.firstIndex(where: { $0.id == saved.id }) {
            list[index] = saved
        } else {
            list.append(saved)
        }
        settings.knowledgeBases = list
        refresh()
        onChange?()
    }

    private func openEditorSheet(profile: KnowledgeBaseProfile, isNew: Bool, folderURL: URL) {
        guard let parent = window, editorSheet == nil, cloudEditorSheet == nil else { return }
        let controller = KnowledgeBaseEditorSheetController(
            profile: profile,
            isNew: isNew,
            folderURL: folderURL,
            settings: settings,
            apiKeys: apiKeys,
            detector: detector,
            onSave: { [weak self] saved in
                self?.saveProfile(saved)
            },
            onDismiss: { [weak self, weak parent] sheetWindow in
                parent?.endSheet(sheetWindow)
                self?.editorSheet = nil
            }
        )
        editorSheet = controller
        if let sheetWindow = controller.window {
            parent.beginSheet(sheetWindow)
            controller.focusInitialResponder()
        }
    }

    private func openCloudEditorSheet(profile: KnowledgeBaseProfile, isNew: Bool) {
        guard let parent = window, editorSheet == nil, cloudEditorSheet == nil,
              let controller = KnowledgeBaseCloudEditorSheetController(
                profile: profile,
                isNew: isNew,
                tokens: tokens,
                transport: transport,
                onSave: { [weak self] saved in
                    self?.saveProfile(saved)
                },
                onDismiss: { [weak self, weak parent] sheetWindow in
                    parent?.endSheet(sheetWindow)
                    self?.cloudEditorSheet = nil
                }
              ) else { return }
        cloudEditorSheet = controller
        if let sheetWindow = controller.window {
            parent.beginSheet(sheetWindow)
            controller.focusInitialResponder()
        }
    }
}
