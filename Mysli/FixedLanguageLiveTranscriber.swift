import Foundation

/// The live transcript of a meeting with a fixed language. Apple speech runs when its model for
/// the language is installed. Otherwise Whisper runs with the language pinned, when Whisper knows
/// the language; when it does not, Apple gives its own reason. Each audio stream has one reader,
/// so only the chosen engine starts. Never downloads a model.
struct FixedLanguageLiveTranscriber: LiveTranscribing {
    private let apple: any LiveTranscribing
    private let whisper: (any AutomaticLiveTranscribing)?
    private let appleHasModel: @Sendable (Locale) async -> Bool

    init(apple: any LiveTranscribing = AppleLiveTranscriber(),
         whisper: (any AutomaticLiveTranscribing)?,
         appleHasModel: @escaping @Sendable (Locale) async -> Bool = {
             await FixedLanguageLiveTranscriber.appleModelIsInstalled(for: $0)
         }) {
        self.apple = apple
        self.whisper = whisper
        self.appleHasModel = appleHasModel
    }

    /// A failed lookup counts as no model: Apple throws for a language it does not support at all.
    static func appleModelIsInstalled(for locale: Locale) async -> Bool {
        (try? await SpeechTranscriberAdapter().resolveAppleLocale(for: .locale(locale)))?.installed ?? false
    }

    func updates(locale: Locale, audio: [MeetingTrack: AsyncStream<WrittenAudio>]) -> AsyncStream<LiveUpdate> {
        updates(locale: locale, audio: audio, onEngine: { _ in })
    }

    func updates(locale: Locale, audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 onEngine: @escaping @Sendable (LiveEngine) -> Void) -> AsyncStream<LiveUpdate> {
        let (updates, continuation) = AsyncStream.makeStream(of: LiveUpdate.self)
        let config = self
        let task = Task { await config.run(locale: locale, audio: audio, onEngine: onEngine, into: continuation) }
        continuation.onTermination = { _ in task.cancel() }
        return updates
    }

    @concurrent
    private func run(locale: Locale, audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                     onEngine: @escaping @Sendable (LiveEngine) -> Void,
                     into updates: AsyncStream<LiveUpdate>.Continuation) async {
        defer { updates.finish() }
        let pinnedCode = await whisperCodeToPin(for: locale)
        guard !Task.isCancelled else { return }
        if let whisper, let pinnedCode {
            onEngine(.whisper)
            Log.meeting.notice("Live transcript uses Whisper for \(pinnedCode, privacy: .public): no Apple speech model is installed.")
            for await update in whisper.updates(audio: audio, languageOverride: { pinnedCode }) {
                updates.yield(update.withoutLanguageCode)
            }
        } else {
            onEngine(.apple)
            for await update in apple.updates(locale: locale, audio: audio) {
                updates.yield(update)
            }
        }
    }

    /// The Whisper language code when Whisper runs in place of Apple, otherwise nil.
    private func whisperCodeToPin(for locale: Locale) async -> String? {
        guard whisper != nil, let code = MeetingLanguage.locale(locale).whisperCode else { return nil }
        return await appleHasModel(locale) ? nil : code
    }
}

private extension LiveUpdate {
    /// The drawer tags each phrase that has a language code. With one fixed language, that tag on
    /// every line is noise.
    var withoutLanguageCode: LiveUpdate {
        guard case .result(let result) = self else { return self }
        let phrases = result.phrases.map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text) }
        return .result(LiveResult(track: result.track, start: result.start, end: result.end, phrases: phrases,
                                  isFinal: result.isFinal, finalizedThrough: result.finalizedThrough))
    }
}
