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

/// Retained on-device recognition session held for the duration of a live-translation run so the
/// Whisper model stays loaded in memory instead of reloading on every rolling chunk.
protocol LiveRemoteSession: AnyObject {
    func detectLanguage(samples: [Float]) async throws -> LanguageDetection?
    func transcribeLive(samples: [Float], languageCode: String?) async throws -> SampleTranscription?
    func translateToEnglish(samples: [Float]) async throws -> String?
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
        func detectLanguage(samples: [Float]) async throws -> LanguageDetection? {
            try await session.detectLanguage(samples: samples, priority: false)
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
        RetainedSession(session: try await transcriber.loadSamples(for: .automatic))
    }
}

/// Reads rolling slices of the remote meeting audio track (`them.caf`) while Live Translation is on,
/// running on-device Whisper language detection so speech in another language than the meeting (such as
/// Korean during an English meeting) is transcribed in its true language instead of phonetic gibberish.
@MainActor
final class LiveRemoteWhisperWorker {
    static let sampleRate: Int64 = 16_000
    /// Minimum new remote audio before decoding a rolling slice (3 s).
    static let minimumChunkFrames: Int64 = 3 * sampleRate
    /// Maximum frames decoded in one rolling pass (12 s) to keep latency snappy.
    static let maximumChunkFrames: Int64 = 12 * sampleRate
    /// When the user turns Live Translation on mid-meeting, look back 6 s to catch what was just said.
    static let catchUpFrames: Int64 = 6 * sampleRate

    private let recognizer: any LiveRemoteRecognizing
    private let frameCount: @MainActor (URL) throws -> Int64
    private let readSamples: @Sendable (URL, Range<Int64>) throws -> [Float]
    private let wait: @MainActor () async throws -> Void
    private var task: Task<Void, Never>?
    private var activeURL: URL?
    private var cursorFrame: Int64 = 0
    private var lastCompletedURL: URL?
    private var lastCompletedFrame: Int64 = 0
    private var targetIsEnglish = true

    var onUtterance: ((LiveRemoteUtterance) -> Void)?

    init(recognizer: any LiveRemoteRecognizing,
         frameCount: @escaping @MainActor (URL) throws -> Int64 = { try AudioTrackWriter.frameCount(at: $0) },
         readSamples: @escaping @Sendable (URL, Range<Int64>) throws -> [Float] = { try AudioTrackWriter.readSamples(from: $0, frames: $1) },
         wait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(3.5)) }) {
        self.recognizer = recognizer
        self.frameCount = frameCount
        self.readSamples = readSamples
        self.wait = wait
    }

    isolated deinit {
        task?.cancel()
    }

    /// `meetingLanguage` is the Whisper base code of the fixed meeting language. Only a slice that
    /// `ForeignSpeechGate` finds in another language is transcribed.
    func start(audioURL: URL, meetingLanguage: String, targetIsEnglish: Bool) {
        self.targetIsEnglish = targetIsEnglish
        if activeURL == audioURL, task != nil { return }
        stop()
        activeURL = audioURL
        let existing = (try? frameCount(audioURL)) ?? 0
        let floorFrame = (lastCompletedURL == audioURL) ? lastCompletedFrame : 0
        cursorFrame = max(floorFrame, existing - Self.catchUpFrames)
        task = Task { [weak self] in
            await self?.run(audioURL: audioURL, meetingLanguage: meetingLanguage)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        activeURL = nil
        cursorFrame = 0
    }

    func reset() {
        stop()
        lastCompletedURL = nil
        lastCompletedFrame = 0
    }

    private func run(audioURL: URL, meetingLanguage: String) async {
        guard await recognizer.isAvailable() else {
            Log.meeting.notice("Live multilingual Whisper worker off: Whisper model is not installed.")
            return
        }
        // Loaded lazily on the first non-silent chunk and retained until stop() or cancellation.
        var session: (any LiveRemoteSession)?
        var shouldWait = true
        while !Task.isCancelled {
            do {
                if shouldWait {
                    try await wait()
                }
                shouldWait = true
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
                guard activeURL == audioURL else { return }
                guard LanguageSampleWindows.hasSpeech(samples) else {
                    lastCompletedURL = audioURL
                    lastCompletedFrame = endFrame
                    shouldWait = false
                    continue
                }

                let activeSession: any LiveRemoteSession
                if let existing = session {
                    activeSession = existing
                } else {
                    let loaded = try await recognizer.loadSession()
                    try Task.checkCancellation()
                    session = loaded
                    activeSession = loaded
                }

                for span in Self.voicedSpans(in: samples, startFrame: startFrame, endFrame: endFrame) {
                    let detection = try await activeSession.detectLanguage(samples: span.samples)
                    try Task.checkCancellation()
                    guard let language = ForeignSpeechGate.foreignLanguage(in: detection, meetingLanguage: meetingLanguage) else {
                        if let detection {
                            let top = LanguageDetection.baseCode(detection.topLanguage)
                            if !top.isEmpty, top != LanguageDetection.baseCode(meetingLanguage), let probability = detection.topProbability {
                                let formatted = String(format: "%.2f", probability)
                                Log.meeting.info("Live multilingual Whisper skipped slice: detected=\(top, privacy: .public), p=\(formatted, privacy: .public)")
                            }
                        }
                        continue
                    }
                    let duration = String(format: "%.1f", Double(span.frames.upperBound - span.frames.lowerBound) / Double(Self.sampleRate))
                    let probability = detection?.topProbability.map { String(format: "%.2f", $0) } ?? "unknown"
                    Log.meeting.info("Live multilingual Whisper detected foreign speech: lang=\(language, privacy: .public), p=\(probability, privacy: .public), duration=\(duration, privacy: .public)s")
                    let heard = try await activeSession.transcribeLive(samples: span.samples, languageCode: language)
                    try Task.checkCancellation()
                    guard activeURL == audioURL else { return }
                    guard let heard, !heard.text.isEmpty else { continue }
                    let spanSamples = span.samples
                    let fallback: (() async -> String?)? = (targetIsEnglish && language != "en")
                        ? { [activeSession, spanSamples, original = heard.text] in
                            guard let candidate = try? await activeSession.translateToEnglish(samples: spanSamples),
                                  candidate.caseInsensitiveCompare(original) != .orderedSame else { return nil }
                            return candidate
                        }
                        : nil
                    let utterance = LiveRemoteUtterance(
                        start: Double(span.frames.lowerBound) / Double(Self.sampleRate),
                        end: Double(span.frames.upperBound) / Double(Self.sampleRate),
                        text: heard.text,
                        languageCode: language,
                        translateToEnglishFallback: fallback
                    )
                    onUtterance?(utterance)
                }
                lastCompletedURL = audioURL
                lastCompletedFrame = endFrame
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    Log.meeting.notice("Live multilingual Whisper pass failed (\(ErrorTag(error))): \(error.localizedDescription)")
                }
            }
        }
    }

    /// Splits a 16 kHz slice at pauses of 0.8 s or longer so an English sentence and a foreign
    /// sentence in the same rolling window get separate language detections and exact bounds.
    static func voicedSpans(in samples: [Float], startFrame: Int64,
                            endFrame: Int64) -> [(frames: Range<Int64>, samples: [Float])] {
        guard samples.count == Int(endFrame - startFrame), !samples.isEmpty else {
            return [(startFrame..<endFrame, samples)]
        }
        let blockSize = 320 // 20 ms at 16 kHz
        let pauseBlocks = 40 // 0.8 s
        let padBlocks = 8 // 0.16 s
        let blockCount = (samples.count + blockSize - 1) / blockSize
        var voiced = [Bool](repeating: false, count: blockCount)
        for block in 0..<blockCount {
            let low = block * blockSize
            let high = min(samples.count, low + blockSize)
            for index in low..<high where abs(samples[index]) >= LanguageSampleWindows.speechPeak {
                voiced[block] = true
                break
            }
        }
        var rawSpans: [Range<Int>] = []
        var block = 0
        while block < blockCount {
            guard voiced[block] else {
                block += 1
                continue
            }
            let spanStart = block
            var lastVoiced = block
            block += 1
            while block < blockCount {
                if voiced[block] {
                    lastVoiced = block
                    block += 1
                } else if block - lastVoiced < pauseBlocks {
                    block += 1
                } else {
                    break
                }
            }
            rawSpans.append(spanStart..<(lastVoiced + 1))
        }
        guard !rawSpans.isEmpty else { return [] }
        // Keep the full range untouched when speech spans the entire window without leading/trailing pauses.
        if rawSpans.count == 1, rawSpans[0].lowerBound == 0, rawSpans[0].upperBound == blockCount {
            return [(startFrame..<endFrame, samples)]
        }
        var results: [(frames: Range<Int64>, samples: [Float])] = []
        for (index, span) in rawSpans.enumerated() {
            let lowerFloor = index == 0 ? 0 : (rawSpans[index - 1].upperBound + span.lowerBound) / 2
            let upperCeiling = index + 1 == rawSpans.count ? blockCount : (span.upperBound + rawSpans[index + 1].lowerBound) / 2
            let paddedStartBlock = max(lowerFloor, span.lowerBound - padBlocks)
            let paddedEndBlock = min(upperCeiling, span.upperBound + padBlocks)
            let lowSample = paddedStartBlock * blockSize
            let highSample = min(samples.count, paddedEndBlock * blockSize)
            guard highSample > lowSample else { continue }
            let sliceFrames = (startFrame + Int64(lowSample))..<(startFrame + Int64(highSample))
            results.append((sliceFrames, Array(samples[lowSample..<highSample])))
        }
        return results
    }

    @concurrent
    private static func loadSamples(url: URL, frames: Range<Int64>,
                                    reader: @Sendable (URL, Range<Int64>) throws -> [Float]) async throws -> [Float] {
        try reader(url, frames)
    }
}
