import Foundation

/// One remote-track utterance recognized on-device with automatic language detection while recording.
struct LiveRemoteUtterance {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    let languageCode: String
    /// Lazily runs Whisper's direct English `.translate` pass only when Apple's on-device translation
    /// pack is unavailable or fails.
    let translateToEnglishFallback: (() async -> String?)?
}

struct LiveRemoteTranscription: Equatable, Sendable {
    let text: String
    let languageCode: String
}

/// Retained on-device recognition session held for the duration of a live-translation run so the
/// Whisper model stays loaded in memory instead of reloading on every rolling chunk.
protocol LiveRemoteSession: AnyObject {
    func transcribe(samples: [Float]) async throws -> LiveRemoteTranscription?
    func transcribeLive(samples: [Float], languageCode: String?) async throws -> SampleTranscription?
    func translateToEnglish(samples: [Float]) async throws -> String?
}

extension LiveRemoteSession {
    func transcribeLive(samples: [Float], languageCode: String?) async throws -> SampleTranscription? {
        guard let result = try await transcribe(samples: samples) else { return nil }
        return SampleTranscription(text: result.text, languageCode: result.languageCode)
    }
}

protocol LiveRemoteRecognizing {
    /// Returns true only when the local speech model is already installed. Never triggers a download.
    func isAvailable() async -> Bool
    /// Loads and returns a retained session for the active live-translation run.
    func loadSession() async throws -> any LiveRemoteSession
}

/// On-device rolling remote recognizer backed by the already-installed Whisper model.
/// Never downloads a model and never writes to disk.
struct WhisperLiveRemoteRecognizer: LiveRemoteRecognizing {
    private final class RetainedSession: LiveRemoteSession {
        private let session: any SampleTranscriptionSession

        init(session: any SampleTranscriptionSession) {
            self.session = session
        }

        @concurrent
        func transcribe(samples: [Float]) async throws -> LiveRemoteTranscription? {
            guard !samples.isEmpty else { return nil }
            let heard = try await session.transcribe(samples: samples, languageCode: nil, priority: false)
            try Task.checkCancellation()
            let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.rangeOfCharacter(from: .alphanumerics) != nil,
                  let rawCode = heard.languageCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !rawCode.isEmpty else {
                return nil
            }
            let code = rawCode.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? rawCode
            return LiveRemoteTranscription(text: text, languageCode: code)
        }

        @concurrent
        func transcribeLive(samples: [Float], languageCode: String?) async throws -> SampleTranscription? {
            guard !samples.isEmpty else { return nil }
            let heard = try await session.transcribe(samples: samples, languageCode: languageCode, priority: false)
            try Task.checkCancellation()
            let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
            let normalizedCode = heard.languageCode?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
                .first
                .map(String.init)
            let code = (normalizedCode?.isEmpty == false) ? normalizedCode : languageCode
            return SampleTranscription(text: text, languageCode: code)
        }

        @concurrent
        func translateToEnglish(samples: [Float]) async throws -> String? {
            guard !samples.isEmpty else { return nil }
            let translated = try await session.translateToEnglish(samples: samples)
            try Task.checkCancellation()
            let candidate = translated.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return candidate.isEmpty ? nil : candidate
        }
    }

    private let transcriber: WhisperKitTranscriber

    init(transcriber: WhisperKitTranscriber) {
        self.transcriber = transcriber
    }

    @concurrent
    func isAvailable() async -> Bool {
        (try? await !transcriber.needsDownload(for: .automatic)) ?? false
    }

    @concurrent
    func loadSession() async throws -> any LiveRemoteSession {
        RetainedSession(session: try await transcriber.loadMeetingSamples(for: .automatic))
    }
}

/// Reads rolling slices of the remote meeting audio track (`them.caf`) while Live Translation is on,
/// running on-device Whisper language detection so non-English speech (such as Korean during an English
/// meeting) is transcribed in its true language instead of English phonetic gibberish.
@MainActor
final class LiveRemoteWhisperWorker {
    static let sampleRate: Int64 = 16_000
    /// Minimum new remote audio before decoding a rolling slice (3 s).
    static let minimumChunkFrames: Int64 = 3 * sampleRate
    /// Maximum frames decoded in one rolling pass (12 s) to keep latency snappy.
    static let maximumChunkFrames: Int64 = 12 * sampleRate
    /// When the user turns Live Translation on mid-meeting, look back 6 s to catch what was just said.
    static let catchUpFrames: Int64 = 6 * sampleRate
    /// Peak amplitude threshold below which a chunk is treated as silence and skipped.
    static let silencePeakThreshold: Float = 0.015

    private let recognizer: any LiveRemoteRecognizing
    private let frameCount: @MainActor (URL) throws -> Int64
    private let readSamples: @Sendable (URL, Range<Int64>) throws -> [Float]
    private let wait: @MainActor () async throws -> Void
    private var task: Task<Void, Never>?
    private var activeURL: URL?
    private var cursorFrame: Int64 = 0
    private var targetIsEnglish = true

    var onUtterance: ((LiveRemoteUtterance) -> Void)?

    init(recognizer: any LiveRemoteRecognizing,
         frameCount: @escaping @MainActor (URL) throws -> Int64 = AudioTrackWriter.frameCount(at:),
         readSamples: @escaping @Sendable (URL, Range<Int64>) throws -> [Float] = AudioTrackWriter.readSamples(from:frames:),
         wait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(3.5)) }) {
        self.recognizer = recognizer
        self.frameCount = frameCount
        self.readSamples = readSamples
        self.wait = wait
    }

    isolated deinit {
        task?.cancel()
    }

    func start(audioURL: URL, targetIsEnglish: Bool) {
        self.targetIsEnglish = targetIsEnglish
        if activeURL == audioURL, task != nil { return }
        stop()
        activeURL = audioURL
        let existing = (try? frameCount(audioURL)) ?? 0
        cursorFrame = max(0, existing - Self.catchUpFrames)
        task = Task { [weak self] in
            await self?.run(audioURL: audioURL)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        activeURL = nil
        cursorFrame = 0
    }

    private func run(audioURL: URL) async {
        guard await recognizer.isAvailable() else {
            Log.meeting.notice("Live multilingual Whisper worker off: Whisper model is not installed.")
            return
        }
        // Loaded lazily on the first non-silent chunk and retained until stop() or cancellation.
        var session: (any LiveRemoteSession)?
        while !Task.isCancelled {
            do {
                try await wait()
                try Task.checkCancellation()
                guard activeURL == audioURL else { return }
                let total = (try? frameCount(audioURL)) ?? 0
                let available = total - cursorFrame
                guard available >= Self.minimumChunkFrames else { continue }
                let startFrame = cursorFrame
                let endFrame = min(total, startFrame + Self.maximumChunkFrames)
                cursorFrame = endFrame

                let samples = try await Self.loadSamples(url: audioURL, frames: startFrame..<endFrame, reader: readSamples)
                try Task.checkCancellation()
                guard Self.peakAmplitude(of: samples) >= Self.silencePeakThreshold else { continue }

                let activeSession: any LiveRemoteSession
                if let existing = session {
                    activeSession = existing
                } else {
                    let loaded = try await recognizer.loadSession()
                    try Task.checkCancellation()
                    session = loaded
                    activeSession = loaded
                }

                if let result = try await activeSession.transcribe(samples: samples) {
                    try Task.checkCancellation()
                    guard activeURL == audioURL else { return }
                    let fallback: (() async -> String?)? = (targetIsEnglish && result.languageCode != "en")
                        ? { [activeSession, samples, original = result.text] in
                            guard let candidate = try? await activeSession.translateToEnglish(samples: samples),
                                  candidate.caseInsensitiveCompare(original) != .orderedSame else { return nil }
                            return candidate
                        }
                        : nil
                    let utterance = LiveRemoteUtterance(
                        start: Double(startFrame) / Double(Self.sampleRate),
                        end: Double(endFrame) / Double(Self.sampleRate),
                        text: result.text,
                        languageCode: result.languageCode,
                        translateToEnglishFallback: fallback
                    )
                    onUtterance?(utterance)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    Log.meeting.notice("Live multilingual Whisper pass failed: \(error.localizedDescription)")
                }
            }
        }
    }

    @concurrent
    private static func loadSamples(url: URL, frames: Range<Int64>,
                                    reader: @Sendable (URL, Range<Int64>) throws -> [Float]) async throws -> [Float] {
        try reader(url, frames)
    }

    private static func peakAmplitude(of samples: [Float]) -> Float {
        var peak: Float = 0
        for sample in samples {
            let mag = abs(sample)
            if mag > peak { peak = mag }
        }
        return peak
    }
}
