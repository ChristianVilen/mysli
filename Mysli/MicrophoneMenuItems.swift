import Cocoa

/// The microphone choices as menu items, for the menu bar submenu, the Settings pop-up, and the
/// Switch buttons of the dictation pill and the meeting controls.
extension MicrophoneOption {
    @MainActor
    static func menuItems(selected: MicrophoneDevice?, devices: MicrophoneDevices,
                          target: AnyObject? = nil, action: Selector? = nil) -> [NSMenuItem] {
        let items = list(selected: selected, devices: devices).map { option in
            let item = NSMenuItem(title: option.title, action: option.isAvailable ? action : nil, keyEquivalent: "")
            item.representedObject = option
            item.state = option.isSelected ? .on : .off
            item.isEnabled = option.isAvailable
            if option.isAvailable { item.target = target }
            return item
        }
        return items.count > 1 ? [items[0], .separator()] + items.dropFirst() : items
    }

    /// The option of an item from `menuItems`. Nil for a separator or another item.
    @MainActor
    init?(menuItem: NSMenuItem) {
        guard let option = menuItem.representedObject as? MicrophoneOption else { return nil }
        self = option
    }
}
