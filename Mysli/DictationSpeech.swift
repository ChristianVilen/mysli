import Foundation

@MainActor
final class DictationSpeech: DictationSpeechPreparing {
    private let load: (_ downloading: @escaping @MainActor (Bool) -> Void) async throws -> any SampleTranscriptionSession
    private let language: @MainActor () -> DictationLanguage

    init(transcriber: WhisperKitTranscriber, language: @escaping @MainActor () -> DictationLanguage) {
        self.language = language
        load = { downloading in
            let language = MeetingLanguage.default
            if try await transcriber.needsDownload(for: language) {
                try await transcriber.download(for: language, onStart: { downloading(true) })
                downloading(false)
            }
            return try await transcriber.loadSamples(for: language)
        }
    }

    init(language: @escaping @MainActor () -> DictationLanguage = { .automatic },
         load: @escaping () async throws -> any SampleTranscriptionSession) {
        self.language = language
        self.load = { _ in try await load() }
    }

    func prepare(downloading: @escaping @MainActor (Bool) -> Void) async throws -> any DictationSpeechSession {
        let session = try await load(downloading)
        try Task.checkCancellation()
        return Session(session, language: language)
    }

    private final class Session: DictationSpeechSession {
        private var retained: (any SampleTranscriptionSession)?
        private let language: @MainActor () -> DictationLanguage
        init(_ session: any SampleTranscriptionSession, language: @escaping @MainActor () -> DictationLanguage) {
            retained = session
            self.language = language
        }

        func transcribe(_ audio: DictationAudio) async throws -> DictationSpeechResult {
            guard let session = retained else { throw CancellationError() }
            try Task.checkCancellation()
            guard !audio.samples.isEmpty, audio.evidence.voicedSeconds >= 0.12, audio.evidence.peak >= 0.01 else {
                Log.dictation.notice("No speech: \(audio.seconds) s of audio, voiced \(audio.evidence.voicedSeconds) s, peak \(audio.evidence.peak)")
                return .noSpeech
            }
            let selected = language()
            let transcription = try await session.transcribe(samples: audio.samples, languageCode: selected.whisperCode)
            try Task.checkCancellation()
            guard transcription.text.rangeOfCharacter(from: .alphanumerics) != nil else {
                Log.dictation.notice("No speech: Whisper found no words in \(audio.seconds) s of audio")
                return .noSpeech
            }
            let detected = selected.whisperCode ?? transcription.languageCode
            Log.dictation.info("Transcribed dictation: \(audio.seconds, privacy: .public) s, selected=\(selected.rawValue, privacy: .public), detected=\(detected ?? "unknown", privacy: .public)")
            return .text(transcription.text, languageCode: detected)
        }

        func release() { retained = nil }
    }
}
