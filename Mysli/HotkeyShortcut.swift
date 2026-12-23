import Cocoa
import Carbon.HIToolbox

/// A Carbon virtual key code with normalized Carbon modifier flags (Control, Option, Shift, Command).
struct KeyCombination: Equatable, Hashable {
    static let allowedModifiersMask: UInt32 = UInt32(controlKey | optionKey | shiftKey | cmdKey)

    private static let modifierKeyCodes: Set<UInt32> = [
        UInt32(kVK_Command), UInt32(kVK_RightCommand),
        UInt32(kVK_Shift), UInt32(kVK_RightShift),
        UInt32(kVK_Option), UInt32(kVK_RightOption),
        UInt32(kVK_Control), UInt32(kVK_RightControl),
        UInt32(kVK_CapsLock), UInt32(kVK_Function)
    ]

    let keyCode: UInt32
    let modifiers: UInt32

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers & Self.allowedModifiersMask
    }

    var hasModifier: Bool { modifiers != 0 }

    /// Shift or Option alone with a printing key. Option+Space is not here: it is a usual launcher shortcut,
    /// and it types only a space.
    var typesText: Bool {
        switch Int(modifiers) {
        case shiftKey: Self.printingKeyCodes.contains(Int(keyCode))
        case optionKey: Self.printingKeyCodes.contains(Int(keyCode)) && Int(keyCode) != kVK_Space
        default: false
        }
    }

    /// Command alone with the key of Copy, Paste, Cut, Undo, Select All, Quit, Close, or Save.
    var isEditingCommand: Bool {
        Int(modifiers) == cmdKey && Self.editingCommandKeyCodes.contains(Int(keyCode))
    }

    private static let editingCommandKeyCodes: Set<Int> = [
        kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_A, kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_S
    ]

    /// The virtual key codes from A (0) to Grave (50) all print, except Return and Tab. The rest is on the keypad
    /// and on Japanese keyboards.
    private static let printingKeyCodes: Set<Int> = Set(kVK_ANSI_A...kVK_ANSI_Grave)
        .subtracting([kVK_Return, kVK_Tab])
        .union(kVK_ANSI_Keypad0...kVK_ANSI_Keypad7)
        .union([kVK_ANSI_Keypad8, kVK_ANSI_Keypad9, kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadMultiply, kVK_ANSI_KeypadPlus,
                kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadEquals, kVK_JIS_Yen, kVK_JIS_Underscore,
                kVK_JIS_KeypadComma])

    static func isModifierKeyCode(_ keyCode: UInt32) -> Bool {
        modifierKeyCodes.contains(keyCode)
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        return mask
    }

    static func from(event: NSEvent) -> KeyCombination? {
        guard event.type == .keyDown else { return nil }
        let code = UInt32(event.keyCode)
        guard !isModifierKeyCode(code) else { return nil }
        return KeyCombination(keyCode: code, modifiers: carbonModifiers(from: event.modifierFlags))
    }

    /// In the order macOS menus show modifiers.
    var modifierKeycaps: [Keycap] {
        [(controlKey, Keycap(symbol: "⌃", name: "Control")),
         (optionKey, Keycap(symbol: "⌥", name: "Option")),
         (shiftKey, Keycap(symbol: "⇧", name: "Shift")),
         (cmdKey, Keycap(symbol: "⌘", name: "Command"))]
            .filter { modifiers & UInt32($0.0) != 0 }
            .map(\.1)
    }

    var keycap: Keycap { Self.keycap(for: keyCode) }

    var allKeycaps: [Keycap] { modifierKeycaps + [keycap] }

    /// Compact form for menu warnings and logs, e.g. "⌃⌥←", "⌃⌥Return", "Escape".
    var compactLabel: String {
        let keyText: String
        switch Int(keyCode) {
        case kVK_Return: keyText = "Return"
        case kVK_Escape: keyText = "Escape"
        default: keyText = keycap.symbol
        }
        return modifierKeycaps.map(\.symbol).joined() + keyText
    }

    /// Spaced symbols for display inside a shortcut recorder button, e.g. "⌃ ⌥ C".
    var displaySymbols: String {
        allKeycaps.map(\.symbol).joined(separator: " ")
    }

    /// Spoken name for VoiceOver and pop-up items, e.g. "Control + Option + D".
    var spokenName: String {
        allKeycaps.map(\.name).joined(separator: " + ")
    }

    private static func keycap(for keyCode: UInt32) -> Keycap {
        switch Int(keyCode) {
        case kVK_ANSI_A: Keycap(symbol: "A", name: "A")
        case kVK_ANSI_B: Keycap(symbol: "B", name: "B")
        case kVK_ANSI_C: Keycap(symbol: "C", name: "C")
        case kVK_ANSI_D: Keycap(symbol: "D", name: "D")
        case kVK_ANSI_E: Keycap(symbol: "E", name: "E")
        case kVK_ANSI_F: Keycap(symbol: "F", name: "F")
        case kVK_ANSI_G: Keycap(symbol: "G", name: "G")
        case kVK_ANSI_H: Keycap(symbol: "H", name: "H")
        case kVK_ANSI_I: Keycap(symbol: "I", name: "I")
        case kVK_ANSI_J: Keycap(symbol: "J", name: "J")
        case kVK_ANSI_K: Keycap(symbol: "K", name: "K")
        case kVK_ANSI_L: Keycap(symbol: "L", name: "L")
        case kVK_ANSI_M: Keycap(symbol: "M", name: "M")
        case kVK_ANSI_N: Keycap(symbol: "N", name: "N")
        case kVK_ANSI_O: Keycap(symbol: "O", name: "O")
        case kVK_ANSI_P: Keycap(symbol: "P", name: "P")
        case kVK_ANSI_Q: Keycap(symbol: "Q", name: "Q")
        case kVK_ANSI_R: Keycap(symbol: "R", name: "R")
        case kVK_ANSI_S: Keycap(symbol: "S", name: "S")
        case kVK_ANSI_T: Keycap(symbol: "T", name: "T")
        case kVK_ANSI_U: Keycap(symbol: "U", name: "U")
        case kVK_ANSI_V: Keycap(symbol: "V", name: "V")
        case kVK_ANSI_W: Keycap(symbol: "W", name: "W")
        case kVK_ANSI_X: Keycap(symbol: "X", name: "X")
        case kVK_ANSI_Y: Keycap(symbol: "Y", name: "Y")
        case kVK_ANSI_Z: Keycap(symbol: "Z", name: "Z")
        case kVK_ANSI_0: Keycap(symbol: "0", name: "0")
        case kVK_ANSI_1: Keycap(symbol: "1", name: "1")
        case kVK_ANSI_2: Keycap(symbol: "2", name: "2")
        case kVK_ANSI_3: Keycap(symbol: "3", name: "3")
        case kVK_ANSI_4: Keycap(symbol: "4", name: "4")
        case kVK_ANSI_5: Keycap(symbol: "5", name: "5")
        case kVK_ANSI_6: Keycap(symbol: "6", name: "6")
        case kVK_ANSI_7: Keycap(symbol: "7", name: "7")
        case kVK_ANSI_8: Keycap(symbol: "8", name: "8")
        case kVK_ANSI_9: Keycap(symbol: "9", name: "9")
        case kVK_ANSI_Minus: Keycap(symbol: "-", name: "Minus")
        case kVK_ANSI_Equal: Keycap(symbol: "=", name: "Equal")
        case kVK_ANSI_LeftBracket: Keycap(symbol: "[", name: "Left Bracket")
        case kVK_ANSI_RightBracket: Keycap(symbol: "]", name: "Right Bracket")
        case kVK_ANSI_Quote: Keycap(symbol: "'", name: "Quote")
        case kVK_ANSI_Semicolon: Keycap(symbol: ";", name: "Semicolon")
        case kVK_ANSI_Backslash: Keycap(symbol: "\\", name: "Backslash")
        case kVK_ANSI_Comma: Keycap(symbol: ",", name: "Comma")
        case kVK_ANSI_Slash: Keycap(symbol: "/", name: "Slash")
        case kVK_ANSI_Period: Keycap(symbol: ".", name: "Period")
        case kVK_ANSI_Grave: Keycap(symbol: "`", name: "Grave")
        case kVK_ISO_Section: Keycap(symbol: "§", name: "Section")
        case kVK_Return: Keycap(symbol: "↵", name: "Return")
        case kVK_Tab: Keycap(symbol: "⇥", name: "Tab")
        case kVK_Space: Keycap(symbol: "Space", name: "Space")
        case kVK_Delete: Keycap(symbol: "⌫", name: "Delete")
        case kVK_ForwardDelete: Keycap(symbol: "⌦", name: "Forward Delete")
        case kVK_Escape: Keycap(symbol: "⎋", name: "Escape")
        case kVK_LeftArrow: Keycap(symbol: "←", name: "Left Arrow")
        case kVK_RightArrow: Keycap(symbol: "→", name: "Right Arrow")
        case kVK_UpArrow: Keycap(symbol: "↑", name: "Up Arrow")
        case kVK_DownArrow: Keycap(symbol: "↓", name: "Down Arrow")
        case kVK_Home: Keycap(symbol: "↖", name: "Home")
        case kVK_End: Keycap(symbol: "↘", name: "End")
        case kVK_PageUp: Keycap(symbol: "⇞", name: "Page Up")
        case kVK_PageDown: Keycap(symbol: "⇟", name: "Page Down")
        case kVK_F1: Keycap(symbol: "F1", name: "F1")
        case kVK_F2: Keycap(symbol: "F2", name: "F2")
        case kVK_F3: Keycap(symbol: "F3", name: "F3")
        case kVK_F4: Keycap(symbol: "F4", name: "F4")
        case kVK_F5: Keycap(symbol: "F5", name: "F5")
        case kVK_F6: Keycap(symbol: "F6", name: "F6")
        case kVK_F7: Keycap(symbol: "F7", name: "F7")
        case kVK_F8: Keycap(symbol: "F8", name: "F8")
        case kVK_F9: Keycap(symbol: "F9", name: "F9")
        case kVK_F10: Keycap(symbol: "F10", name: "F10")
        case kVK_F11: Keycap(symbol: "F11", name: "F11")
        case kVK_F12: Keycap(symbol: "F12", name: "F12")
        case kVK_F13: Keycap(symbol: "F13", name: "F13")
        case kVK_F14: Keycap(symbol: "F14", name: "F14")
        case kVK_F15: Keycap(symbol: "F15", name: "F15")
        case kVK_F16: Keycap(symbol: "F16", name: "F16")
        case kVK_F17: Keycap(symbol: "F17", name: "F17")
        case kVK_F18: Keycap(symbol: "F18", name: "F18")
        case kVK_F19: Keycap(symbol: "F19", name: "F19")
        case kVK_F20: Keycap(symbol: "F20", name: "F20")
        case kVK_ANSI_Keypad0: Keycap(symbol: "Keypad 0", name: "Keypad 0")
        case kVK_ANSI_Keypad1: Keycap(symbol: "Keypad 1", name: "Keypad 1")
        case kVK_ANSI_Keypad2: Keycap(symbol: "Keypad 2", name: "Keypad 2")
        case kVK_ANSI_Keypad3: Keycap(symbol: "Keypad 3", name: "Keypad 3")
        case kVK_ANSI_Keypad4: Keycap(symbol: "Keypad 4", name: "Keypad 4")
        case kVK_ANSI_Keypad5: Keycap(symbol: "Keypad 5", name: "Keypad 5")
        case kVK_ANSI_Keypad6: Keycap(symbol: "Keypad 6", name: "Keypad 6")
        case kVK_ANSI_Keypad7: Keycap(symbol: "Keypad 7", name: "Keypad 7")
        case kVK_ANSI_Keypad8: Keycap(symbol: "Keypad 8", name: "Keypad 8")
        case kVK_ANSI_Keypad9: Keycap(symbol: "Keypad 9", name: "Keypad 9")
        case kVK_ANSI_KeypadDecimal: Keycap(symbol: "Keypad .", name: "Keypad Decimal")
        case kVK_ANSI_KeypadMultiply: Keycap(symbol: "Keypad *", name: "Keypad Multiply")
        case kVK_ANSI_KeypadPlus: Keycap(symbol: "Keypad +", name: "Keypad Plus")
        case kVK_ANSI_KeypadClear: Keycap(symbol: "Clear", name: "Keypad Clear")
        case kVK_ANSI_KeypadDivide: Keycap(symbol: "Keypad /", name: "Keypad Divide")
        case kVK_ANSI_KeypadEnter: Keycap(symbol: "⌤", name: "Keypad Enter")
        case kVK_ANSI_KeypadMinus: Keycap(symbol: "Keypad -", name: "Keypad Minus")
        case kVK_ANSI_KeypadEquals: Keycap(symbol: "Keypad =", name: "Keypad Equals")
        default: Keycap(symbol: "Key \(keyCode)", name: "Key \(keyCode)")
        }
    }
}

enum ShortcutValidationError: Equatable {
    case notCustomizable
    case missingModifier
    case typesText
    case editingCommand
    case duplicate(HotkeyShortcut)

    var message: String {
        switch self {
        case .typesText:
            return "This key types text. Add Control or Command."
        case .editingCommand:
            return "Apps use this for a common command, such as Copy or Quit. Add another modifier key."
        case .notCustomizable:
            return "This shortcut cannot be changed."
        case .missingModifier:
            return "Use at least one modifier key (Control, Option, Shift, or Command)."
        case .duplicate(let other):
            return "Already used by \(other.actionTitle)."
        }
    }
}

enum HotkeyShortcut: String, CaseIterable {
    case captureFullScreen, captureArea, clipboardHistory
    case tileLeft, tileRight, tileTop, tileBottom, maximize, center
    case dictation, dictationEscape
    case openLauncher, openEmojiPicker, openMenuSearch, openFileSearch

    static var defaultCombinations: [HotkeyShortcut: KeyCombination] {
        Dictionary(uniqueKeysWithValues: allCases.compactMap { shortcut in
            shortcut.defaultCombination.map { (shortcut, $0) }
        })
    }

    /// Escape while cancelling dictation is reserved transiently and has no modifier, so it stays fixed.
    var isCustomizable: Bool { self != .dictationEscape }

    /// The binding active before customization, or `nil` for optional shortcuts that start unbound.
    var defaultCombination: KeyCombination? {
        switch self {
        case .dictation: KeyCombination(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(controlKey | optionKey))
        case .dictationEscape: KeyCombination(keyCode: UInt32(kVK_Escape), modifiers: 0)
        case .captureFullScreen: KeyCombination(keyCode: UInt32(kVK_ANSI_3), modifiers: UInt32(cmdKey | shiftKey))
        case .captureArea: KeyCombination(keyCode: UInt32(kVK_ANSI_4), modifiers: UInt32(cmdKey | shiftKey))
        case .clipboardHistory: KeyCombination(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | shiftKey))
        case .tileLeft: KeyCombination(keyCode: UInt32(kVK_LeftArrow), modifiers: UInt32(controlKey | optionKey))
        case .tileRight: KeyCombination(keyCode: UInt32(kVK_RightArrow), modifiers: UInt32(controlKey | optionKey))
        case .tileTop: KeyCombination(keyCode: UInt32(kVK_UpArrow), modifiers: UInt32(controlKey | optionKey))
        case .tileBottom: KeyCombination(keyCode: UInt32(kVK_DownArrow), modifiers: UInt32(controlKey | optionKey))
        case .maximize: KeyCombination(keyCode: UInt32(kVK_Return), modifiers: UInt32(controlKey | optionKey))
        case .center: KeyCombination(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(controlKey | optionKey))
        case .openLauncher: KeyCombination(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey))
        case .openEmojiPicker: KeyCombination(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | cmdKey))
        case .openMenuSearch: nil
        case .openFileSearch: nil
        }
    }

    var isTiling: Bool {
        switch self {
        case .tileLeft, .tileRight, .tileTop, .tileBottom, .maximize, .center: return true
        default: return false
        }
    }

    var isScreenshot: Bool { self == .captureFullScreen || self == .captureArea }

    /// `HotkeyManager` takes these shortcuts from Carbon while the menu is open, because macOS would not deliver them.
    var showsInStatusMenu: Bool { ToolsMenuSection.rows.contains { $0.shortcut == self } }

    var isLauncher: Bool { self == .openLauncher || self == .openEmojiPicker || self == .openMenuSearch || self == .openFileSearch }

    /// Short description used in parenthetical menu warnings and logs.
    var shortDescription: String {
        switch self {
        case .dictation: return "dictation"
        case .dictationEscape: return "cancel dictation"
        case .captureFullScreen: return "full screen"
        case .captureArea: return "selected area"
        case .clipboardHistory: return "clipboard history"
        case .tileLeft: return "tile left"
        case .tileRight: return "tile right"
        case .tileTop: return "tile top"
        case .tileBottom: return "tile bottom"
        case .maximize: return "maximize"
        case .center: return "center"
        case .openLauncher: return "launcher"
        case .openEmojiPicker: return "emoji & symbols"
        case .openMenuSearch: return "search menu items"
        case .openFileSearch: return "file search"
        }
    }

    /// Human-readable action name used in duplicate-binding validation messages.
    var actionTitle: String {
        switch self {
        case .dictation: return "Alternative dictation key"
        case .dictationEscape: return "Cancel dictation"
        case .captureFullScreen: return "Capture the screen under the pointer"
        case .captureArea: return "Capture an area"
        case .clipboardHistory: return "Open clipboard history"
        case .tileLeft: return "Tile left"
        case .tileRight: return "Tile right"
        case .tileTop: return "Tile top"
        case .tileBottom: return "Tile bottom"
        case .maximize: return "Maximize or restore"
        case .center: return "Center window"
        case .openLauncher: return "Open Launcher"
        case .openEmojiPicker: return "Open Emoji & Symbols"
        case .openMenuSearch: return "Open Search Menu Items"
        case .openFileSearch: return "Open File Search"
        }
    }

    func label(for combination: KeyCombination) -> String {
        "\(combination.compactLabel) (\(shortDescription))"
    }

    var binding: HotkeyBinding {
        switch self {
        case .dictation: return .dictationHold
        case .dictationEscape: return .dictationCancel
        case .captureFullScreen: return .action(.captureFullScreen)
        case .captureArea: return .action(.captureArea)
        case .clipboardHistory: return .action(.showClipboardHistory)
        case .tileLeft: return .action(.tile(.half(.left)))
        case .tileRight: return .action(.tile(.half(.right)))
        case .tileTop: return .action(.tile(.half(.up)))
        case .tileBottom: return .action(.tile(.half(.down)))
        case .maximize: return .action(.tile(.maximize))
        case .center: return .action(.tile(.center))
        case .openLauncher: return .action(.toggleLauncher)
        case .openEmojiPicker: return .action(.toggleEmojiPicker)
        case .openMenuSearch: return .action(.toggleMenuSearch)
        case .openFileSearch: return .action(.toggleFileSearch)
        }
    }
}

/// An action fires on press only. The dictation hold also reports its release.
enum HotkeyBinding {
    case action(HotkeyAction)
    case dictationHold
    case dictationCancel
}

struct Keycap: Equatable {
    let symbol: String
    /// What VoiceOver says for the symbol.
    let name: String
}

enum HotkeyRegistrationFailure: Equatable {
    case systemConflict
    case systemLookupFailed(OSStatus)
    case registrationFailed(OSStatus)
    case releaseFailed(OSStatus)
}

struct HotkeyRegistrationIssue: Equatable {
    let shortcut: HotkeyShortcut
    let combination: KeyCombination
    let failure: HotkeyRegistrationFailure

    init(shortcut: HotkeyShortcut, combination: KeyCombination, failure: HotkeyRegistrationFailure) {
        self.shortcut = shortcut
        self.combination = combination
        self.failure = failure
    }

    var label: String { shortcut.label(for: combination) }

    var isDefaultSystemConflict: Bool {
        shortcut.defaultCombination == combination && failure == .systemConflict
    }

    var isDefaultSpotlightConflict: Bool {
        shortcut == .openLauncher && isDefaultSystemConflict
    }
}
