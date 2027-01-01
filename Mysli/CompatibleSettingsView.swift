import Cocoa

/// The three fields are a draft. Only Save changes which server receives meeting text.
@MainActor
final class CompatibleSettingsView: NSStackView, NSTextFieldDelegate {
    let base = NSTextField(string: "")
    let model = NSTextField(string: "")
    let key = NSSecureTextField(string: "")
    let save = NSButton(title: "Save", target: nil, action: nil)
    let remove = NSButton(title: "Remove", target: nil, action: nil)
    let status = SettingsNote()
    private let active = SettingsNote()
    private let settings: Settings
    private let keys: APIKeys
    var onChange: (() -> Void)?
    private var busy = false
    var controls: [NSView] { [base, model, key, save, remove] }

    init(settings: Settings, keys: APIKeys) {
        self.settings = settings
        self.keys = keys
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        base.stringValue = settings.compatibleModel?.base.absoluteString ?? ""
        model.stringValue = settings.compatibleModel?.id ?? ""
        base.placeholderString = "https://api.openai.com/v1"
        model.placeholderString = "Model ID from your provider"
        key.placeholderString = "Enter a key to save"
        base.delegate = self
        let fields = [("HTTPS base URL", base), ("Model ID", model), ("API key", key)]
        let rows = fields.map { title, field in
            field.setAccessibilityLabel(title)
            field.widthAnchor.constraint(equalToConstant: 240).isActive = true
            field.cell?.wraps = false
            field.cell?.isScrollable = true
            return SettingsLayout.row(title, control: field)
        }
        save.target = self
        save.action = #selector(saveClicked)
        remove.target = self
        remove.action = #selector(removeClicked)
        let actions = NSStackView(views: [remove, save])
        SettingsLayout.add(SettingsLayout.group(rows + [SettingsLayout.row("Connection", control: actions)]), to: self)
        SettingsLayout.add(active, to: self)
        SettingsLayout.add(status, to: self)
        status.show(nil)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func controlTextDidChange(_ notification: Notification) {
        key.stringValue = ""
        status.show(nil)
    }

    func refresh() {
        let saved = keys.saved.contains(.compatible)
        let current = settings.compatibleModel
        active.show(saved ? current.map { "Saved: " + $0.id + " at " + $0.base.absoluteString } : nil)
        remove.isHidden = !saved && !keys.unreadable.contains(.compatible)
        for case let control as NSControl in controls { control.isEnabled = !busy }
    }

    @objc private func saveClicked() { Task { await saveConnection() } }

    func saveConnection() async {
        guard !busy else { return }
        guard let choice = CompatibleModel(base: base.stringValue, id: model.stringValue) else {
            status.show("Enter a model ID and an HTTPS base URL without credentials, query, fragment or /chat/completions.")
            return
        }
        guard let value = try? choice.credential(key.stringValue) else {
            status.show("Enter the API key for this server.")
            return
        }
        busy = true
        refresh()
        status.show("Checking the key…")
        defer {
            busy = false
            refresh()
            onChange?()
        }
        let result = await keys.save(value, for: .compatible)
        switch result {
        case .works, .savedUnchecked:
            settings.compatibleModel = choice
            key.stringValue = ""
            status.show(result == .works ? "Key saved." : "Saved, but the server could not verify the key.")
        case .rejected: status.show("The server rejected the key. The changes were not saved.")
        case .notSaved, .skipped: status.show("The changes were not saved.")
        }
    }

    @objc private func removeClicked() { Task { await removeConnection() } }

    func removeConnection() async {
        guard !busy else { return }
        busy = true
        refresh()
        defer {
            busy = false
            refresh()
            onChange?()
        }
        do {
            try await keys.remove(for: .compatible)
            settings.compatibleModel = nil
            for field in [key, model, base] { field.stringValue = "" }
            status.show("Connection removed.")
        } catch {
            status.show("The key could not be removed.")
        }
    }
}
