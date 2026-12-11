import Foundation

/// Shared Whisper language list and English display names, used by both Dictation and Meetings.
enum WhisperLanguages {
    struct Choice: Equatable, Sendable {
        let code: String
        let title: String
    }

    /// Curated language codes shown in UI pickers.
    /// Whisper still accepts all supported codes via Automatic detection or saved preferences.
    static let pickerCodes: Set<String> = [
        "de", "el", "en", "es", "fi", "fr", "hu", "ko", "nl", "sv",
    ]

    /// Curated languages shown in UI pickers, sorted by English display name.
    static let choices: [Choice] = {
        let locale = Locale(identifier: "en")
        return WhisperKitTranscriber.supportedLanguageCodes
            .filter { pickerCodes.contains($0) }
            .map { Choice(code: $0, title: displayName(for: $0, in: locale)) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }()

    static func displayName(for code: String, in locale: Locale = Locale(identifier: "en")) -> String {
        // Whisper uses legacy ISO 639-1 spellings for Javanese ("jw") and Tagalog ("tl").
        let localeID = code == "jw" ? "jv" : code
        return locale.localizedString(forLanguageCode: localeID) ?? code
    }

    /// Normalizes a locale's language code to Whisper's spelling (`nb` -> `no`, `jv` -> `jw`, `fil` -> `tl`).
    static func normalizedCode(for locale: Locale) -> String? {
        guard let code = locale.language.languageCode?.identifier.lowercased() else { return nil }
        return legacySpellings[code] ?? code
    }

    private static let legacySpellings = ["nb": "no", "jv": "jw", "fil": "tl"]
}

/// The spoken language for meetings, stored in UserDefaults under `"meetingLocale"`.
/// `"auto"` tells Whisper to detect the language; any other non-empty value is a BCP 47 tag
/// (such as `"en-US"`, `"fi"`, or `"de-DE"`). Nothing saved defaults to US English (`"en-US"`).
enum MeetingLanguage: Equatable, Hashable, Sendable {
    case automatic
    case locale(Locale)

    static let defaultLocale = Locale(identifier: "en-US")
    static let `default`: MeetingLanguage = .locale(defaultLocale)

    var rawValue: String {
        switch self {
        case .automatic: "auto"
        case .locale(let locale): locale.identifier(.bcp47)
        }
    }

    init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self = .default
        } else if trimmed.lowercased() == "auto" {
            self = .automatic
        } else {
            self = .locale(Locale(identifier: trimmed))
        }
    }

    /// The fixed locale, or `nil` for `.automatic`.
    var locale: Locale? {
        switch self {
        case .automatic: nil
        case .locale(let locale): locale
        }
    }

    /// The Whisper language code for this choice, or `nil` for `.automatic` or an unsupported locale.
    var whisperCode: String? {
        switch self {
        case .automatic: nil
        case .locale(let locale): WhisperKitTranscriber.languageCode(for: locale)
        }
    }

    var displayName: String {
        switch self {
        case .automatic:
            return "Automatic"
        case .locale(let locale):
            if let code = WhisperKitTranscriber.languageCode(for: locale) {
                return WhisperLanguages.displayName(for: code)
            }
            let tag = locale.identifier(.bcp47)
            return Locale(identifier: "en").localizedString(forIdentifier: tag) ?? tag
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.rawValue == rhs.rawValue }
    func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }
}
