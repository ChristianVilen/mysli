import Cocoa

/// Sheet on the Settings window for configuring a Notion or Confluence cloud knowledge base.
/// Never pre-fills a saved token, never calls Keychain on the main actor, and sends network
/// verification requests only when the user clicks Test Connection or Save.
/// Uses zero window-local key equivalents; Edit shortcuts route through `StatusMenu.applicationMenu()`.
@MainActor
final class KnowledgeBaseCloudEditorSheetController: NSWindowController {
    enum CloudProvider {
        case notion
        case confluence

        var title: String {
            switch self {
            case .notion: return "Notion"
            case .confluence: return "Confluence"
            }
        }
    }

    let nameField = NSTextField()
    let workspaceNameField = NSTextField()
    let rootIDField = NSTextField()
    let baseURLField = NSTextField()
    let emailField = NSTextField()
    let spaceKeyField = NSTextField()
    let tokenField = NSSecureTextField()
    let tokenStateLabel = NSTextField(labelWithString: "")
    let replaceTokenButton = NSButton(title: "Replace…", target: nil, action: nil)
    let removeTokenButton = NSButton(title: "Remove Token", target: nil, action: nil)
    let meetingsDestinationField = NSTextField()
    let glossaryField = NSTextField()
    let instructionsField = NSTextField()
    let dedupKeyField = NSTextField()
    let summaryContextSwitch = NSSwitch()
    let askSwitch = NSSwitch()
    let defaultSwitch = NSSwitch()
    let testConnectionButton = NSButton(title: "Test Connection", target: nil, action: nil)
    let progress = NSProgressIndicator()
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let saveButton = NSButton(title: "Save", target: nil, action: nil)

    let provider: CloudProvider
    private let originalProfile: KnowledgeBaseProfile
    private let isNew: Bool
    private let tokens: any KnowledgeBaseTokenStoring
    private let transport: any HTTPTransport
    private let onSave: @MainActor (KnowledgeBaseProfile) -> Void
    private let onDismiss: @MainActor (NSWindow) -> Void

    private(set) var tokenState: KnowledgeBaseTokenState = .missing
    private var isReplacingToken = false
    private var isBusy = false
    private(set) var loadTokenTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?

    init(profile: KnowledgeBaseProfile,
         isNew: Bool,
         tokens: any KnowledgeBaseTokenStoring,
         transport: any HTTPTransport,
         onSave: @escaping @MainActor (KnowledgeBaseProfile) -> Void,
         onDismiss: @escaping @MainActor (NSWindow) -> Void) {
        self.originalProfile = profile
        self.isNew = isNew
        self.tokens = tokens
        self.transport = transport
        self.onSave = onSave
        self.onDismiss = onDismiss

        switch profile.kind {
        case .notion, .localFolder:
            self.provider = .notion
        case .confluence:
            self.provider = .confluence
        }

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
                             styleMask: [.titled, .resizable],
                             backing: .buffered,
                             defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.minSize = NSSize(width: 520, height: 480)
        super.init(window: sheet)
        sheet.title = isNew ? "Add \(provider.title) Knowledge Base" : "Configure \(provider.title) Knowledge Base"

        buildUI()
        populate(from: profile)
        renderTokenControls()

        if !isNew {
            loadTokenState()
        }
    }

    isolated deinit {
        loadTokenTask?.cancel()
        actionTask?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func focusInitialResponder() {
        window?.makeFirstResponder(nameField)
    }

    override func cancelOperation(_ sender: Any?) {
        cancelClicked()
    }

    func buildProfileFromFields() -> KnowledgeBaseProfile {
        let trimmedName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let dest = meetingsDestinationField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let dedup = dedupKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        let kind: KnowledgeBaseKind
        switch provider {
        case .notion:
            let workspace = workspaceNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let rootID = rootIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            kind = .notion(workspaceName: workspace, rootID: rootID)
        case .confluence:
            let baseURL = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let spaceKey = spaceKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let email = emailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            kind = .confluence(baseURL: baseURL, spaceKey: spaceKey, email: email)
        }

        return KnowledgeBaseProfile(
            id: originalProfile.id,
            name: trimmedName.isEmpty ? kind.defaultDisplayName : trimmedName,
            kind: kind,
            isEnabled: originalProfile.isEnabled,
            isDefault: defaultSwitch.state == .on,
            instructionsFiles: parseIDList(instructionsField.stringValue),
            glossaryFiles: parseIDList(glossaryField.stringValue),
            meetingsDestination: dest.isEmpty ? nil : dest,
            dedupKey: dedup.isEmpty ? KnowledgeBaseProfile.defaultDedupKey : dedup,
            excludeFolders: originalProfile.excludeFolders,
            useForSummaryContext: summaryContextSwitch.state == .on,
            useForAsk: askSwitch.state == .on
        )
    }

    /// Runs a read-only verification request without writing to Settings or Keychain.
    @discardableResult
    func runTestConnection() -> Task<Void, Never> {
        actionTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadTokenTask?.value
            let draft = self.buildProfileFromFields()
            if let error = self.validateFields(for: draft) {
                self.setStatus(error, isError: true)
                return
            }
            let enteredToken = trimmedKey(self.tokenField.stringValue)
            guard enteredToken != nil || self.tokenState == .saved else {
                self.setStatus("Enter a token to test the connection.", isError: true)
                return
            }

            self.setBusy(true, message: "Testing connection to \(self.provider.title)…")
            let verificationStore = self.makeCloudStore(for: draft, tokenOverride: enteredToken)
            do {
                let label = try await verificationStore.verifyConnection()
                guard !Task.isCancelled else { return }
                self.setBusy(false, message: "✓ \(label).", isError: false)
            } catch is CancellationError {
                self.setBusy(false, message: "", isError: false)
            } catch {
                guard !Task.isCancelled else { return }
                self.setBusy(false, message: "⚠️ \(error.localizedDescription)", isError: true)
            }
        }
        actionTask = task
        return task
    }

    /// Validates, verifies credentials when new or changed, persists token off the main actor, and saves profile.
    @discardableResult
    func runSave() -> Task<Void, Never> {
        actionTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadTokenTask?.value
            let draft = self.buildProfileFromFields()
            if let error = self.validateFields(for: draft) {
                self.setStatus(error, isError: true)
                return
            }

            let enteredToken = trimmedKey(self.tokenField.stringValue)
            guard enteredToken != nil || self.tokenState == .saved else {
                self.setStatus("Enter a token before saving.", isError: true)
                return
            }

            let needsVerification = self.isNew || enteredToken != nil || draft.kind != self.originalProfile.kind
            if needsVerification {
                self.setBusy(true, message: "Verifying \(self.provider.title) connection…")
                let verificationStore = self.makeCloudStore(for: draft, tokenOverride: enteredToken)
                do {
                    _ = try await verificationStore.verifyConnection()
                } catch is CancellationError {
                    self.setBusy(false, message: "", isError: false)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.setBusy(false, message: "⚠️ \(error.localizedDescription)", isError: true)
                    return
                }
            }

            if let enteredToken {
                self.setBusy(true, message: "Saving token to Keychain…")
                do {
                    try await self.tokens.saveAsync(enteredToken, for: draft.id)
                    self.tokenField.stringValue = ""
                    self.tokenState = .saved
                    self.isReplacingToken = false
                } catch {
                    guard !Task.isCancelled else { return }
                    self.setBusy(false, message: "⚠️ Could not save token to Keychain: \(error.localizedDescription)", isError: true)
                    return
                }
            }

            guard !Task.isCancelled else { return }
            self.setBusy(false, message: "", isError: false)
            self.onSave(draft)
            if let window = self.window { self.onDismiss(window) }
        }
        actionTask = task
        return task
    }

    // MARK: Private Helpers

    private func loadTokenState() {
        let profileID = originalProfile.id
        let tokens = self.tokens
        loadTokenTask = Task { @MainActor [weak self] in
            let state = await tokens.readState(for: profileID)
            guard let self, !Task.isCancelled else { return }
            self.tokenState = state
            self.renderTokenControls()
            if state == .unreadable {
                self.setStatus("⚠️ macOS did not let \(Bundle.main.appName) read the saved token. Click Replace… or reopen this sheet to retry.", isError: true)
            }
        }
    }

    private func makeCloudStore(for draft: KnowledgeBaseProfile, tokenOverride: String?) -> any CloudKnowledgeBaseStore {
        let storeTokens: any KnowledgeBaseTokenStoring = tokenOverride.map {
            InMemoryKnowledgeBaseTokenStore([draft.id: $0])
        } ?? tokens
        switch provider {
        case .notion:
            return NotionKnowledgeBase(profile: draft, tokens: storeTokens, transport: transport)
        case .confluence:
            return ConfluenceKnowledgeBase(profile: draft, tokens: storeTokens, transport: transport)
        }
    }

    private func validateFields(for draft: KnowledgeBaseProfile) -> String? {
        switch draft.kind {
        case .notion(_, let rootID):
            let trimmedRoot = rootID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRoot.isEmpty && KnowledgeBaseCloudHTTP.validatedIdentifier(trimmedRoot) == nil {
                return "Notion root database or page ID contains invalid characters."
            }
            return nil
        case .confluence(let baseURL, let spaceKey, let email):
            guard ConfluenceKnowledgeBase.validatedBaseURL(baseURL) != nil else {
                return "Confluence site URL must be a valid HTTPS URL (for example, https://your-site.atlassian.net)."
            }
            guard KnowledgeBaseCloudHTTP.validatedIdentifier(spaceKey) != nil else {
                return "Enter a valid Confluence space key (for example, DOCS)."
            }
            let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedEmail.isEmpty && trimmedEmail.contains("@") else {
                return "Enter the email address associated with your Confluence API token."
            }
            return nil
        case .localFolder:
            return "Invalid cloud knowledge base configuration."
        }
    }

    private func populate(from profile: KnowledgeBaseProfile) {
        nameField.stringValue = profile.name
        switch profile.kind {
        case .notion(let workspaceName, let rootID):
            workspaceNameField.stringValue = workspaceName
            rootIDField.stringValue = rootID
        case .confluence(let baseURL, let spaceKey, let email):
            baseURLField.stringValue = baseURL
            spaceKeyField.stringValue = spaceKey
            emailField.stringValue = email
        case .localFolder:
            break
        }
        // Never pre-fill a saved token.
        tokenField.stringValue = ""
        meetingsDestinationField.stringValue = profile.meetingsDestination ?? ""
        glossaryField.stringValue = profile.glossaryFiles.joined(separator: ", ")
        instructionsField.stringValue = profile.instructionsFiles.joined(separator: ", ")
        dedupKeyField.stringValue = profile.effectiveDedupKey
        summaryContextSwitch.state = profile.useForSummaryContext ? .on : .off
        askSwitch.state = profile.useForAsk ? .on : .off
        defaultSwitch.state = profile.isDefault ? .on : .off
    }

    private func renderTokenControls() {
        let showSavedState = (tokenState == .saved || tokenState == .unreadable) && !isReplacingToken
        tokenStateLabel.stringValue = tokenState == .unreadable ? "Token not readable in Keychain" : "Token saved in Keychain"
        tokenStateLabel.isHidden = !showSavedState
        replaceTokenButton.isHidden = !showSavedState
        removeTokenButton.isHidden = !showSavedState
        tokenField.isHidden = showSavedState
        tokenField.isEnabled = !isBusy
        replaceTokenButton.isEnabled = !isBusy
        removeTokenButton.isEnabled = !isBusy
    }

    private func setBusy(_ busy: Bool, message: String, isError: Bool = false) {
        isBusy = busy
        testConnectionButton.isEnabled = !busy
        saveButton.isEnabled = !busy
        renderTokenControls()
        if busy && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            progress.isHidden = false
            progress.startAnimation(nil)
        } else {
            progress.stopAnimation(nil)
            progress.isHidden = true
        }
        setStatus(message, isError: isError)
    }

    private func setStatus(_ message: String, isError: Bool) {
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.stringValue = message
        statusLabel.isHidden = message.isEmpty
    }

    private func parseIDList(_ raw: String) -> [String] {
        var seen: Set<String> = []
        return raw.split(separator: ",")
            .compactMap { KnowledgeBaseCloudHTTP.validatedIdentifier(String($0)) }
            .filter { seen.insert($0).inserted }
    }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let heading = SettingsLayout.label(
            isNew ? "Add \(provider.title) Knowledge Base" : "Configure \(provider.title) Knowledge Base",
            size: 17
        )
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subtitle = SettingsLayout.label(
            provider == .notion
                ? "Connect an internal Notion integration. Tokens stay in your macOS Keychain and are sent only to api.notion.com."
                : "Connect a Confluence Cloud space using your email and API token. Tokens stay in your macOS Keychain and are sent only to your HTTPS site.",
            size: 11, secondary: true
        )
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textFields: [(NSTextField, String, String)] = [
            (nameField, provider == .notion ? "Team Notion" : "Engineering Wiki", "Knowledge base name"),
            (workspaceNameField, "Optional display name", "Notion workspace name"),
            (rootIDField, "Database or page ID (leave blank for all shared pages)", "Notion root database or page ID"),
            (baseURLField, "https://your-site.atlassian.net", "Confluence HTTPS site URL"),
            (emailField, "name@example.com", "Confluence account email"),
            (spaceKeyField, "DOCS", "Confluence space key"),
            (meetingsDestinationField,
             provider == .notion ? "Optional parent database or page ID" : "Optional parent page ID",
             "Meetings destination ID"),
            (glossaryField, "Optional comma-separated page IDs", "Glossary page IDs"),
            (instructionsField, "Optional comma-separated page IDs", "Instruction page IDs"),
            (dedupKeyField, KnowledgeBaseProfile.defaultDedupKey, "Duplicate-check key"),
        ]
        for (field, placeholder, label) in textFields {
            field.placeholderString = placeholder
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setAccessibilityLabel(label)
        }

        tokenField.placeholderString = provider == .notion ? "Paste Notion integration token" : "Paste Confluence API token"
        tokenField.usesSingleLineMode = true
        tokenField.cell?.isScrollable = true
        tokenField.cell?.sendsActionOnEndEditing = false
        tokenField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tokenField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tokenField.setAccessibilityLabel("\(provider.title) API token")

        tokenStateLabel.font = .systemFont(ofSize: 12)
        tokenStateLabel.textColor = .secondaryLabelColor
        tokenStateLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for (button, action, label) in [
            (replaceTokenButton, #selector(replaceTokenClicked), "Replace saved token"),
            (removeTokenButton, #selector(removeTokenClicked), "Remove saved token"),
            (testConnectionButton, #selector(testConnectionClicked), "Test connection"),
            (cancelButton, #selector(cancelClicked), "Cancel"),
            (saveButton, #selector(saveClicked), "Save"),
        ] {
            button.bezelStyle = .rounded
            button.keyEquivalent = ""
            button.target = self
            button.action = action
            button.setAccessibilityLabel(label)
        }
        replaceTokenButton.controlSize = .small
        removeTokenButton.controlSize = .small

        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.isHidden = true

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.isHidden = true

        let formStack = SettingsLayout.stack(spacing: 10)
        SettingsLayout.add(heading, to: formStack)
        SettingsLayout.add(subtitle, to: formStack)

        func addFieldRow(_ title: String, detail: String? = nil, field: NSView) {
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

        switch provider {
        case .notion:
            addFieldRow("Workspace name", detail: "Optional label shown in Settings.", field: workspaceNameField)
            addFieldRow("Root database or page ID",
                        detail: "Share this database or page with your integration, or leave blank to search all shared pages.",
                        field: rootIDField)
        case .confluence:
            addFieldRow("Site URL (HTTPS)", detail: "For example, https://your-site.atlassian.net", field: baseURLField)
            addFieldRow("Account email", field: emailField)
            addFieldRow("Space key", detail: "Short Confluence space key, for example DOCS or ENG.", field: spaceKeyField)
        }

        let tokenRow = NSStackView(views: [tokenField, tokenStateLabel, replaceTokenButton, removeTokenButton])
        tokenRow.orientation = .horizontal
        tokenRow.alignment = .centerY
        tokenRow.spacing = 8
        tokenRow.detachesHiddenViews = true
        addFieldRow(provider == .notion ? "Integration token" : "API token",
                    detail: "Stored in macOS Keychain only and never shown again after saving.",
                    field: tokenRow)

        let testRow = NSStackView(views: [testConnectionButton, progress])
        testRow.orientation = .horizontal
        testRow.alignment = .centerY
        testRow.spacing = 8
        formStack.addArrangedSubview(testRow)
        SettingsLayout.add(statusLabel, to: formStack)

        addFieldRow("Meetings destination ID",
                    detail: provider == .notion
                        ? "Optional database or page ID where filed meetings are created."
                        : "Optional parent page ID where filed meetings are created.",
                    field: meetingsDestinationField)
        addFieldRow("Glossary page IDs",
                    detail: "Optional comma-separated page IDs used for spelling context and Known Words import.",
                    field: glossaryField)
        addFieldRow("Instruction page IDs",
                    detail: "Optional comma-separated page IDs describing conventions or filing rules.",
                    field: instructionsField)
        addFieldRow("Duplicate-check key", field: dedupKeyField)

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

    @objc private func replaceTokenClicked() {
        isReplacingToken = true
        tokenField.stringValue = ""
        renderTokenControls()
        window?.makeFirstResponder(tokenField)
    }

    @objc private func removeTokenClicked() {
        actionTask?.cancel()
        let profileID = originalProfile.id
        let tokens = self.tokens
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.setBusy(true, message: "Removing token…")
            do {
                try await tokens.removeAsync(for: profileID)
                guard !Task.isCancelled else { return }
                self.tokenState = .missing
                self.isReplacingToken = false
                self.tokenField.stringValue = ""
                self.setBusy(false, message: "Token removed from Keychain.", isError: false)
            } catch {
                guard !Task.isCancelled else { return }
                self.setBusy(false, message: "⚠️ Could not remove token: \(error.localizedDescription)", isError: true)
            }
        }
    }

    @objc private func testConnectionClicked() {
        _ = runTestConnection()
    }

    @objc private func cancelClicked() {
        loadTokenTask?.cancel()
        actionTask?.cancel()
        if let window { onDismiss(window) }
    }

    @objc private func saveClicked() {
        _ = runSave()
    }
}
