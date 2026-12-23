import Cocoa

/// The model and the port of Ollama on the AI page. It writes a preference only when the user chooses a
/// model or changes the port, and it never selects a model by itself.
@MainActor
final class OllamaSettingsView: NSStackView {
    let model = NSPopUpButton()
    let refreshModels = NSButton(title: "Refresh", target: nil, action: nil)
    let port = NSTextField(string: "")
    let status = SettingsNote()
    let modelRow: NSView
    let portRow: NSView

    /// Runs after a choice of the user.
    var onChange: (() -> Void)?

    var controls: [NSView] { [model, refreshModels, port] }

    private let settings: Settings
    private let models: OllamaModels
    private var portIsInvalid = false

    init(settings: Settings, models: OllamaModels) {
        self.settings = settings
        self.models = models
        let modelControls = NSStackView(views: [model, refreshModels])
        modelControls.spacing = 6
        modelRow = SettingsLayout.row("Ollama model", control: modelControls)
        portRow = SettingsLayout.row("Port", detail: "Ollama uses \(OllamaChoice.defaultPort), unless you changed it.",
                                     control: port)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8

        model.autoenablesItems = false
        model.target = self
        model.action = #selector(modelChosen)
        model.setAccessibilityLabel("Ollama model")
        refreshModels.target = self
        refreshModels.action = #selector(refreshClicked)
        refreshModels.setAccessibilityLabel("Refresh the Ollama models")
        port.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        port.alignment = .right
        port.placeholderString = String(OllamaChoice.defaultPort)
        port.cell?.sendsActionOnEndEditing = true
        port.target = self
        port.action = #selector(portEdited)
        port.setAccessibilityLabel("Ollama port")
        port.widthAnchor.constraint(equalToConstant: 64).isActive = true

        SettingsLayout.add(SettingsLayout.group([modelRow, portRow]), to: self)
        SettingsLayout.add(status, to: self)
        SettingsLayout.add(SettingsNote("Ollama’s cloud models are not in the list, because they send your text to ollama.com. "
                                        + "\(Bundle.main.appName) never downloads a model and never starts Ollama."), to: self)
        models.addObserver { [weak self] in self?.refresh() }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows the saved choices and the last list. Writes nothing and sends no request.
    func refresh() {
        showModels()
        // An answer of the server can come while the user types. An invalid text stays beside its message.
        if port.currentEditor() == nil, !portIsInvalid { port.stringValue = String(settings.ollamaPort) }
        status.show(statusText)
    }

    private func showModels() {
        let chosen = settings.ollamaModel
        let names = models.state.names ?? chosen.map { [$0] } ?? []
        model.removeAllItems()
        if chosen == nil {
            model.addItem(withTitle: "Choose a model")
            model.lastItem?.isEnabled = false
        } else if let chosen, !names.contains(chosen) {
            model.addItems([("\(chosen) (not installed)", chosen)])
            model.lastItem?.isEnabled = false
        }
        model.addItems(names.map { ($0, $0) })
        if let chosen { model.select(representedObject: chosen) } else { model.selectItem(at: 0) }
        model.toolTip = chosen
    }

    private var statusText: String? {
        if portIsInvalid { return "⚠️ Type a port from 1 to 65535." }
        let consequence = "so meetings get a transcript but no summary."
        switch models.state {
        case .idle:
            return nil
        case .loading:
            return "Asking Ollama for its models…"
        case .failed(let error):
            guard let step = error.firstStep else { return "⚠️ \(error.shortReason). Click Refresh to try again." }
            return "⚠️ \(error.shortReason). \(step), then click Refresh."
        case .loaded(let names) where names.isEmpty:
            return "⚠️ Ollama has no model that can write summaries, \(consequence) Download a model in Ollama, then click Refresh."
        case .loaded(let names):
            guard let chosen = settings.ollamaModel else { return "⚠️ No Ollama model is chosen, \(consequence) Choose one above." }
            guard !names.contains(chosen) else { return nil }
            return "⚠️ \(chosen) is not installed in Ollama, \(consequence) Choose another model, or download it in Ollama, then click Refresh."
        }
    }

    @objc private func modelChosen() {
        guard let name = model.selectedItem?.representedObject as? String else { return }
        settings.ollamaModel = name
        refresh()
        onChange?()
    }

    @objc private func portEdited() {
        let saved = settings.ollamaPort
        if savePort(), settings.ollamaPort != saved { models.refresh() }
    }

    /// A click on a button does not end the edit of the field, so an open edit of the port counts first.
    @objc private func refreshClicked() {
        if savePort() { models.refresh() }
    }

    /// False when the text is no port. Then nothing is saved.
    private func savePort() -> Bool {
        let typed = Int(port.stringValue.trimmingCharacters(in: .whitespaces)).flatMap { OllamaChoice.isValid(port: $0) ? $0 : nil }
        portIsInvalid = typed == nil
        status.show(statusText)
        guard let typed else { return false }
        port.stringValue = String(typed)
        if typed != settings.ollamaPort {
            settings.ollamaPort = typed
            onChange?()
        }
        return true
    }
}
