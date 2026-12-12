import AVFAudio
import WhisperKit

struct WhisperKitTranscriber: Transcribing, EarlyTranscribing {
    static let model = "large-v3-v20240930_turbo"
    /// The README gives the same size.
    static let downloadBytes: Int64 = 1_500_000_000

    var name: String { "Whisper \(Self.model)" }

    private let client: WhisperKitClient
    private let install: ModelInstall
    private let owner: ModelOwner
    private let meetingPreferredLanguages: () -> [String]

    var pendingLoads: Int { get async { await owner.pendingCount } }
    func waitForPendingLoads(_ count: Int) async { await owner.waitForPendingCount(count) }
    var modelFiles: ModelInstall? { install }

    init(client: WhisperKitClient = WhisperKitLibrary(),
         modelsFolder: URL = URL.applicationSupportDirectory.appendingPathComponent("Mysli/whisper-models", isDirectory: true),
         meetingPreferredLanguages: @escaping () -> [String] = { [] }) {
        self.client = client
        install = ModelInstall(root: modelsFolder, name: Self.model, label: "Whisper", downloadBytes: Self.downloadBytes)
        owner = ModelOwner()
        self.meetingPreferredLanguages = meetingPreferredLanguages
    }

    @concurrent
    func needsDownload(for language: MeetingLanguage) async throws -> Bool {
        _ = try Self.supportedLanguageCode(for: language)
        return !install.isInstalled
    }

    @concurrent
    func download(for language: MeetingLanguage, onStart: @MainActor () -> Void) async throws {
        try await install.install(onStart: onStart) { partial in
            try await client.download(model: Self.model, into: partial)
        }
    }

    @concurrent
    func load(for language: MeetingLanguage) async throws -> any TranscriptionSession {
        try await session(for: language, preferredLanguages: language == .automatic ? meetingPreferredLanguages() : [])
    }

    @concurrent
    func loadSamples(for language: MeetingLanguage) async throws -> any SampleTranscriptionSession {
        try await session(for: language, preferredLanguages: [])
    }

    @concurrent
    func loadMeetingSamples(for language: MeetingLanguage) async throws -> any SampleTranscriptionSession {
        try await session(for: language, preferredLanguages: language == .automatic ? meetingPreferredLanguages() : [])
    }

    @concurrent
    func loadEarly(for language: MeetingLanguage) async throws -> any EarlyTranscriptionSession {
        try await session(for: language, preferredLanguages: language == .automatic ? meetingPreferredLanguages() : [])
    }

    private func session(for language: MeetingLanguage, preferredLanguages: [String]) async throws -> Session {
        let languageCode = try Self.supportedLanguageCode(for: language)
        install.excludeFromBackup()
        return Session(lease: try await owner.acquire(client: client, folder: install.folder), name: name,
                       languageCode: languageCode,
                       preferredLanguages: LanguageShortlistSelector.normalizedPreferred(preferredLanguages))
    }

    private final class Lease {
        let model: any WhisperModel
        init(_ model: any WhisperModel) { self.model = model }
    }

    private actor ModelOwner {
        private weak var loaded: Lease?
        private var loading: (id: UUID, task: Task<Lease, Error>)?
        private(set) var pendingCount = 0
        private var pendingWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

        func waitForPendingCount(_ target: Int) async {
            if pendingCount >= target { return }
            await withCheckedContinuation { continuation in
                pendingWaiters.append((target, continuation))
            }
        }

        private func notifyPendingWaiters() {
            var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            for waiter in pendingWaiters {
                if pendingCount >= waiter.target {
                    waiter.continuation.resume()
                } else {
                    remaining.append(waiter)
                }
            }
            pendingWaiters = remaining
        }

        func acquire(client: any WhisperKitClient, folder: URL) async throws -> Lease {
            try Task.checkCancellation()
            if let loaded { return loaded }
            pendingCount += 1
            notifyPendingWaiters()
            defer { pendingCount -= 1 }
            let pending: (id: UUID, task: Task<Lease, Error>)
            if let loading { pending = loading }
            else {
                pending = (UUID(), Task { Lease(try await client.load(model: WhisperKitTranscriber.model, from: folder)) })
                loading = pending
            }
            do {
                let lease = try await pending.task.value
                loaded = lease
                if loading?.id == pending.id { loading = nil }
                try Task.checkCancellation()
                return lease
            } catch {
                if loading?.id == pending.id { loading = nil }
                throw error
            }
        }
    }

    private static func supportedLanguageCode(for language: MeetingLanguage) throws -> String? {
        switch language {
        case .automatic:
            return nil
        case .locale(let locale):
            guard let code = languageCode(for: locale) else {
                throw MeetingStepError("Whisper does not support \(locale.identifier(.bcp47)).")
            }
            return code
        }
    }

    static let supportedLanguageCodes: [String] = Array(Set(Constants.languages.values)).sorted()

    static func languageCode(for locale: Locale) -> String? {
        guard let whisperCode = WhisperLanguages.normalizedCode(for: locale) else { return nil }
        return Constants.languages.values.contains(whisperCode) ? whisperCode : nil
    }

    /// Measured on a 66-minute meeting: over silence, Whisper wrote "Thank
    /// you." segments of 9 to 30 s and "." segments of about 20 s. The few
    /// short "Thank you." segments (1 to 5 s) can be real speech. The
    /// no-speech and log probabilities were the same as for real speech, so
    /// the length is the signal.
    static func trackTranscript(_ segments: [TranscriptSegment], duration: TimeInterval) -> TrackTranscript {
        TrackTranscript(segments: segments.filter { !isSilencePhrase($0) }, duration: duration)
    }

    private static func trackSegment(_ segment: TranscriptionSegment, language: String? = nil) -> TranscriptSegment {
        TranscriptSegment(start: TimeInterval(segment.start), end: TimeInterval(segment.end),
                          text: segment.text, languageCode: language)
    }

    private static func isSilencePhrase(_ segment: TranscriptSegment) -> Bool {
        let words = segment.text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return words.isEmpty || (words == ["thank", "you"] && segment.end - segment.start >= 8)
    }

    private struct Session: TranscriptionSession, SampleTranscriptionSession, EarlyTranscriptionSession {
        let lease: Lease
        let name: String
        let languageCode: String?
        let preferredLanguages: [String]

        private var source: EarlyTranscriptSource {
            let tag: String
            if let languageCode {
                tag = languageCode
            } else if preferredLanguages.isEmpty {
                tag = "auto"
            } else {
                tag = "auto:" + preferredLanguages.joined(separator: ",")
            }
            return EarlyTranscriptSource(transcriber: name, language: tag)
        }

        @concurrent
        func transcribe(samples: [Float], languageCode: String?, priority: Bool) async throws -> SampleTranscription {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return SampleTranscription(text: "", languageCode: languageCode) }
            let effectiveLanguage: String?
            if let languageCode {
                effectiveLanguage = languageCode
            } else if !preferredLanguages.isEmpty,
                      let detection = try await lease.model.detectLanguage(samples: samples, priority: priority) {
                effectiveLanguage = LanguageShortlistSelector.select(from: detection, preferred: preferredLanguages)
            } else if samples.count > lease.model.windowSamples,
                      let detection = try await lease.model.detectLanguage(samples: Array(samples.prefix(lease.model.windowSamples)), priority: priority) {
                effectiveLanguage = detection.topLanguage
            } else {
                effectiveLanguage = nil
            }
            let result = try await lease.model.transcribe(samples: samples, languageCode: effectiveLanguage, priority: priority)
            try Task.checkCancellation()
            return SampleTranscription(text: result.segments.map(\.text).joined(),
                                       languageCode: effectiveLanguage ?? result.languageCode)
        }

        @concurrent
        func translateToEnglish(samples: [Float]) async throws -> SampleTranscription {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return SampleTranscription(text: "", languageCode: nil) }
            let result = try await lease.model.translateToEnglish(samples: samples)
            try Task.checkCancellation()
            return SampleTranscription(text: result.segments.map(\.text).joined(), languageCode: result.languageCode)
        }

        @concurrent
        func detectLanguage(samples: [Float], priority: Bool) async throws -> LanguageDetection? {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return nil }
            let detection = try await lease.model.detectLanguage(samples: samples, priority: priority)
            try Task.checkCancellation()
            return detection
        }

        @concurrent
        func extend(_ early: EarlyTranscript?, of audio: URL) async throws -> EarlyTranscript {
            let length = try AudioTrackWriter.frameCount(at: audio)
            let (start, rest) = try await startAndRest(of: audio, length: length, after: early)
            // A chunk that ends one window before the end of the audio was placed and decoded from
            // audio that is all there, so more audio cannot change it.
            let settled = rest.prefix { $0.end <= length - Int64(lease.model.windowSamples) }
            return EarlyTranscript(source: source, covered: settled.last?.end ?? start?.covered ?? 0,
                                   segments: (start?.segments ?? [])
                                       + settled.flatMap { chunk in
                                           chunk.segments.map { WhisperKitTranscriber.trackSegment($0, language: chunk.language) }
                                       })
        }

        /// Without an early transcript that fits, the rest is the whole file. A whole file of one
        /// window or less then goes through the chunker too: on real speech it gave the same text
        /// and times as decoding it in one go.
        @concurrent
        func transcribe(_ audio: URL, after early: EarlyTranscript?) async throws -> TrackTranscript {
            let length = try AudioTrackWriter.frameCount(at: audio)
            guard length > 0 else { return TrackTranscript(segments: [], duration: 0) }
            let (start, rest) = try await startAndRest(of: audio, length: length, after: early)
            let name = audio.lastPathComponent
            let perSecond = EarlyTranscript.framesPerSecond
            if let start {
                Log.meeting.notice("Step time: early text covered \(start.covered / perSecond) s of \(length / perSecond) s of \(name)")
            } else if early != nil {
                Log.meeting.notice("Early text of \(name) does not fit this transcript, so the whole track is transcribed")
            }
            let segments = (start?.segments ?? []) + rest.flatMap { chunk in
                chunk.segments.map { WhisperKitTranscriber.trackSegment($0, language: chunk.language) }
            }
            return WhisperKitTranscriber.trackTranscript(segments, duration: Double(length) / Double(perSecond))
        }

        /// `early` when it fits the first `length` frames of `audio`, and the chunks after it.
        private func startAndRest(of audio: URL, length: Int64, after early: EarlyTranscript?) async throws
            -> (start: EarlyTranscript?, rest: [WhisperChunk]) {
            let start = early.flatMap { fits($0, length: length) ? $0 : nil }
            do {
                let rest = try await lease.model.transcribe(audio, frames: (start?.covered ?? 0)..<length,
                                                            languageCode: languageCode,
                                                            preferredLanguages: preferredLanguages)
                try Task.checkCancellation()
                return (start, rest)
            } catch {
                if Task.isCancelled { throw error }
                throw MeetingStepError("Whisper could not transcribe \(audio.lastPathComponent): \(error.localizedDescription)")
            }
        }

        /// Only an early transcript that this session made, and that ends inside the file, can stand
        /// in for the start of it.
        private func fits(_ early: EarlyTranscript, length: Int64) -> Bool {
            early.source == source && (0...length).contains(early.covered)
        }
    }
}

protocol WhisperKitClient {
    func download(model: String, into base: URL) async throws
    func load(model: String, from base: URL) async throws -> any WhisperModel
}

protocol WhisperModel {
    /// The samples at 16 kHz that Whisper decodes in one go.
    var windowSamples: Int { get }
    /// `frames` of a 16 kHz mono file, in the chunks that Whisper decoded one by one. Chunk ends
    /// are frames of the file, and segment times are absolute in it. `languageCode` is `nil` for auto-detect.
    func transcribe(_ audio: URL, frames: Range<Int64>, languageCode: String?) async throws -> [WhisperChunk]
    func transcribe(_ audio: URL, frames: Range<Int64>, languageCode: String?, preferredLanguages: [String]) async throws -> [WhisperChunk]
    func transcribe(samples: [Float], languageCode: String?, priority: Bool) async throws -> WhisperSampleResult
    func translateToEnglish(samples: [Float]) async throws -> WhisperSampleResult
    func detectLanguage(samples: [Float], priority: Bool) async throws -> LanguageDetection?
}

extension WhisperModel {
    func transcribe(_ audio: URL, frames: Range<Int64>, languageCode: String?, preferredLanguages: [String]) async throws -> [WhisperChunk] {
        try await transcribe(audio, frames: frames, languageCode: languageCode)
    }

    func transcribe(samples: [Float], languageCode: String?) async throws -> WhisperSampleResult {
        try await transcribe(samples: samples, languageCode: languageCode, priority: true)
    }

    func translateToEnglish(samples: [Float]) async throws -> WhisperSampleResult {
        WhisperSampleResult(segments: [], languageCode: nil)
    }

    func detectLanguage(samples: [Float], priority: Bool) async throws -> LanguageDetection? {
        nil
    }
}

struct WhisperSampleResult {
    let segments: [TranscriptionSegment]
    let languageCode: String?
}

/// Audio that Whisper decoded on its own, so no word crosses its end, however wrong the segment
/// times are.
struct WhisperChunk {
    /// The frame after the chunk.
    let end: Int64
    let segments: [TranscriptionSegment]
    let language: String?

    init(end: Int64, segments: [TranscriptionSegment], language: String? = nil) {
        self.end = end
        self.segments = segments
        self.language = language
    }
}

struct WhisperKitLibrary: WhisperKitClient {
    // Every call that can reach the hub gets an explicit base: without one,
    // WhisperKit downloads into ~/Documents/huggingface, which iCloud can sync.
    @concurrent
    func download(model: String, into base: URL) async throws {
        let folder = try await WhisperKit.download(variant: "openai_whisper-\(model)", downloadBase: base)
        guard folder.standardizedFileURL.path == Self.modelFolder(model, in: base).standardizedFileURL.path else {
            throw MeetingStepError("WhisperKit saved the model in an unexpected folder: \(folder.path).")
        }
        // The tokenizer is not part of the model download. Without it, the
        // first load would fetch it from the network.
        _ = try await ModelUtilities.loadTokenizer(for: .largev3, tokenizerFolder: base)
    }

    @concurrent
    func load(model: String, from base: URL) async throws -> any WhisperModel {
        let config = WhisperKitConfig(
            downloadBase: base,
            modelFolder: Self.modelFolder(model, in: base).path,
            tokenizerFolder: base,
            computeOptions: ModelComputeOptions(audioEncoderCompute: .cpuAndNeuralEngine,
                                                textDecoderCompute: .cpuAndNeuralEngine),
            verbose: false,
            logLevel: .none,
            prewarm: false,
            load: true,
            download: false)
        return LoadedModel(whisperKit: try await WhisperKit(config))
    }

    private static func modelFolder(_ model: String, in base: URL) -> URL {
        base.appendingPathComponent("models/argmaxinc/whisperkit-coreml/openai_whisper-\(model)", isDirectory: true)
    }

    // The options of the measured whisperkit-cli run. No prompt: when
    // measured, the prompt's words leaked into the transcript. No first-token
    // threshold, as in the CLI: the library's default (-1.5) ends a segment on
    // a weak first token and retries it with random sampling, which dropped
    // sentences and changed the text between runs.
    static func decodingOptions(languageCode: String?, task: DecodingTask = .transcribe,
                                chunkingStrategy: ChunkingStrategy = .vad) -> DecodingOptions {
        DecodingOptions(task: task, language: languageCode, usePrefillPrompt: true, detectLanguage: languageCode == nil,
                        skipSpecialTokens: true, firstTokenLogProbThreshold: nil, concurrentWorkerCount: 4,
                        chunkingStrategy: chunkingStrategy)
    }

    struct LoadedModel: WhisperModel {
        let whisperKit: WhisperKit
        let inference = WhisperInferenceQueue()

        var windowSamples: Int { whisperKit.featureExtractor.windowSamples ?? Constants.defaultWindowSamples }

        /// `VADAudioChunker` places each chunk end only from the 30 s of audio after the chunk's
        /// start. So a range that starts at a chunk end of the whole file gets the chunks of the
        /// whole file from there on, as long as their 30 s fit in the range. A range of one window
        /// or less is one chunk too, as the end of a whole file is.
        @concurrent
        func transcribe(_ audio: URL, frames: Range<Int64>, languageCode: String?) async throws -> [WhisperChunk] {
            try await transcribe(audio, frames: frames, languageCode: languageCode, preferredLanguages: [])
        }

        @concurrent
        func transcribe(_ audio: URL, frames: Range<Int64>, languageCode: String?,
                        preferredLanguages: [String]) async throws -> [WhisperChunk] {
            try Task.checkCancellation()
            let samples = try AudioTrackWriter.readSamples(from: audio, frames: frames)
            let offset = Int(frames.lowerBound)
            return try await decodeChunks(samples, languageCode: languageCode,
                                          preferredLanguages: preferredLanguages, priority: false).map { chunk in
                WhisperChunk(end: frames.lowerBound + chunk.end, segments: chunk.segments.map {
                    TranscriptionUtilities.updateSegmentTimings(segment: $0, seekOffsetIndex: offset)
                }, language: chunk.language)
            }
        }

        @concurrent
        func detectLanguage(samples: [Float], priority: Bool) async throws -> LanguageDetection? {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return nil }
            let detected = try await inference.run(priority: priority) {
                try await whisperKit.detectLangauge(audioArray: samples)
            }
            try Task.checkCancellation()
            return LanguageDetection(topLanguage: detected.language, logProbabilities: detected.langProbs)
        }

        @concurrent
        func transcribe(samples: [Float], languageCode: String?, priority: Bool) async throws -> WhisperSampleResult {
            try await decode(samples, languageCode: languageCode, task: .transcribe, priority: priority)
        }

        @concurrent
        func translateToEnglish(samples: [Float]) async throws -> WhisperSampleResult {
            try await decode(samples, languageCode: nil, task: .translate, priority: false)
        }

        @concurrent
        private func decode(_ samples: [Float], languageCode: String?, task: DecodingTask = .transcribe,
                            priority: Bool) async throws -> WhisperSampleResult {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return WhisperSampleResult(segments: [], languageCode: languageCode) }
            guard samples.count <= windowSamples else {
                let chunks = try await decodeChunks(samples, languageCode: languageCode,
                                                    splitAutomaticUtterances: false, priority: priority)
                let detected = languageCode ?? chunks.compactMap(\.language).first(where: { !$0.isEmpty })
                return WhisperSampleResult(segments: chunks.flatMap(\.segments), languageCode: detected)
            }
            // Samples here are already a single short utterance (<= 30 s) from dictation or live
            // chunking; skip WhisperKit's VAD chunker so short or soft chunks are not dropped.
            let options = WhisperKitLibrary.decodingOptions(languageCode: languageCode, task: task,
                                                            chunkingStrategy: .none)
            let results = try await inference.run(priority: priority) {
                try await whisperKit.transcribe(audioArray: samples, decodeOptions: options)
            }
            try Task.checkCancellation()
            let detected = languageCode ?? results.first(where: { !$0.language.isEmpty })?.language
            return WhisperSampleResult(segments: results.flatMap(\.segments), languageCode: detected)
        }

        /// Chunk ends are indexes of `samples`.
        @concurrent
        private func decodeChunks(_ samples: [Float], languageCode: String?,
                                  preferredLanguages: [String] = [],
                                  splitAutomaticUtterances: Bool = true,
                                  priority: Bool) async throws -> [WhisperChunk] {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return [] }
            if languageCode == nil && splitAutomaticUtterances {
                return try await decodeAutomaticUtterances(samples, preferredLanguages: preferredLanguages, priority: priority)
            }
            let options = WhisperKitLibrary.decodingOptions(languageCode: languageCode)
            let chunker = VADAudioChunker(vad: whisperKit.voiceActivityDetector)
            let chunks = try await inference.run(priority: priority) {
                try await chunker.chunkAll(audioArray: samples, maxChunkLength: windowSamples, decodeOptions: options)
            }
            var chunkOptions = options
            chunkOptions.clipTimestamps = []
            var decoded: [WhisperChunk] = []
            // Yield between worker-sized batches so dictation cannot wait behind a whole meeting.
            for start in stride(from: 0, to: chunks.count, by: options.concurrentWorkerCount) {
                let batch = Array(chunks[start..<min(start + options.concurrentWorkerCount, chunks.count)])
                let results = try await inference.run(priority: priority) {
                    await whisperKit.transcribeWithOptions(
                        audioArrays: batch.map(\.audioSamples),
                        decodeOptionsArray: Array(repeating: chunkOptions, count: batch.count),
                        seekOffsets: batch.map(\.seekOffsetIndex))
                }
                try Task.checkCancellation()
                // WhisperKit 1.1.1's offset helper silently drops failed chunks.
                for result in results { _ = try result.get() }
                for (chunk, result) in zip(batch, results) {
                    let chunkResults = try result.get()
                    let detected = languageCode ?? chunkResults.first(where: { !$0.language.isEmpty })?.language
                    let segments = chunker.updateSeekOffsetsForResults(chunkedResults: [result], audioChunks: [chunk])
                    decoded.append(WhisperChunk(end: Int64(chunk.seekOffsetIndex + chunk.audioSamples.count),
                                                segments: segments.flatMap(\.segments), language: detected))
                }
            }
            return decoded
        }

        /// In Automatic mode, split on speech pauses into utterance-sized chunks so language switches
        /// within 30 s get their own language detection and never translate neighboring speech.
        @concurrent
        private func decodeAutomaticUtterances(_ samples: [Float], preferredLanguages: [String],
                                               priority: Bool) async throws -> [WhisperChunk] {
            let ranges = UtteranceChunker.chunk(samples, maxSamples: windowSamples)
            guard !ranges.isEmpty else { return [] }
            let baseOptions = WhisperKitLibrary.decodingOptions(languageCode: nil)
            let shortlist = LanguageShortlistSelector.normalizedPreferred(preferredLanguages)
            var decoded: [WhisperChunk] = []
            for start in stride(from: 0, to: ranges.count, by: baseOptions.concurrentWorkerCount) {
                let batchRanges = Array(ranges[start..<min(start + baseOptions.concurrentWorkerCount, ranges.count)])
                let audioArrays = batchRanges.map { Array(samples[$0]) }
                var optionsArray: [DecodingOptions] = []
                optionsArray.reserveCapacity(batchRanges.count)
                for chunkSamples in audioArrays {
                    let chosen: String?
                    if !shortlist.isEmpty, let detection = try await detectLanguage(samples: chunkSamples, priority: priority) {
                        chosen = LanguageShortlistSelector.select(from: detection, preferred: shortlist)
                    } else {
                        chosen = nil
                    }
                    var chunkOptions = WhisperKitLibrary.decodingOptions(languageCode: chosen)
                    chunkOptions.clipTimestamps = []
                    optionsArray.append(chunkOptions)
                }
                let results = try await inference.run(priority: priority) {
                    await whisperKit.transcribeWithOptions(
                        audioArrays: audioArrays,
                        decodeOptionsArray: optionsArray,
                        seekOffsets: batchRanges.map(\.lowerBound))
                }
                try Task.checkCancellation()
                for result in results { _ = try result.get() }
                for ((range, chunkOptions), result) in zip(zip(batchRanges, optionsArray), results) {
                    let chunkResults = try result.get()
                    let detected = chunkOptions.language ?? chunkResults.first(where: { !$0.language.isEmpty })?.language
                    let segments = chunkResults.flatMap(\.segments).map {
                        TranscriptionUtilities.updateSegmentTimings(segment: $0, seekOffsetIndex: range.lowerBound)
                    }
                    decoded.append(WhisperChunk(end: Int64(range.upperBound), segments: segments, language: detected))
                }
            }
            return decoded
        }
    }
}
