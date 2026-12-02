import Cocoa

@MainActor
final class DictationMenuSection: NSObject, MenuSection, NSMenuItemValidation {
    private let controller: DictationController
    private let settings: Settings
    private let microphones: any DictationMicrophoneListing
    private let onMicrophoneChanged: () -> Void
    let replay = NSMenuItem(title: "Paste last dictation again", action: nil, keyEquivalent: "")
    let microphone = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
    private let claudeMissing = [NSMenuItem(title: "⚠️ Claude Code is not installed", action: nil, keyEquivalent: ""),
                                 NSMenuItem(title: "Text is pasted without polish", action: nil, keyEquivalent: "")]

    init(controller: DictationController, settings: Settings, microphones: any DictationMicrophoneListing,
         onMicrophoneChanged: @escaping () -> Void) {
        self.controller = controller
        self.settings = settings
        self.microphones = microphones
        self.onMicrophoneChanged = onMicrophoneChanged
    }

    func buildMenuSection(into menu: NSMenu) {
        menu.addItem(.sectionHeader(title: "Dictation"))
        for item in claudeMissing {
            item.isEnabled = false
            menu.addItem(item)
        }
        claudeMissing[1].indentationLevel = 1
        replay.target = self
        replay.action = #selector(pasteAgain)
        menu.addItem(replay)
        let choices = NSMenu(title: microphone.title)
        // validateMenuItem(_:) answers for replay only, so these items keep the enabled state that they are given.
        choices.autoenablesItems = false
        microphone.submenu = choices
        menu.addItem(microphone)
        menu.addItem(.separator())
        showClaudeNote()
        menuTick()
    }

    func menuWillOpen() {
        showClaudeNote()
        showMicrophones()
        menuTick()
    }

    func menuTick() { replay.isEnabled = controller.canPasteLast }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { controller.canPasteLast }
    @objc private func pasteAgain() { controller.pasteLastAgain() }

    private func showClaudeNote() {
        let installed = SummaryCLI.claude.installedPath() != nil
        for item in claudeMissing { item.isHidden = installed }
    }

    private func showMicrophones() {
        guard let choices = microphone.submenu else { return }
        choices.removeAllItems()
        for item in DictationMicrophoneOption.menuItems(selected: settings.dictationMicrophone,
                                                        devices: microphones.inputDevices()) {
            if item.isEnabled && !item.isSeparatorItem {
                item.target = self
                item.action = #selector(chooseMicrophone)
            }
            choices.addItem(item)
        }
    }

    @objc private func chooseMicrophone(_ item: NSMenuItem) {
        guard let option = DictationMicrophoneOption(menuItem: item) else { return }
        settings.dictationMicrophone = option.device
        onMicrophoneChanged()
    }
}

/// The microphone choices as menu items, for the menu bar submenu and the Settings pop-up.
extension DictationMicrophoneOption {
    @MainActor
    static func menuItems(selected: DictationInputDevice?, devices: DictationInputDevices) -> [NSMenuItem] {
        let items = list(selected: selected, devices: devices).map { option in
            let item = NSMenuItem(title: option.title, action: nil, keyEquivalent: "")
            item.representedObject = option
            item.state = option.isSelected ? .on : .off
            item.isEnabled = option.isAvailable
            return item
        }
        return items.count > 1 ? [items[0], .separator()] + items.dropFirst() : items
    }

    /// The option of an item from `menuItems`. Nil for a separator or another item.
    @MainActor
    init?(menuItem: NSMenuItem) {
        guard let option = menuItem.representedObject as? DictationMicrophoneOption else { return nil }
        self = option
    }
}
