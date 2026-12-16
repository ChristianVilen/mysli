import Foundation

/// Default skin-tone modifier preference for skin-tone-capable emoji in the Launcher picker.
enum LauncherEmojiSkinTone: String, CaseIterable, Codable, Sendable, Equatable {
    case `default`
    case light
    case mediumLight
    case medium
    case mediumDark
    case dark

    var title: String {
        switch self {
        case .default: "Default"
        case .light: "Light"
        case .mediumLight: "Medium-Light"
        case .medium: "Medium"
        case .mediumDark: "Medium-Dark"
        case .dark: "Dark"
        }
    }

    var previewGlyph: String {
        switch self {
        case .default: "🖐"
        case .light: "🖐🏻"
        case .mediumLight: "🖐🏼"
        case .medium: "🖐🏽"
        case .mediumDark: "🖐🏾"
        case .dark: "🖐🏿"
        }
    }

    /// Zero-based index into a 5-element Fitzpatrick skin-tone variant array, or `nil` for default yellow.
    var variantIndex: Int? {
        switch self {
        case .default: nil
        case .light: 0
        case .mediumLight: 1
        case .medium: 2
        case .mediumDark: 3
        case .dark: 4
        }
    }
}
