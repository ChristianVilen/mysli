import Cocoa

@MainActor
final class DictationMenuSection: NSObject, MenuSection, NSMenuItemValidation {
    private let controller: DictationController
    private let settings: Settings
    private let microphones: any MicrophoneListing
    private let keyState: @MainActor (LLMProvider) -> APIKeyState
    private let onDeviceAvailable: @MainActor () -> Bool
    private let onMicrophoneChanged: () -> Void
    let replay = NSMenuItem(title: "Paste last dictation again", action: nil, keyEquivalent: "")
    let microphone = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
    private let polishWarning = [NSMenuItem(title: "", action: nil, keyEquivalent: ""),
                                 NSMenuItem(title: "", action: nil, keyEquivalent: "")]

    /// `keyState` must not read the Keychain, because the menu opens on the main thread.
    init(controller: DictationController, settings: Settings, microphones: any MicrophoneListing,
         keyState: @escaping @MainActor (LLMProvider) -> APIKeyState,
         onDeviceAvailable: @escaping @MainActor () -> Bool = { false },
         onMicrophoneChanged: @escaping () -> Void) {
        self.controller = controller
        self.settings = settings
        self.microphones = microphones
        self.keyState = keyState
        self.onDeviceAvailable = onDeviceAvailable
        self.onMicrophoneChanged = onMicrophoneChanged
    }

    func buildMenuSection(into menu: NSMenu) {
        menu.addItem(.toolHeader(.dictation))
        for item in polishWarning {
            item.isEnabled = false
            menu.addItem(item)
        }
        polishWarning[1].indentationLevel = 1
        replay.target = self
        replay.action = #selector(pasteAgain)
        menu.addItem(replay)
        let choices = NSMenu(title: microphone.title)
        // validateMenuItem(_:) answers for replay only, so these items keep the enabled state that they are given.
        choices.autoenablesItems = false
        microphone.submenu = choices
        menu.addItem(microphone)
        menu.addItem(.separator())
        showPolishNote()
        menuTick()
    }

    func menuWillOpen() {
        showPolishNote()
        showMicrophones()
        menuTick()
    }

    func menuTick() { replay.isEnabled = controller.canPasteLast }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { controller.canPasteLast }
    @objc private func pasteAgain() { controller.pasteLastAgain() }

    private func showPolishNote() {
        let tool = DictationPolishTool.inEffect(chosen: settings.dictationPolishTool,
                                                hasAnthropicKey: keyState(.anthropic) != .missing)
        func providerLines(for provider: LLMProvider) -> [String] {
            switch keyState(provider) {
            case .saved: []
            case .rejected: ["⚠️ \(provider.title) did not accept the API key",
                             "Check it in \(SettingsPage.ai.settingsPath)"]
            case .missing: ["⚠️ No \(provider.title) key saved",
                            "Text is pasted without polish"]
            }
        }
        let lines: [String] = switch tool {
        case .claudeAPI: providerLines(for: .anthropic)
        case .geminiAPI: providerLines(for: .google)
        case .claudeCode:
            SummaryCLI.claude.installedPath() == nil
                ? ["⚠️ \(SummaryCLI.claude.productName) is not installed", "Text is pasted without polish"]
                : []
        case .appleOnDevice:
            onDeviceAvailable()
                ? []
                : ["⚠️ \(tool.title) is not available", "Text is pasted without polish"]
        case .localOnly: []
        }
        for (item, line) in zip(polishWarning, lines) { item.title = line }
        for item in polishWarning { item.isHidden = lines.isEmpty }
    }

    private func showMicrophones() {
        guard let choices = microphone.submenu else { return }
        choices.removeAllItems()
        for item in MicrophoneOption.menuItems(selected: settings.microphone, devices: microphones.inputDevices(),
                                               target: self, action: #selector(chooseMicrophone)) {
            choices.addItem(item)
        }
    }

    @objc private func chooseMicrophone(_ item: NSMenuItem) {
        guard let option = MicrophoneOption(menuItem: item) else { return }
        settings.microphone = option.device
        onMicrophoneChanged()
    }
}
