import Cocoa

/// The microphone for meetings and dictation. The row shows only when there is something to choose, or when the
/// saved microphone is not connected.
@MainActor
final class MicrophoneMenuSection: NSObject, MenuSection {
    private let microphones: any MicrophoneListing
    private let selected: () -> MicrophoneDevice?
    private let choose: (MicrophoneDevice?) -> Void
    private let item = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
    private let choices = NSMenu(title: "Microphone")

    init(microphones: any MicrophoneListing,
         selected: @escaping () -> MicrophoneDevice?,
         choose: @escaping (MicrophoneDevice?) -> Void) {
        self.microphones = microphones
        self.selected = selected
        self.choose = choose
        super.init()
        // `menuItems` turns off a choice that is not connected.
        choices.autoenablesItems = false
        item.submenu = choices
        item.isHidden = true
    }

    func buildMenuSection(into menu: NSMenu) { menu.addItem(item) }

    func menuWillOpen() {
        let selected = selected()
        let devices = microphones.inputDevices()
        item.isHidden = devices.all.count < 2
            && !MicrophoneChoice(selected: selected, devices: devices).selectionMissing
        choices.items = MicrophoneOption.menuItems(selected: selected, devices: devices,
                                                   target: self, action: #selector(microphoneClicked))
    }

    func menuTick() {}

    @objc private func microphoneClicked(_ sender: NSMenuItem) {
        guard let option = MicrophoneOption(menuItem: sender) else { return }
        choose(option.device)
    }
}
