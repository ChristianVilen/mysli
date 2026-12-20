import Cocoa

/// The API keys on the AI page: save, check, and remove the key of each provider. A saved key never
/// comes back into the window, and a key goes to its provider only after the user chooses Save.
@MainActor
final class SettingsAPIKeysView: NSStackView, NSTextFieldDelegate {
    @MainActor
    private final class ProviderRow {
        let provider: LLMProvider
        let field = NSSecureTextField(string: "")
        let save = NSButton(title: "Save", target: nil, action: nil)
        let keyLabel = SettingsLayout.label("Key saved")
        let remove = NSButton(title: "Remove", target: nil, action: nil)
        let getKey = NSButton(title: "Get a key…", target: nil, action: nil)
        let status = SettingsNote()
        let container = SettingsLayout.stack(spacing: 8)
        let group: NSView
        var message = ""
        var busy = false
        var hadFocus = false

        init(_ provider: LLMProvider, target: SettingsAPIKeysView) {
            self.provider = provider
            let title = provider.title
            field.placeholderString = "Paste an API key"
            field.controlSize = .small
            field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
            // Return saves, but leaving the field must not send the key for a check.
            field.cell?.sendsActionOnEndEditing = false
            field.delegate = target
            field.target = target
            field.action = #selector(SettingsAPIKeysView.saveClicked(_:))
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            keyLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            for (button, action) in [(save, #selector(SettingsAPIKeysView.saveClicked(_:))),
                                     (remove, #selector(SettingsAPIKeysView.removeClicked(_:))),
                                     (getKey, #selector(SettingsAPIKeysView.getKeyClicked(_:)))] {
                button.controlSize = .small
                button.target = target
                button.action = action
                button.setContentHuggingPriority(.required, for: .horizontal)
                button.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            field.setAccessibilityLabel("\(title) key")
            save.setAccessibilityLabel("Save \(title) key")
            remove.setAccessibilityLabel("Remove \(title) key")
            getKey.setAccessibilityLabel("Get a \(title) key")
            let keyLine = NSStackView(views: [field, save, keyLabel, remove])
            keyLine.alignment = .centerY
            keyLine.distribution = .fill
            keyLine.spacing = 8
            keyLine.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
            // Before the first read every view of the line is hidden, and the line keeps its height.
            let controlHeight = [field, save, remove].map(\.intrinsicContentSize.height).max() ?? 0
            let insets = keyLine.edgeInsets.top + keyLine.edgeInsets.bottom
            keyLine.heightAnchor.constraint(greaterThanOrEqualToConstant: controlHeight + insets).isActive = true
            group = SettingsLayout.group([
                SettingsLayout.row(title, detail: provider.keyUsage, control: getKey), keyLine
            ])
            SettingsLayout.add(group, to: container)
            SettingsLayout.add(status, to: container)
        }
    }

    private let keys: APIKeys
    private let openURL: (URL) -> Void
    private var rows: [ProviderRow] = []
    private let footerNote = SettingsNote("\(Bundle.main.appName) keeps each key in the macOS Keychain and sends it only to its provider. "
                                          + "The provider bills you for each request.")
    private(set) var visibleProviders: Set<LLMProvider>

    var controls: [NSView] {
        guard !isHidden else { return [] }
        return rows.filter { visibleProviders.contains($0.provider) }.flatMap { row in
            [row.getKey, row.field, row.save, row.remove].filter { !$0.isHidden }
        }
    }

    init(keys: APIKeys, providers: [LLMProvider] = LLMProvider.allCases, openURL: @escaping (URL) -> Void) {
        self.keys = keys
        self.openURL = openURL
        visibleProviders = Set(providers)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        rows = providers.map { ProviderRow($0, target: self) }
        for row in rows {
            SettingsLayout.add(row.container, to: self)
            render(row)
        }
        SettingsLayout.add(footerNote, to: self)
        keys.addObserver { [weak self] in
            guard let self else { return }
            for row in rows { render(row) }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setVisibleProviders(_ providers: Set<LLMProvider>) {
        visibleProviders = providers
        for row in rows { row.container.isHidden = !providers.contains(row.provider) }
    }

    func setShowsFooterNote(_ shown: Bool) {
        footerNote.isHidden = !shown
    }

    func refresh() {
        for row in rows { render(row) }
    }

    func searchTarget(for provider: LLMProvider) -> SettingsSearchTarget? {
        guard let row = rows.first(where: { $0.provider == provider }) else { return nil }
        return SettingsSearchTarget(view: row.group, control: row.field, otherControl: row.remove)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let row = rows.first(where: { $0.field === notification.object as? NSTextField }) else { return }
        render(row)
    }

    @objc fileprivate func saveClicked(_ sender: NSControl) {
        guard let row = rows.first(where: { $0.field === sender || $0.save === sender }),
              !row.busy, !hasKey(row) else { return }
        let text = row.field.stringValue
        guard trimmedKey(text) != nil else { return }
        startEdit(row, message: "Checking the key…")
        Task { [weak self, keys] in
            let result = await keys.save(text, for: row.provider)
            self?.finishSave(row, result)
        }
    }

    private func finishSave(_ row: ProviderRow, _ result: APIKeyEntry.SaveResult) {
        switch result {
        case .works, .savedUnchecked: row.field.stringValue = ""
        case .rejected, .notSaved, .skipped: break
        }
        let message = switch result {
        case .works: "✓ The key works."
        case .rejected: "⚠️ \(row.provider.title) did not accept this key. It is not saved."
        case .savedUnchecked(let error): "⚠️ The key is saved, but Mysli could not check it: \(error.checkFailure(at: row.provider))."
        case .notSaved(let reason): "⚠️ Mysli could not save the key: \(reason)"
        case .skipped: ""
        }
        finishEdit(row, message: message)
    }

    @objc fileprivate func removeClicked(_ sender: NSButton) {
        guard let row = rows.first(where: { $0.remove === sender }), !row.busy else { return }
        startEdit(row, message: "")
        Task { [weak self, keys] in
            var failure: String?
            do { try await keys.remove(for: row.provider) } catch { failure = error.localizedDescription }
            self?.finishEdit(row, message: failure.map { "⚠️ Mysli could not remove the key: \($0)" } ?? "")
        }
    }

    @objc fileprivate func getKeyClicked(_ sender: NSButton) {
        guard let row = rows.first(where: { $0.getKey === sender }) else { return }
        openURL(row.provider.keyPage)
    }

    private func startEdit(_ row: ProviderRow, message: String) {
        row.hadFocus = hasFocus(row)
        // The field ends its editing before it is disabled, so it takes no typing during the check.
        if row.hadFocus { window?.makeFirstResponder(nil) }
        row.busy = true
        row.message = message
        render(row)
    }

    private func finishEdit(_ row: ProviderRow, message: String) {
        row.busy = false
        row.message = message
        render(row)
        // A disabled or hidden control lost the focus, so give it to the control that took its place.
        if row.hadFocus, let window, window.firstResponder === window {
            let next: NSView = hasKey(row) ? row.remove : row.field
            if !next.isHiddenOrHasHiddenAncestor { window.makeFirstResponder(next) }
        }
        row.hadFocus = false
    }

    private func hasFocus(_ row: ProviderRow) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        return row.field.currentEditor() != nil || responder === row.save || responder === row.remove
    }

    /// An unreadable key counts as a key, so that a new key cannot overwrite it.
    private func hasKey(_ row: ProviderRow) -> Bool {
        keys.saved.contains(row.provider) || keys.unreadable.contains(row.provider)
    }

    private func render(_ row: ProviderRow) {
        let hasKey = hasKey(row)
        let unreadable = keys.unreadable.contains(row.provider)
        let loaded = keys.hasLoaded
        row.field.isHidden = !loaded || hasKey
        row.save.isHidden = !loaded || hasKey
        row.keyLabel.isHidden = !loaded || !hasKey
        row.keyLabel.stringValue = unreadable ? "Key not readable" : "Key saved"
        row.remove.isHidden = !loaded || !hasKey
        row.field.isEnabled = !row.busy
        row.save.isEnabled = !row.busy && trimmedKey(row.field.stringValue) != nil
        row.remove.isEnabled = !row.busy
        let message = row.message.isEmpty && unreadable
            ? "⚠️ macOS did not let Mysli read this key. Open this window again to try again." : row.message
        row.status.stringValue = message
        row.status.isHidden = message.isEmpty
    }
}

private extension LLMError {
    /// Why a key check failed, in a few words. The message of the provider is left out: it can repeat
    /// a part of the request, and the request holds the key.
    func checkFailure(at provider: LLMProvider) -> String {
        let name = provider.title
        return switch self {
        case .invalidKey: "\(name) did not accept it"
        case .rateLimited: "too many requests, or no credit left"
        case .unavailable(let status): "\(name) has a problem (error \(status))"
        case .rejected(let status, _): "\(name) answered with error \(status)"
        case .network: "no connection to \(name)"
        case .timedOut: "\(name) did not answer in time"
        case .refused, .truncated, .unreadableReply: "\(name) sent an answer that Mysli cannot read"
        }
    }
}
