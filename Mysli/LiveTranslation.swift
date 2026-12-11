import Foundation
import NaturalLanguage
import Translation

enum LiveTranslationAvailability: Equatable, Sendable {
    case installed
    case needsDownload
    case unsupported
}

enum LiveTranslationError: Error, Equatable {
    case notInstalled
}

enum LiveTranslationStatus: Equatable, Sendable {
    case off
    case ready
    case missingPack(language: String)
    case unsupported(language: String)
    case failed
}

protocol LiveTranslating: Sendable {
    /// Languages supported by on-device translation on this Mac.
    func supportedLanguages() async -> [Locale.Language]
    /// Identifies the dominant language of `text` on-device, or nil when uncertain.
    func detectLanguage(of text: String) -> Locale.Language?
    /// Checks whether the on-device language pair is already installed. Never downloads a pack.
    func availability(from source: Locale.Language, to target: Locale.Language) async -> LiveTranslationAvailability
    /// Translates `text` on-device using an already-installed language pack.
    func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> String
}

/// For previews, the isolated UI-test app, and tests. Never touches Apple's Translation framework.
struct FixedLiveTranslator: LiveTranslating {
    static let sample = FixedLiveTranslator(languages: ["en", "ko", "ja", "de", "fr", "es"].map(Locale.Language.init(identifier:)))

    var languages: [Locale.Language] = []

    func supportedLanguages() async -> [Locale.Language] { languages }
    func detectLanguage(of text: String) -> Locale.Language? { nil }
    func availability(from source: Locale.Language, to target: Locale.Language) async -> LiveTranslationAvailability { .unsupported }
    func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> String {
        throw LiveTranslationError.notInstalled
    }
}

/// On-device translation backed by Apple's `Translation` and `NaturalLanguage` frameworks.
/// Uses `TranslationSession(installedSource:target:)` so recording never triggers a download or
/// cloud call. Sessions are cached per language pair and discarded when cancelled.
final class AppleLiveTranslator: LiveTranslating, @unchecked Sendable {
    private actor SessionCache {
        private var sessions: [String: TranslationSession] = [:]

        func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> String {
            let key = "\(source.minimalIdentifier)->\(target.minimalIdentifier)"
            let session = sessions[key] ?? {
                let created = TranslationSession(installedSource: source, target: target)
                sessions[key] = created
                return created
            }()
            do {
                let response = try await session.translate(text)
                return response.targetText
            } catch TranslationError.notInstalled {
                sessions.removeValue(forKey: key)
                throw LiveTranslationError.notInstalled
            }
        }
    }

    private let cache = SessionCache()

    @concurrent
    func supportedLanguages() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    func detectLanguage(of text: String) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage, language != .undetermined else { return nil }
        return Locale.Language(identifier: language.rawValue)
    }

    @concurrent
    func availability(from source: Locale.Language, to target: Locale.Language) async -> LiveTranslationAvailability {
        switch await LanguageAvailability().status(from: source, to: target) {
        case .installed: .installed
        case .supported: .needsDownload
        case .unsupported: .unsupported
        @unknown default: .unsupported
        }
    }

    @concurrent
    func translate(_ text: String, from source: Locale.Language, to target: Locale.Language) async throws -> String {
        try await cache.translate(text, from: source, to: target)
    }
}

/// Translates final remote speech rows in memory while the live transcript drawer is open.
/// Never writes to disk and never triggers language pack downloads.
@MainActor
final class LiveTranslationController {
    private struct RowKey: Hashable {
        let at: TimeInterval
        let text: String
    }

    private struct LanguagePair: Hashable {
        let source: String
        let target: String
    }

    private let translator: any LiveTranslating
    private(set) var targetLanguage: Locale.Language?
    private(set) var status: LiveTranslationStatus

    private var translations: [RowKey: String] = [:]
    private var inFlight: Set<RowKey> = []
    private var tasks: [RowKey: Task<Void, Never>] = [:]
    private var pairAvailability: [LanguagePair: LiveTranslationAvailability] = [:]
    private var generation = 0

    var onChange: (() -> Void)?

    init(translator: any LiveTranslating, targetLanguage: Locale.Language? = nil) {
        self.translator = translator
        self.targetLanguage = targetLanguage
        self.status = targetLanguage == nil ? .off : .ready
    }

    isolated deinit {
        for task in tasks.values { task.cancel() }
    }

    func setTargetLanguage(_ target: Locale.Language?) {
        guard target?.minimalIdentifier != targetLanguage?.minimalIdentifier else { return }
        targetLanguage = target
        reset()
        onChange?()
    }

    /// Cancels in-flight translation tasks without discarding cached translations for the active meeting.
    func cancelInFlight() {
        guard !tasks.isEmpty else { return }
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        inFlight.removeAll()
    }

    /// Clears all in-memory translations and cancels tasks. Called at Stop or when a new meeting begins.
    func reset() {
        generation += 1
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        inFlight.removeAll()
        translations.removeAll()
        pairAvailability.removeAll()
        status = targetLanguage == nil ? .off : .ready
    }

    /// Queues on-device translation for any untranslated final remote rows when active.
    func update(rows: [LiveRow], fallbackSource: Locale.Language?, isActive: Bool) {
        guard isActive, let target = targetLanguage else {
            cancelInFlight()
            return
        }
        let targetCode = Self.baseLanguageCode(target)
        for row in rows {
            guard case .speech(let speaker, let text, let isFinal) = row.content,
                  isFinal, speaker.track == .system else { continue }
            let key = RowKey(at: row.at, text: text)
            guard translations[key] == nil, !inFlight.contains(key) else { continue }

            let detected = translator.detectLanguage(of: text) ?? fallbackSource
            guard let source = detected else { continue }
            let sourceCode = Self.baseLanguageCode(source)
            guard sourceCode != targetCode else { continue }

            let pair = LanguagePair(source: source.minimalIdentifier, target: target.minimalIdentifier)
            if let cached = pairAvailability[pair], cached != .installed {
                updateUnavailableStatus(cached, source: source)
                continue
            }

            inFlight.insert(key)
            let runGeneration = generation
            tasks[key] = Task { [weak self, translator] in
                guard let self else { return }
                await self.translateRow(key: key, text: text, source: source, target: target,
                                        pair: pair, generation: runGeneration, using: translator)
            }
        }
    }

    func decorated(_ rows: [LiveRow]) -> [LiveRow] {
        guard targetLanguage != nil, !translations.isEmpty else { return rows }
        return rows.map { row in
            guard case .speech(let speaker, let text, let isFinal) = row.content,
                  isFinal, speaker.track == .system,
                  let translated = translations[RowKey(at: row.at, text: text)] else { return row }
            return LiveRow(at: row.at, content: row.content, translation: translated)
        }
    }

    private func translateRow(key: RowKey, text: String, source: Locale.Language, target: Locale.Language,
                              pair: LanguagePair, generation runGeneration: Int,
                              using translator: any LiveTranslating) async {
        defer {
            if generation == runGeneration {
                inFlight.remove(key)
                tasks.removeValue(forKey: key)
            }
        }

        let availability: LiveTranslationAvailability
        if let cached = pairAvailability[pair] {
            availability = cached
        } else {
            availability = await translator.availability(from: source, to: target)
            guard !Task.isCancelled, generation == runGeneration else { return }
            pairAvailability[pair] = availability
        }

        guard availability == .installed else {
            Log.meeting.notice("Live translation unavailable for \(pair.source, privacy: .public) -> \(pair.target, privacy: .public): \(Self.availabilityLabel(availability), privacy: .public).")
            updateUnavailableStatus(availability, source: source)
            return
        }

        do {
            let translated = try await translator.translate(text, from: source, to: target)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Task.isCancelled, generation == runGeneration else { return }
            if !translated.isEmpty, translated.caseInsensitiveCompare(text) != .orderedSame {
                translations[key] = translated
                if status != .ready { status = .ready }
                onChange?()
            }
        } catch LiveTranslationError.notInstalled {
            guard !Task.isCancelled, generation == runGeneration else { return }
            pairAvailability[pair] = .needsDownload
            Log.meeting.notice("Live translation pack not installed for \(pair.source, privacy: .public) -> \(pair.target, privacy: .public).")
            updateUnavailableStatus(.needsDownload, source: source)
        } catch {
            guard !Task.isCancelled, generation == runGeneration else { return }
            Log.meeting.notice("Live translation failed for \(pair.source, privacy: .public) -> \(pair.target, privacy: .public) (code \((error as NSError).code)): \(error.localizedDescription)")
            if status != .failed {
                status = .failed
                onChange?()
            }
        }
    }

    private func updateUnavailableStatus(_ availability: LiveTranslationAvailability, source: Locale.Language) {
        let name = Self.displayName(for: source)
        let next: LiveTranslationStatus = availability == .needsDownload ? .missingPack(language: name) : .unsupported(language: name)
        guard status != next else { return }
        status = next
        onChange?()
    }

    static func displayName(for language: Locale.Language) -> String {
        let id = language.minimalIdentifier
        return Locale(identifier: "en").localizedString(forIdentifier: id) ?? id
    }

    private static func baseLanguageCode(_ language: Locale.Language) -> String {
        language.languageCode?.identifier.lowercased() ?? language.minimalIdentifier.lowercased()
    }

    private static func availabilityLabel(_ availability: LiveTranslationAvailability) -> String {
        switch availability {
        case .installed: "installed"
        case .needsDownload: "not installed"
        case .unsupported: "unsupported"
        }
    }
}
