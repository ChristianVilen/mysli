import Foundation

extension Duration {
    /// A time in full words, such as "5 minutes" or "7.5 seconds", for Settings, setup, and the menu.
    /// The number follows the locale of the user.
    func inWords(locale: Locale = .current) -> String {
        formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide,
                         fractionalPart: .init(lengthLimits: 0...1)).locale(locale))
    }
}
