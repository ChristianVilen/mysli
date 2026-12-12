import Foundation

/// Language detection result from Whisper for one audio chunk.
struct LanguageDetection: Equatable, Sendable {
    /// `RealLanguageDetectionProbeTests` measures this limit on real recordings.
    static let confidentProbability: Float = 0.85

    /// Top Whisper language code reported by the model (e.g. `"en"`, `"fi"`).
    let topLanguage: String
    /// Map of Whisper language code to log probability (`<= 0`).
    let logProbabilities: [String: Float]

    /// The probability of `topLanguage`, or nil when `logProbabilities` does not have it.
    var topProbability: Float? {
        logProbabilities[topLanguage].map { exp($0) }
    }

    /// The base code of `topLanguage` when its probability is at least `confidentProbability`, otherwise nil.
    var confidentLanguage: String? {
        guard let probability = topProbability, probability >= Self.confidentProbability else { return nil }
        let language = Self.baseCode(topLanguage)
        return language.isEmpty ? nil : language
    }

    /// `"pt-BR"` and `"PT_br"` give `"pt"`.
    static func baseCode(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? trimmed
    }
}

/// Chooses one language from many detections. Whisper often detects English without being sure, so
/// another language wins only with confident votes in more than half of what was measured, and one
/// confident aside never beats English.
struct LanguageMajority {
    static let english = "en"

    private let minimumMeasured: Int
    private(set) var measured = 0
    private var confident: [String: Int] = [:]

    init(minimumMeasured: Int) {
        self.minimumMeasured = minimumMeasured
    }

    /// Every detection counts as measured, also a missing or unsure one.
    mutating func add(_ detection: LanguageDetection?) {
        measured += 1
        if let language = detection?.confidentLanguage {
            confident[language, default: 0] += 1
        }
    }

    /// English, unless another language passes now. It goes back to English when that language stops passing.
    var language: String {
        guard measured >= minimumMeasured else { return Self.english }
        return confident.first { $0.key != Self.english && $0.value * 2 > measured }?.key ?? Self.english
    }

    /// The confident votes of each language and the measured count, such as "fi 7, en 3 of 12 measured".
    var summary: String {
        let votes = confident.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        return (votes.isEmpty ? "no confident votes" : votes.joined(separator: ", ")) + " of \(measured) measured"
    }
}

/// The parts of a meeting that Automatic measures to choose its language.
enum LanguageSampleWindows {
    /// One Whisper window: 30 s at 16 kHz.
    static let frames: Int64 = 30 * 16_000
    static let maximumCount = 12
    /// The filter of `RealLanguageDetectionProbeTests`, so that its numbers tell how the choice behaves.
    static let speechPeak: Float = 0.015

    static func hasSpeech(_ samples: [Float]) -> Bool {
        samples.contains { abs($0) >= speechPeak }
    }

    /// All of `items` when there are at most `maximum`, otherwise `maximum` of them, evenly spread from
    /// the first one, in their order.
    static func spread<Item>(_ items: [Item], maximum: Int) -> [Item] {
        guard items.count > maximum else { return items }
        return (0..<maximum).map { items[$0 * items.count / maximum] }
    }
}

/// Decides when Whisper is sure enough that a slice of remote speech is not in the meeting language.
enum ForeignSpeechGate {
    /// The confident language of `detection` when it is not the meeting language, otherwise nil.
    static func foreignLanguage(in detection: LanguageDetection?, meetingLanguage: String) -> String? {
        guard let language = detection?.confidentLanguage,
              language != LanguageDetection.baseCode(meetingLanguage) else { return nil }
        return language
    }
}
