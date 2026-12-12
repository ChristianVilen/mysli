import AVFAudio
import Speech

protocol Transcribing {
    var name: String { get }
    /// The model that Mysli downloads and can remove. Nil when macOS owns the model.
    var modelFiles: ModelInstall? { get }
    func needsDownload(for language: MeetingLanguage) async throws -> Bool
    /// `onStart` runs right before the download starts. With a download lock, it runs only once
    /// this Mysli holds the lock and the model is still missing, or when it starts to wait for the
    /// download that this Mysli already runs.
    func download(for language: MeetingLanguage, onStart: @MainActor () -> Void) async throws
    func load(for language: MeetingLanguage) async throws -> any TranscriptionSession
}

extension Transcribing {
    var modelFiles: ModelInstall? { nil }
}

protocol TranscriptionSession {
    /// Call once, with every track of the meeting, before `transcribe`. A session of Automatic hears
    /// the tracks and returns a session fixed to the one language of the meeting, with its Whisper
    /// code. A session of a fixed language returns itself and nil.
    func fixingLanguage(from tracks: [URL]) async throws -> (session: any TranscriptionSession, automatic: String?)
    /// A session uses `early` for the start of the track only when it made it and it fits the file.
    func transcribe(_ audio: URL, after early: EarlyTranscript?) async throws -> TrackTranscript
}

extension TranscriptionSession {
    func fixingLanguage(from tracks: [URL]) async throws -> (session: any TranscriptionSession, automatic: String?) {
        (self, nil)
    }
}

struct SampleTranscription: Equatable, Sendable {
    let text: String
    /// Whisper language code (such as `"en"` or `"fi"`), either requested or auto-detected.
    let languageCode: String?
}

protocol SampleTranscriptionSession {
    /// `languageCode` is a Whisper language code (such as `"en"` or `"fi"`). With `nil`, the language
    /// comes from the first window: the detected one when Whisper is sure of it, otherwise English.
    func transcribe(samples: [Float], languageCode: String?, priority: Bool) async throws -> SampleTranscription
    /// Translates `samples` directly to English on-device when supported by the backend.
    func translateToEnglish(samples: [Float]) async throws -> SampleTranscription
    /// The spoken language of `samples` with its log probability, or `nil` when the backend cannot tell.
    func detectLanguage(samples: [Float], priority: Bool) async throws -> LanguageDetection?
}

extension SampleTranscriptionSession {
    func detectLanguage(samples: [Float], priority: Bool) async throws -> LanguageDetection? { nil }

    func transcribe(samples: [Float], languageCode: String?) async throws -> SampleTranscription {
        try await transcribe(samples: samples, languageCode: languageCode, priority: true)
    }

    func translateToEnglish(samples: [Float]) async throws -> SampleTranscription {
        SampleTranscription(text: "", languageCode: nil)
    }
}

/// No download: a recording never downloads a model.
protocol EarlyTranscribing {
    func needsDownload(for language: MeetingLanguage) async throws -> Bool
    func loadEarly(for language: MeetingLanguage) async throws -> any EarlyTranscriptionSession
}

protocol EarlyTranscriptionSession {
    /// Call once, with every track of the meeting, before `extend`. A session of Automatic hears the
    /// tracks and returns a session fixed to the one language of the meeting. A session of a fixed
    /// language returns itself.
    func fixingLanguage(from tracks: [URL]) async throws -> any EarlyTranscriptionSession
    /// `early` and every part of the track after it that more audio cannot change, made by this
    /// session. An `early` that another session made counts as none.
    func extend(_ early: EarlyTranscript?, of audio: URL) async throws -> EarlyTranscript
}

struct TranscriberFailure: Equatable, CustomStringConvertible {
    enum Stage: Equatable {
        case unavailable
        case download
        case load
    }
    let transcriber: String
    let stage: Stage
    let message: String

    var description: String {
        switch stage {
        case .unavailable: return "\(transcriber) cannot be used: \(message)"
        case .download: return "\(transcriber) could not download its model: \(message)"
        case .load: return "\(transcriber) could not load its model: \(message)"
        }
    }
}

/// Needs no speech-recognition permission and no
/// `NSSpeechRecognitionUsageDescription` (measured).
struct SpeechTranscriberAdapter: Transcribing {
    var name: String { "Apple speech recognition" }

    /// Matches `locale` to an Apple `SpeechTranscriber` locale:
    /// 1. An exact BCP 47 match in `supported` (e.g. `en-GB` -> `en-GB`).
    /// 2. When `locale` has no region (e.g. `en`, `de`, `no`, `tl`), a `supported` locale with the
    ///    same language, preferring one in `installed`, then `preferred`, then `en-US` for English,
    ///    then the first sorted by BCP 47 tag.
    static func resolvedLocale(for locale: Locale, supported: [Locale], installed: [Locale] = [],
                               preferred: Locale = .current) -> Locale? {
        let wanted = locale.identifier(.bcp47)
        if let exact = supported.first(where: { $0.identifier(.bcp47) == wanted }) {
            return exact
        }
        guard locale.region == nil, let wantedCode = WhisperLanguages.normalizedCode(for: locale) else {
            return nil
        }
        let matches = supported
            .filter { WhisperLanguages.normalizedCode(for: $0) == wantedCode }
            .sorted { $0.identifier(.bcp47) < $1.identifier(.bcp47) }
        guard !matches.isEmpty else { return nil }
        let installedTags = Set(installed.map { $0.identifier(.bcp47) })
        let preferredTag = preferred.identifier(.bcp47)
        func pick(from candidates: [Locale]) -> Locale? {
            candidates.first(where: { $0.identifier(.bcp47) == preferredTag })
                ?? (wantedCode == "en" ? candidates.first(where: { $0.identifier(.bcp47) == "en-US" }) : nil)
                ?? candidates.first
        }
        let installedMatches = matches.filter { installedTags.contains($0.identifier(.bcp47)) }
        return pick(from: installedMatches) ?? pick(from: matches)
    }

    @concurrent
    func resolveAppleLocale(for language: MeetingLanguage) async throws -> (locale: Locale, installed: Bool) {
        guard case .locale(let locale) = language else {
            throw MeetingStepError("Apple speech recognition does not support automatic language detection.")
        }
        guard SpeechTranscriber.isAvailable else {
            throw MeetingStepError("On-device speech recognition is not available on this Mac.")
        }
        async let supportedLocales = SpeechTranscriber.supportedLocales
        async let installedLocales = SpeechTranscriber.installedLocales
        let (supported, installed) = await (supportedLocales, installedLocales)
        guard let resolved = Self.resolvedLocale(for: locale, supported: supported, installed: installed) else {
            let wanted = locale.identifier(.bcp47)
            let tags = supported.map { $0.identifier(.bcp47) }.sorted().joined(separator: ", ")
            throw MeetingStepError("Speech recognition does not support \(wanted) on this Mac. Supported: \(tags).")
        }
        // Not `AssetInventory.status(forModules:)`: it gave `supported`, not `installed`, for an
        // installed en-US model.
        let isInstalled = installed.contains { $0.identifier(.bcp47) == resolved.identifier(.bcp47) }
        return (resolved, isInstalled)
    }

    @concurrent
    func needsDownload(for language: MeetingLanguage) async throws -> Bool {
        let (_, installed) = try await resolveAppleLocale(for: language)
        return !installed
    }

    @concurrent
    func download(for language: MeetingLanguage, onStart: @MainActor () -> Void) async throws {
        let (locale, _) = try await resolveAppleLocale(for: language)
        await onStart()
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    @concurrent
    func load(for language: MeetingLanguage) async throws -> any TranscriptionSession {
        let (locale, _) = try await resolveAppleLocale(for: language)
        return Session(locale: locale)
    }

    private struct Session: TranscriptionSession {
        let locale: Locale

        @concurrent
        func transcribe(_ audio: URL, after _: EarlyTranscript?) async throws -> TrackTranscript {
            let file = try AVAudioFile(forReading: audio)
            guard file.length > 0 else { return TrackTranscript(segments: [], duration: 0) }
            let duration = Double(file.length) / file.processingFormat.sampleRate

            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            let collector = Task { () -> [TranscriptSegment] in
                var segments: [TranscriptSegment] = []
                for try await result in transcriber.results {
                    segments.append(TranscriptSegment(start: result.range.start.seconds,
                                                      end: result.range.end.seconds,
                                                      text: String(result.text.characters)))
                }
                return segments
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            do {
                if let last = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
            } catch {
                collector.cancel()
                throw error
            }
            return TrackTranscript(segments: try await collector.value, duration: duration)
        }
    }
}
