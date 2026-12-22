import Cocoa

/// Sheet on the Settings window for configuring a local knowledge base profile, with an optional
/// "Detect Setup with AI…" helper that scans a bounded structural manifest and fills editable fields.
/// Uses zero window-local key equivalents; Edit shortcuts route through `StatusMenu.applicationMenu()`.
@MainActor
final class KnowledgeBaseEditorSheetController: NSWindowController {
    let nameField = NSTextField()
    let pathLabel = NSTextField(labelWithString: "")
    let detectWithAIButton = NSButton(title: "Detect Setup with AI…", target: nil, action: nil)
    let cancelDetectButton = NSButton(title: "Stop", target: nil, action: nil)
    let detectProgress = NSProgressIndicator()
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let instructionsField = NSTextField()
    let glossaryField = NSTextField()
    let meetingsDestinationField = NSTextField()
    let dedupKeyField = NSTextField()
    let excludeFoldersField = NSTextField()
    let summaryContextSwitch = NSSwitch()
    let askSwitch = NSSwitch()
    let defaultSwitch = NSSwitch()
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let saveButton = NSButton(title: "Save", target: nil, action: nil)

    private let originalProfile: KnowledgeBaseProfile
    private let isNew: Bool
    private let folderURL: URL
    private let settings: Settings
    private let apiKeys: APIKeys
    private let detector: any KnowledgeBaseSetupDetecting
    private let onSave: @MainActor (KnowledgeBaseProfile) -> Void
    private let onDismiss: @MainActor (NSWindow) -> Void

    private var scanTask: Task<Void, Never>?
    private var detectTask: Task<Void, Never>?
    private var cachedManifest: KnowledgeBaseSetupManifest?

    var isDetecting: Bool { detectTask != nil }

    init(profile: KnowledgeBaseProfile,
         isNew: Bool,
         folderURL: URL,
         settings: Settings,
         apiKeys: APIKeys,
         detector: any KnowledgeBaseSetupDetecting,
         onSave: @escaping @MainActor (KnowledgeBaseProfile) -> Void,
         onDismiss: @escaping @MainActor (NSWindow) -> Void) {
        self.originalProfile = profile
        self.isNew = isNew
        self.folderURL = folderURL
        self.settings = settings
        self.apiKeys = apiKeys
        self.detector = detector
        self.onSave = onSave
        self.onDismiss = onDismiss

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
                             styleMask: [.titled, .resizable],
                             backing: .buffered,
                             defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.minSize = NSSize(width: 520, height: 480)
        super.init(window: sheet)
        sheet.title = isNew ? "Add Knowledge Base" : "Configure Knowledge Base"

        buildUI()
        populate(from: profile)
        if isNew {
            prefillFromLocalScan()
        }
    }

    isolated deinit {
        scanTask?.cancel()
        detectTask?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func focusInitialResponder() {
        window?.makeFirstResponder(nameField)
    }

    override func cancelOperation(_ sender: Any?) {
        cancelClicked()
    }

    func buildProfileFromFields() -> KnowledgeBaseProfile {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let dest = LocalMarkdownKnowledgeBase.normalizedRelativePath(meetingsDestinationField.stringValue)
        let dedup = dedupKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let excludes = parseCommaList(excludeFoldersField.stringValue)
        return KnowledgeBaseProfile(
            id: originalProfile.id,
            name: name.isEmpty ? folderURL.lastPathComponent : name,
            kind: .localFolder(path: folderURL.path),
            isEnabled: originalProfile.isEnabled,
            isDefault: defaultSwitch.state == .on,
            instructionsFiles: parseRelativePathList(instructionsField.stringValue),
            glossaryFiles: parseRelativePathList(glossaryField.stringValue),
            meetingsDestination: dest,
            dedupKey: dedup.isEmpty ? KnowledgeBaseProfile.defaultDedupKey : dedup,
            excludeFolders: excludes.isEmpty ? KnowledgeBaseProfile.defaultExcludedFolders : excludes,
            useForSummaryContext: summaryContextSwitch.state == .on,
            useForAsk: askSwitch.state == .on
        )
    }

    /// Triggers AI setup detection explicitly (also callable from tests).
    @discardableResult
    func runAIDetection() -> Task<Void, Never> {
        detectTask?.cancel()
        setDetecting(true, message: "Scanning folder structure and asking \(settings.summaryTool.title)…")
        let folder = folderURL
        let detector = self.detector
        let existingManifest = cachedManifest
        let settings = self.settings
        let apiKeys = self.apiKeys

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let manifest: KnowledgeBaseSetupManifest
            if let existingManifest {
                manifest = existingManifest
            } else {
                manifest = await offMainActor { KnowledgeBaseSetupScanner.scan(folder: folder) }
                self.cachedManifest = manifest
            }
            guard !Task.isCancelled else { return }

            let tool = settings.summaryTool
            if tool.provider != nil {
                await apiKeys.retryUnreadable()
            }
            let engines = tool.engines(model: settings.summaryModel(for:))
            let outcome = await detector.detect(manifest: manifest, in: folder, engines: engines)
            guard !Task.isCancelled else { return }
            self.detectTask = nil

            switch outcome {
            case .detected(let proposal):
                self.applyProposal(proposal)
                let note = proposal.rationale ?? "Detected setup fields from this folder. Review before saving."
                self.setDetecting(false, message: note, isError: false)
            case .failed(let failures):
                Log.knowledgeBase.error("Could not detect a knowledge base setup: \(failures.logSummary)")
                let text = failures.isEmpty
                    ? "Could not detect setup with AI."
                    : failures.map(\.description).joined(separator: "\n")
                self.setDetecting(false, message: text, isError: true)
            case .cancelled:
                self.setDetecting(false, message: "", isError: false)
            }
        }
        detectTask = task
        return task
    }

    private func prefillFromLocalScan() {
        let folder = folderURL
        scanTask = Task { @MainActor [weak self] in
            let manifest = await offMainActor { KnowledgeBaseSetupScanner.scan(folder: folder) }
            guard let self, !Task.isCancelled else { return }
            self.cachedManifest = manifest
            let proposal = manifest.heuristicProposal
            if self.instructionsField.stringValue.isEmpty, !proposal.instructionsFiles.isEmpty {
                self.instructionsField.stringValue = proposal.instructionsFiles.joined(separator: ", ")
            }
            if self.glossaryField.stringValue.isEmpty, !proposal.glossaryFiles.isEmpty {
                self.glossaryField.stringValue = proposal.glossaryFiles.joined(separator: ", ")
            }
            if self.meetingsDestinationField.stringValue.isEmpty, let dest = proposal.meetingsDestination {
                self.meetingsDestinationField.stringValue = dest
            }
            if self.dedupKeyField.stringValue == KnowledgeBaseProfile.defaultDedupKey {
                self.dedupKeyField.stringValue = proposal.dedupKey
            }
            let foundCount = proposal.instructionsFiles.count + proposal.glossaryFiles.count + (proposal.meetingsDestination == nil ? 0 : 1)
            if foundCount > 0 {
                self.statusLabel.textColor = .secondaryLabelColor
                self.statusLabel.stringValue = "Pre-filled from local scan (\(manifest.treeLines.count) entries). Use Detect Setup with AI… to refine, or edit directly."
                self.statusLabel.isHidden = false
            }
        }
    }

    private func applyProposal(_ proposal: KnowledgeBaseSetupProposal) {
        if !proposal.name.isEmpty { nameField.stringValue = proposal.name }
        instructionsField.stringValue = proposal.instructionsFiles.joined(separator: ", ")
        glossaryField.stringValue = proposal.glossaryFiles.joined(separator: ", ")
        meetingsDestinationField.stringValue = proposal.meetingsDestination ?? ""
        dedupKeyField.stringValue = proposal.dedupKey
    }

    private func populate(from profile: KnowledgeBaseProfile) {
        nameField.stringValue = profile.displayName
        SettingsLayout.setValue(folderURL.path, on: pathLabel)
        instructionsField.stringValue = profile.instructionsFiles.joined(separator: ", ")
        glossaryField.stringValue = profile.glossaryFiles.joined(separator: ", ")
        meetingsDestinationField.stringValue = profile.meetingsDestination ?? ""
        dedupKeyField.stringValue = profile.effectiveDedupKey
        excludeFoldersField.stringValue = profile.excludeFolders.joined(separator: ", ")
        summaryContextSwitch.state = profile.useForSummaryContext ? .on : .off
        askSwitch.state = profile.useForAsk ? .on : .off
        defaultSwitch.state = profile.isDefault ? .on : .off
    }

    private func setDetecting(_ detecting: Bool, message: String, isError: Bool = false) {
        detectWithAIButton.isEnabled = !detecting && settings.summaryTool != .appleOnDevice
        cancelDetectButton.isHidden = !detecting
        saveButton.isEnabled = !detecting
        if detecting && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            detectProgress.isHidden = false
            detectProgress.startAnimation(nil)
        } else {
            detectProgress.stopAnimation(nil)
            detectProgress.isHidden = true
        }
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.stringValue = message
        statusLabel.isHidden = message.isEmpty
    }

    private func parseCommaList(_ raw: String) -> [String] {
        var seen: Set<String> = []
        return raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func parseRelativePathList(_ raw: String) -> [String] {
        var seen: Set<String> = []
        return raw.split(separator: ",")
            .compactMap { LocalMarkdownKnowledgeBase.normalizedRelativePath(String($0)) }
            .filter { seen.insert($0).inserted }
    }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let heading = SettingsLayout.label(isNew ? "Add Knowledge Base" : "Configure Knowledge Base", size: 17)
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pathLabel.font = .systemFont(ofSize: 11)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for (field, placeholder, label) in [
            (nameField, "Team Docs", "Knowledge base name"),
            (instructionsField, "e.g. .claude/skills/ingest/SKILL.md, Meta/Conventions.md", "Instruction or skill files (comma-separated relative paths)"),
            (glossaryField, "e.g. Docs/Glossary.md, Docs/People.md", "Glossary or people files (comma-separated relative paths)"),
            (meetingsDestinationField, "e.g. Docs/Meeting notes", "Meetings destination folder (relative path)"),
            (dedupKeyField, "mysli_meeting", "Frontmatter duplicate-check key"),
            (excludeFoldersField, ".git, .obsidian, node_modules", "Excluded folders (comma-separated)")
        ] {
            field.placeholderString = placeholder
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setAccessibilityLabel(label)
        }

        for (view, label) in [
            (summaryContextSwitch, "Use for summary context"), (askSwitch, "Include in Ask"),
            (defaultSwitch, "Default knowledge base"),
            (cancelDetectButton, "Stop detecting the setup"), (detectProgress, "Detecting the setup")
        ] as [(NSView, String)] {
            view.setAccessibilityLabel(label)
        }

        detectWithAIButton.bezelStyle = .rounded
        detectWithAIButton.keyEquivalent = ""
        detectWithAIButton.target = self
        detectWithAIButton.action = #selector(detectClicked)
        detectWithAIButton.isEnabled = settings.summaryTool != .appleOnDevice

        cancelDetectButton.bezelStyle = .rounded
        cancelDetectButton.controlSize = .small
        cancelDetectButton.keyEquivalent = ""
        cancelDetectButton.isHidden = true
        cancelDetectButton.target = self
        cancelDetectButton.action = #selector(stopDetectClicked)

        detectProgress.style = .spinning
        detectProgress.controlSize = .small
        detectProgress.isDisplayedWhenStopped = false
        detectProgress.isHidden = true

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.isHidden = true

        let disclosureText = settings.summaryTool == .appleOnDevice
            ? SummaryFailure.unsupportedOnDevice(.knowledgeBaseSetup).description
            : "Detect Setup with AI sends only the folder tree, frontmatter keys, and up to 32 KiB of candidate guide, skill, or glossary previews to \(settings.summaryTool.title). Nothing is saved until you click Save."
        let aiDisclosure = SettingsLayout.label(disclosureText, size: 11, secondary: true)
        aiDisclosure.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let aiRow = NSStackView(views: [detectWithAIButton, detectProgress, cancelDetectButton])
        aiRow.orientation = .horizontal
        aiRow.alignment = .centerY
        aiRow.spacing = 8

        let formStack = SettingsLayout.stack(spacing: 10)
        SettingsLayout.add(heading, to: formStack)
        SettingsLayout.add(pathLabel, to: formStack)
        formStack.addArrangedSubview(aiRow)
        SettingsLayout.add(aiDisclosure, to: formStack)
        SettingsLayout.add(statusLabel, to: formStack)

        func addFieldRow(_ title: String, detail: String? = nil, field: NSTextField) {
            let group = SettingsLayout.stack(spacing: 4)
            let label = SettingsLayout.label(title, size: 12)
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            SettingsLayout.add(label, to: group)
            SettingsLayout.add(field, to: group)
            if let detail {
                let detailLabel = SettingsLayout.label(detail, size: 11, secondary: true)
                detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                SettingsLayout.add(detailLabel, to: group)
            }
            SettingsLayout.add(group, to: formStack)
        }

        addFieldRow("Name", field: nameField)
        addFieldRow("Instruction / skill files",
                    detail: "Relative Markdown paths (comma-separated) describing conventions or how to ingest notes.",
                    field: instructionsField)
        addFieldRow("Glossary / people files",
                    detail: "Relative Markdown paths (comma-separated) used for spelling context and Known Words import.",
                    field: glossaryField)
        addFieldRow("Meetings destination folder",
                    detail: "Optional relative folder path where meeting notes belong.",
                    field: meetingsDestinationField)
        addFieldRow("Duplicate-check frontmatter key", field: dedupKeyField)
        addFieldRow("Excluded folders", field: excludeFoldersField)

        let togglesGroup = SettingsLayout.group([
            SettingsLayout.row("Use for summary context",
                               detail: "Opt-in: send bounded matching pages to the summary tool.",
                               control: summaryContextSwitch),
            SettingsLayout.row("Include in Ask",
                               detail: "Search this knowledge base when selected in the meeting viewer's Ask bar.",
                               control: askSwitch),
            SettingsLayout.row("Default knowledge base",
                               detail: "Preselected when asking or filing meetings.",
                               control: defaultSwitch)
        ])
        SettingsLayout.add(togglesGroup, to: formStack)

        let scroll = SettingsLayout.scroll(formStack)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = ""
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)

        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = ""
        saveButton.target = self
        saveButton.action = #selector(saveClicked)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [spacer, cancelButton, saveButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 14, right: 20)

        let divider = NSBox()
        divider.boxType = .separator

        for child in [scroll, divider, footer] {
            child.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(child)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: contentView.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
            divider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    @objc private func detectClicked() {
        _ = runAIDetection()
    }

    @objc private func stopDetectClicked() {
        detectTask?.cancel()
        detectTask = nil
        setDetecting(false, message: "Detection stopped.", isError: false)
    }

    @objc private func cancelClicked() {
        scanTask?.cancel()
        detectTask?.cancel()
        if let window { onDismiss(window) }
    }

    @objc private func saveClicked() {
        scanTask?.cancel()
        detectTask?.cancel()
        onSave(buildProfileFromFields())
        if let window { onDismiss(window) }
    }
}
