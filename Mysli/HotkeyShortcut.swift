import Carbon.HIToolbox

enum HotkeyShortcut: CaseIterable {
    case captureFullScreen, captureArea, clipboardHistory
    case tileLeft, tileRight, tileTop, tileBottom, maximize, center
    case dictation, dictationEscape

    var keyCode: UInt32 {
        switch self {
        case .dictation: return UInt32(kVK_ANSI_D)
        case .dictationEscape: return UInt32(kVK_Escape)
        case .captureFullScreen: return UInt32(kVK_ANSI_3)
        case .captureArea: return UInt32(kVK_ANSI_4)
        case .clipboardHistory, .center: return UInt32(kVK_ANSI_C)
        case .tileLeft: return UInt32(kVK_LeftArrow)
        case .tileRight: return UInt32(kVK_RightArrow)
        case .tileTop: return UInt32(kVK_UpArrow)
        case .tileBottom: return UInt32(kVK_DownArrow)
        case .maximize: return UInt32(kVK_Return)
        }
    }

    var keycap: Keycap {
        switch self {
        case .dictation: return Keycap(symbol: "D", name: "D")
        case .dictationEscape: return Keycap(symbol: "⎋", name: "Escape")
        case .captureFullScreen: return Keycap(symbol: "3", name: "3")
        case .captureArea: return Keycap(symbol: "4", name: "4")
        case .clipboardHistory, .center: return Keycap(symbol: "C", name: "C")
        case .tileLeft: return Keycap(symbol: "←", name: "Left Arrow")
        case .tileRight: return Keycap(symbol: "→", name: "Right Arrow")
        case .tileTop: return Keycap(symbol: "↑", name: "Up Arrow")
        case .tileBottom: return Keycap(symbol: "↓", name: "Down Arrow")
        case .maximize: return Keycap(symbol: "↵", name: "Return")
        }
    }

    /// In the order macOS menus show modifiers.
    var modifierKeycaps: [Keycap] {
        [(controlKey, Keycap(symbol: "⌃", name: "Control")), (optionKey, Keycap(symbol: "⌥", name: "Option")),
         (shiftKey, Keycap(symbol: "⇧", name: "Shift")), (cmdKey, Keycap(symbol: "⌘", name: "Command"))]
            .filter { modifiers & UInt32($0.0) != 0 }
            .map(\.1)
    }

    var isTiling: Bool {
        switch self {
        case .tileLeft, .tileRight, .tileTop, .tileBottom, .maximize, .center: return true
        default: return false
        }
    }

    var isScreenshot: Bool { self == .captureFullScreen || self == .captureArea }

    var modifiers: UInt32 {
        if self == .dictationEscape { return 0 }
        return UInt32(isTiling || self == .dictation ? controlKey | optionKey : cmdKey | shiftKey)
    }

    var label: String {
        switch self {
        case .dictation: return "⌃⌥D (dictation)"
        case .dictationEscape: return "Escape (cancel dictation)"
        case .captureFullScreen: return "⇧⌘3 (full screen)"
        case .captureArea: return "⇧⌘4 (selected area)"
        case .clipboardHistory: return "⇧⌘C (clipboard history)"
        case .tileLeft: return "⌃⌥← (tile left)"
        case .tileRight: return "⌃⌥→ (tile right)"
        case .tileTop: return "⌃⌥↑ (tile top)"
        case .tileBottom: return "⌃⌥↓ (tile bottom)"
        case .maximize: return "⌃⌥Return (maximize)"
        case .center: return "⌃⌥C (center)"
        }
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
    let failure: HotkeyRegistrationFailure
}
