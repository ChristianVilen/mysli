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
    /// Cancels and discards any cached translation sessions.
    func resetSessions()
}

extension LiveTranslating {
    func resetSessions() {}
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
/// cloud call. Sessions are cached per language pair and cancelled on `resetSessions()`.
struct AppleLiveTranslator: LiveTranslating {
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

        func reset() {
            for session in sessions.values { session.cancel() }
            sessions.removeAll()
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

    func resetSessions() {
        Task { await cache.reset() }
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

    private enum RowOutcome {
        case translated(String)
        case skipped
    }

    private struct RemoteEntry: Equatable {
        let start: TimeInterval
        let end: TimeInterval
        let sourceLanguageName: String
        let originalText: String
        let translatedText: String
    }

    private let translator: any LiveTranslating
    private let remoteWorker: LiveRemoteWhisperWorker?
    private(set) var targetLanguage: Locale.Language?
    private(set) var supportedLanguages: [Locale.Language] = []
    private(set) var status: LiveTranslationStatus

    /// Every settled remote row is recorded once (translated or skipped) so timer ticks never
    /// re-run language detection or retry failed/unchanged rows.
    private var outcomes: [RowKey: RowOutcome] = [:]
    private var translatedCount = 0
    private var remoteEntries: [RemoteEntry] = []
    private var remoteTasks: [UUID: Task<Void, Never>] = [:]
    private var tasks: [RowKey: Task<Void, Never>] = [:]
    private var pairAvailability: [LanguagePair: LiveTranslationAvailability] = [:]
    private var languagesTask: Task<Void, Never>?
    private var generation = 0

    var onChange: (() -> Void)?

    init(translator: any LiveTranslating, targetLanguage: Locale.Language? = nil,
         remoteWorker: LiveRemoteWhisperWorker? = nil) {
        self.translator = translator
        self.remoteWorker = remoteWorker
        self.targetLanguage = targetLanguage
        self.status = targetLanguage == nil ? .off : .ready
        remoteWorker?.onUtterance = { [weak self] utterance in
            self?.handleRemoteUtterance(utterance)
        }
    }

    isolated deinit {
        remoteWorker?.stop()
        languagesTask?.cancel()
        for task in tasks.values { task.cancel() }
        for task in remoteTasks.values { task.cancel() }
    }

    func loadSupportedLanguagesIfNeeded() {
        guard languagesTask == nil else { return }
        languagesTask = Task { [weak self, translator] in
            let found = await translator.supportedLanguages()
            guard !Task.isCancelled, let self else { return }
            supportedLanguages = found
            onChange?()
        }
    }

    func setTargetLanguage(_ target: Locale.Language?) {
        guard target?.minimalIdentifier != targetLanguage?.minimalIdentifier else { return }
        targetLanguage = target
        reset()
        onChange?()
    }

    /// Reconciles live translation with the current panel state and decorates visible rows.
    /// Never calls `onChange` synchronously so callers drawing from `reload()` do not re-enter.
    func apply(preview: LivePreview?, fallbackSource: Locale.Language?,
               remoteAudioURL: URL? = nil, isRecording: Bool) -> LivePreview? {
        guard isRecording else {
            reset()
            return nil
        }
        guard let preview else {
            cancelInFlight()
            return nil
        }
        loadSupportedLanguagesIfNeeded()
        if let target = targetLanguage, let remoteAudioURL, let fallbackSource {
            remoteWorker?.start(audioURL: remoteAudioURL, meetingLanguage: WhisperLanguages.normalizedCode(for: fallbackSource),
                                targetIsEnglish: WhisperLanguages.normalizedCode(for: target) == "en")
        } else {
            remoteWorker?.stop()
        }
        enqueueTranslations(for: preview.rows, fallbackSource: fallbackSource)
        let rows = decorated(preview.rows)
        let effectiveStatus: LiveTranscript.Status = (!remoteEntries.isEmpty && preview.status != .live) ? .live : preview.status
        return LivePreview(status: effectiveStatus, rows: rows, behind: preview.behind)
    }

    /// Cancels in-flight translation tasks without discarding cached translations for the active meeting.
    func cancelInFlight() {
        remoteWorker?.stop()
        if !remoteTasks.isEmpty || !tasks.isEmpty {
            generation += 1
        }
        for task in remoteTasks.values { task.cancel() }
        remoteTasks.removeAll()
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
    }

    /// Clears all in-memory translations and cancels tasks and sessions. Called at Stop or new meeting.
    func reset() {
        remoteWorker?.reset()
        let hadWork = !tasks.isEmpty || !outcomes.isEmpty || !pairAvailability.isEmpty || !remoteEntries.isEmpty || !remoteTasks.isEmpty
        if hadWork {
            generation += 1
            for task in tasks.values { task.cancel() }
            tasks.removeAll()
            for task in remoteTasks.values { task.cancel() }
            remoteTasks.removeAll()
            outcomes.removeAll()
            remoteEntries.removeAll()
            translatedCount = 0
            pairAvailability.removeAll()
            translator.resetSessions()
        }
        status = targetLanguage == nil ? .off : .ready
    }

    private func enqueueTranslations(for rows: [LiveRow], fallbackSource: Locale.Language?) {
        guard let target = targetLanguage else {
            cancelInFlight()
            return
        }
        let targetCode = WhisperLanguages.normalizedCode(for: target)
        for row in rows {
            guard case .speech(let speaker, let text, let isFinal) = row.content,
                  isFinal, speaker.track == .system else { continue }
            let key = RowKey(at: row.at, text: text)
            guard outcomes[key] == nil, tasks[key] == nil else { continue }

            guard let source = row.languageCode.map(Locale.Language.init(identifier:))
                    ?? translator.detectLanguage(of: text) ?? fallbackSource else {
                outcomes[key] = .skipped
                continue
            }
            guard WhisperLanguages.normalizedCode(for: source) != targetCode else {
                outcomes[key] = .skipped
                continue
            }

            let pair = LanguagePair(source: source.minimalIdentifier, target: target.minimalIdentifier)
            if let cached = pairAvailability[pair], cached != .installed {
                outcomes[key] = .skipped
                status = Self.unavailableStatus(cached, source: source)
                continue
            }

            let runGeneration = generation
            tasks[key] = Task { [weak self, translator] in
                guard let self else { return }
                await self.translateRow(key: key, text: text, source: source, target: target,
                                        pair: pair, generation: runGeneration, using: translator)
            }
        }
    }

    func decorated(_ rows: [LiveRow]) -> [LiveRow] {
        guard let target = targetLanguage else { return rows }
        var result: [LiveRow]
        if translatedCount > 0 {
            result = rows.map { row in
                guard case .speech(let speaker, let text, let isFinal) = row.content,
                      isFinal, speaker.track == .system,
                      case .translated(let translated) = outcomes[RowKey(at: row.at, text: text)] else { return row }
                return LiveRow(at: row.at, content: row.content, translation: translated, languageCode: row.languageCode)
            }
        } else {
            result = rows
        }
        guard !remoteEntries.isEmpty else { return result }
        let targetCode = WhisperLanguages.normalizedCode(for: target)
        func shouldReplace(_ row: LiveRow, with entry: RemoteEntry) -> Bool {
            guard case .speech(let speaker, _, _) = row.content, speaker.track == .system else { return false }
            if let code = row.languageCode.map({ WhisperLanguages.normalizedCode(for: Locale.Language(identifier: $0)) }),
               code == targetCode {
                return false
            }
            if entry.end > entry.start {
                return row.at >= entry.start && row.at < entry.end
            }
            return row.at == entry.start
        }
        // Preserve validated Teams speaker attribution from the replaced system rows when unanimous.
        let speakers: [Speaker] = remoteEntries.map { entry in
            let teamsNames = Set(result.compactMap { row -> TeamsSpeakerName? in
                guard shouldReplace(row, with: entry),
                      case .speech(.teams(let name), _, _) = row.content else { return nil }
                return name
            })
            if teamsNames.count == 1, let name = teamsNames.first {
                return .teams(name)
            }
            return MeetingTrack.system.speaker
        }
        // Replace only overlapping Apple remote rows inside the foreign utterance window.
        result.removeAll { row in
            remoteEntries.contains { shouldReplace(row, with: $0) }
        }
        for (entry, speaker) in zip(remoteEntries, speakers) {
            result.append(LiveRow(at: entry.start,
                                  content: .speech(speaker, text: entry.originalText, isFinal: true),
                                  translation: "\(entry.sourceLanguageName) → \(entry.translatedText)"))
        }
        return result.sorted { $0.at < $1.at }
    }

    private enum AppleTranslateResult {
        case translated(String)
        case unchanged
        case unavailable(LiveTranslationAvailability)
        case failed
        case cancelled
    }

    private func handleRemoteUtterance(_ utterance: LiveRemoteUtterance) {
        guard let target = targetLanguage else { return }
        let targetCode = WhisperLanguages.normalizedCode(for: target)
        let sourceCode = utterance.languageCode.lowercased()
        guard sourceCode != targetCode else { return }
        // Whisper can be sure of a wrong language, such as Finnish for accented English. Its text then
        // stays in the spoken language, so the Apple rows stay.
        let writtenCode = translator.detectLanguage(of: utterance.text).map { WhisperLanguages.normalizedCode(for: $0) }
        guard writtenCode == sourceCode else {
            let detected = writtenCode ?? "none"
            Log.meeting.info("Live translation kept meeting rows: whisper=\(sourceCode, privacy: .public), written=\(detected, privacy: .public)")
            return
        }

        let source = Locale.Language(identifier: sourceCode)
        let sourceName = Self.displayName(for: source)
        let pair = LanguagePair(source: source.minimalIdentifier, target: target.minimalIdentifier)
        let runGeneration = generation
        let taskID = UUID()

        remoteTasks[taskID] = Task { [weak self, translator] in
            guard let self else { return }
            defer {
                if self.generation == runGeneration { self.remoteTasks.removeValue(forKey: taskID) }
            }
            func entry(_ translated: String) -> RemoteEntry {
                RemoteEntry(start: utterance.start, end: utterance.end, sourceLanguageName: sourceName,
                            originalText: utterance.text, translatedText: translated)
            }
            let unavailable: LiveTranslationStatus
            switch await self.translateWithApple(text: utterance.text, source: source, target: target,
                                                 pair: pair, generation: runGeneration, using: translator) {
            case .cancelled, .unchanged:
                return
            case .translated(let translated):
                self.appendRemoteEntry(entry(translated))
                return
            case .unavailable(let availability):
                unavailable = Self.unavailableStatus(availability, source: source)
            case .failed:
                unavailable = .failed
            }
            // Lazily run Whisper's direct English fallback only when Apple's translation cannot help.
            if targetCode == "en", let translateToEnglish = utterance.translateToEnglishFallback {
                let fallback = await translateToEnglish()
                guard !Task.isCancelled, self.generation == runGeneration else { return }
                if let fallback {
                    Log.meeting.info("Live translation used Whisper English fallback for \(sourceCode, privacy: .public)")
                    self.appendRemoteEntry(entry(fallback))
                    return
                }
            }
            self.updateStatus(unavailable)
        }
    }

    private static func normalizedUtterance(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func appendRemoteEntry(_ entry: RemoteEntry) {
        let newNormalized = Self.normalizedUtterance(entry.originalText)
        var replaced = false
        for (index, existing) in remoteEntries.enumerated() where existing.start < entry.end && entry.start < existing.end {
            let existingNormalized = Self.normalizedUtterance(existing.originalText)
            if existingNormalized == newNormalized || (!newNormalized.isEmpty && existingNormalized.contains(newNormalized)) {
                if status != .ready { status = .ready }
                return
            }
            if !existingNormalized.isEmpty && newNormalized.contains(existingNormalized) {
                remoteEntries[index] = entry
                replaced = true
                break
            }
        }
        if !replaced {
            remoteEntries.append(entry)
        }
        remoteEntries.sort { $0.start < $1.start }
        if status != .ready { status = .ready }
        onChange?()
    }

    private func translateRow(key: RowKey, text: String, source: Locale.Language, target: Locale.Language,
                              pair: LanguagePair, generation runGeneration: Int,
                              using translator: any LiveTranslating) async {
        defer {
            if generation == runGeneration { tasks.removeValue(forKey: key) }
        }
        switch await translateWithApple(text: text, source: source, target: target,
                                        pair: pair, generation: runGeneration, using: translator) {
        case .cancelled:
            return
        case .translated(let translated):
            outcomes[key] = .translated(translated)
            translatedCount += 1
            if status != .ready { status = .ready }
            onChange?()
        case .unchanged:
            outcomes[key] = .skipped
        case .unavailable(let availability):
            outcomes[key] = .skipped
            updateStatus(Self.unavailableStatus(availability, source: source))
        case .failed:
            outcomes[key] = .skipped
            updateStatus(.failed)
        }
    }

    private func translateWithApple(text: String, source: Locale.Language, target: Locale.Language,
                                    pair: LanguagePair, generation runGeneration: Int,
                                    using translator: any LiveTranslating) async -> AppleTranslateResult {
        let availability: LiveTranslationAvailability
        if let cached = pairAvailability[pair] {
            availability = cached
        } else {
            availability = await translator.availability(from: source, to: target)
            guard !Task.isCancelled, generation == runGeneration else { return .cancelled }
            pairAvailability[pair] = availability
        }

        guard availability == .installed else {
            Log.meeting.notice("Live translation unavailable for \(pair.source, privacy: .public) -> \(pair.target, privacy: .public): \(Self.availabilityLabel(availability), privacy: .public).")
            return .unavailable(availability)
        }

        do {
            let translated = try await translator.translate(text, from: source, to: target)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Task.isCancelled, generation == runGeneration else { return .cancelled }
            if !translated.isEmpty, translated.caseInsensitiveCompare(text) != .orderedSame {
                return .translated(translated)
            }
            return .unchanged
        } catch LiveTranslationError.notInstalled {
            guard !Task.isCancelled, generation == runGeneration else { return .cancelled }
            pairAvailability[pair] = .needsDownload
            Log.meeting.notice("Live translation pack not installed for \(pair.source, privacy: .public) -> \(pair.target, privacy: .public).")
            return .unavailable(.needsDownload)
        } catch {
            guard !Task.isCancelled, generation == runGeneration else { return .cancelled }
            Log.meeting.notice("Live translation failed for \(pair.source, privacy: .public) -> \(pair.target, privacy: .public) (\(ErrorTag(error))): \(error.localizedDescription)")
            return .failed
        }
    }

    private func updateStatus(_ next: LiveTranslationStatus) {
        guard status != next else { return }
        status = next
        onChange?()
    }

    private static func unavailableStatus(_ availability: LiveTranslationAvailability, source: Locale.Language) -> LiveTranslationStatus {
        let name = displayName(for: source)
        return availability == .needsDownload ? .missingPack(language: name) : .unsupported(language: name)
    }

    static func displayName(for language: Locale.Language) -> String {
        let id = language.minimalIdentifier
        return Locale(identifier: "en").localizedString(forIdentifier: id) ?? id
    }

    private static func availabilityLabel(_ availability: LiveTranslationAvailability) -> String {
        switch availability {
        case .installed: "installed"
        case .needsDownload: "not installed"
        case .unsupported: "unsupported"
        }
    }
}
