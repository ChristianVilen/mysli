import Cocoa
import Carbon.HIToolbox

/// The tools that start from the menu. Each row does what its shortcut does, and shows while its tool is on.
@MainActor
final class ToolsMenuSection: NSObject, MenuSection {
    /// `HotkeyShortcut.showsInStatusMenu` reads this list, so a row and the release of its shortcut stay together.
    nonisolated static let rows: [(shortcut: HotkeyShortcut, tool: MysliTool, title: String)] = [
        (.captureArea, .screenshots, "Capture Area"),
        (.captureFullScreen, .screenshots, "Capture Full Screen"),
        (.clipboardHistory, .clipboard, "Clipboard History"),
        (.openLauncher, .launcher, "Open Launcher")
    ]

    private let isOn: (MysliTool) -> Bool
    private let combinations: () -> [HotkeyShortcut: KeyCombination]
    private let start: (HotkeyShortcut) -> Void
    private let items: [NSMenuItem]

    init(isOn: @escaping (MysliTool) -> Bool,
         combinations: @escaping () -> [HotkeyShortcut: KeyCombination],
         start: @escaping (HotkeyShortcut) -> Void) {
        self.isOn = isOn
        self.combinations = combinations
        self.start = start
        items = Self.rows.map { NSMenuItem(title: $0.title, action: #selector(rowClicked), keyEquivalent: "") }
        super.init()
        for (row, item) in zip(Self.rows, items) {
            item.target = self
            item.representedObject = row.shortcut
            // On some keyboard layouts macOS would replace the key with one that is not the user's shortcut.
            item.allowsAutomaticKeyEquivalentLocalization = false
        }
    }

    func buildMenuSection(into menu: NSMenu) {
        items.forEach(menu.addItem)
        menuWillOpen()
    }

    func menuWillOpen() {
        let combinations = combinations()
        for (row, item) in zip(Self.rows, items) {
            item.isHidden = !isOn(row.tool)
            let combination = combinations[row.shortcut]
            let key = combination?.menuKeyEquivalent
            item.keyEquivalent = key ?? ""
            item.keyEquivalentModifierMask = key == nil ? [] : combination?.modifierFlags ?? []
        }
    }

    func menuTick() {}

    @objc private func rowClicked(_ sender: NSMenuItem) {
        guard let shortcut = sender.representedObject as? HotkeyShortcut else { return }
        start(shortcut)
    }
}

extension KeyCombination {
    var modifierFlags: NSEvent.ModifierFlags {
        [(controlKey, NSEvent.ModifierFlags.control), (optionKey, .option), (shiftKey, .shift), (cmdKey, .command)]
            .reduce(into: []) { if modifiers & UInt32($1.0) != 0 { $0.insert($1.1) } }
    }

    /// The key as a menu item writes it. Nil for a keypad key and for a key without a name, because the item
    /// matches characters and would then react to another key.
    var menuKeyEquivalent: String? {
        func functionKey(_ code: Int) -> String? { UnicodeScalar(code).map { String(Character($0)) } }
        switch Int(keyCode) {
        case kVK_Space: return " "
        case kVK_Return: return "\r"
        case kVK_Tab: return "\t"
        case kVK_Escape: return "\u{1B}"
        // The two delete characters are from the Apple documentation of `NSMenuItem.keyEquivalent`.
        case kVK_Delete: return functionKey(NSBackspaceCharacter)
        case kVK_ForwardDelete: return functionKey(NSDeleteCharacter)
        case kVK_LeftArrow: return functionKey(NSLeftArrowFunctionKey)
        case kVK_RightArrow: return functionKey(NSRightArrowFunctionKey)
        case kVK_UpArrow: return functionKey(NSUpArrowFunctionKey)
        case kVK_DownArrow: return functionKey(NSDownArrowFunctionKey)
        case kVK_Home: return functionKey(NSHomeFunctionKey)
        case kVK_End: return functionKey(NSEndFunctionKey)
        case kVK_PageUp: return functionKey(NSPageUpFunctionKey)
        case kVK_PageDown: return functionKey(NSPageDownFunctionKey)
        case kVK_ANSI_KeypadEnter: return nil
        default:
            let name = keycap.symbol
            if name.count == 1 { return name.lowercased() }
            guard name.first == "F", let number = Int(name.dropFirst()) else { return nil }
            return functionKey(NSF1FunctionKey + number - 1)
        }
    }
}
