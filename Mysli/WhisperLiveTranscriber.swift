import AVFAudio
import Foundation
import os

/// Live transcription for `MeetingLanguage.automatic`, where Apple's fixed-locale `SpeechTranscriber`
/// cannot auto-detect languages, and for a fixed language without an Apple speech model
/// (`FixedLanguageLiveTranscriber`). Never downloads a model and never writes to disk.
protocol AutomaticLiveTranscribing {
    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 languageOverride: @escaping @Sendable () -> String?) -> AsyncStream<LiveUpdate>
}

extension AutomaticLiveTranscribing {
    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>]) -> AsyncStream<LiveUpdate> {
        updates(audio: audio, languageOverride: { nil })
    }
}

/// Rolling on-device Whisper live transcriber (see `AutomaticLiveTranscribing`).
/// Preloads the already-installed Whisper model while in `.preparing`, buffers non-silent speech
/// per track in memory without blocking audio capture during inference, and emits final
/// `LiveResult` chunks in the pinned language, or else in the `LanguageMajority` of the chunks so far.
struct WhisperLiveTranscriber: AutomaticLiveTranscribing {
    static let sampleRate: Double = 16_000
    static let defaultSilencePeakThreshold: Float = 0.002
    /// Live leaves English only after this many measured chunks.
    static let minimumMeasuredChunks = 3
    /// Pre-roll kept before speech crosses the threshold so the first syllable is never clipped.
    private static let preRollSamples = Int(0.4 * sampleRate)

    private let recognizer: any LiveRemoteRecognizing
    private let minSpeechDuration: TimeInterval
    private let pauseGapDuration: TimeInterval
    private let maxChunkDuration: TimeInterval
    private let minFlushDuration: TimeInterval
    private let draftInterval: TimeInterval
    private let silenceRMSThreshold: Float

    init(recognizer: any LiveRemoteRecognizing,
         minSpeechDuration: TimeInterval = 0.8,
         pauseGapDuration: TimeInterval = 0.8,
         maxChunkDuration: TimeInterval = 6.0,
         minFlushDuration: TimeInterval = 0.5,
         draftInterval: TimeInterval = 2.0,
         silencePeakThreshold: Float = WhisperLiveTranscriber.defaultSilencePeakThreshold) {
        self.recognizer = recognizer
        self.minSpeechDuration = minSpeechDuration
        self.pauseGapDuration = pauseGapDuration
        self.maxChunkDuration = maxChunkDuration
        self.minFlushDuration = minFlushDuration
        self.draftInterval = draftInterval
        self.silenceRMSThreshold = silencePeakThreshold
    }

    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 languageOverride: @escaping @Sendable () -> String?) -> AsyncStream<LiveUpdate> {
        let (updates, continuation) = AsyncStream.makeStream(of: LiveUpdate.self)
        let config = self
        let task = Task { await config.run(audio: audio, languageOverride: languageOverride, into: continuation) }
        continuation.onTermination = { _ in task.cancel() }
        return updates
    }

    struct PendingChunk: Sendable {
        let track: MeetingTrack
        let start: TimeInterval
        let end: TimeInterval
        let samples: [Float]
        let isFinal: Bool
    }

    /// The chunks that wait while Whisper works, so a slow chunk never stalls `LiveAudioFeed`. A final chunk
    /// never drops out, because its draft row would stay and the next draft would keep its words as final.
    /// A new chunk replaces the waiting draft of its track, which covers less of the same audio.
    final class PendingChunks: Sendable {
        private let waiting = OSAllocatedUnfairLock(initialState: [PendingChunk]())
        /// One element after each `add`, at most one waiting.
        let added: AsyncStream<Void>
        private let addedContinuation: AsyncStream<Void>.Continuation

        init() {
            (added, addedContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        }

        func add(_ chunk: PendingChunk) {
            waiting.withLock { chunks in
                chunks.removeAll { !$0.isFinal && $0.track == chunk.track }
                chunks.append(chunk)
            }
            addedContinuation.yield()
        }

        /// Ends `added` after the chunks that wait now.
        func finish() { addedContinuation.finish() }

        func next() -> PendingChunk? {
            waiting.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
    }

    @concurrent
    private func run(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                     languageOverride: @escaping @Sendable () -> String?,
                     into updates: AsyncStream<LiveUpdate>.Continuation) async {
        defer { updates.finish() }
        guard await recognizer.isAvailable() else {
            Log.meeting.notice("No Whisper live transcript: Whisper model is not installed.")
            updates.yield(.unavailable("Download the Whisper speech model in Settings for the live transcript. The full transcript still uses Whisper."))
            return
        }
        guard !Task.isCancelled else { return }

        // Load the Whisper model before emitting `.started` so the drawer stays in `.preparing`
        // instead of appearing blank while the model loads.
        let session: any LiveRemoteSession
        do {
            session = try await recognizer.loadSession()
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled {
                Log.meeting.notice("Automatic live Whisper load failed: \(error.localizedDescription)")
                updates.yield(.failed(error.localizedDescription))
            }
            return
        }
        guard !Task.isCancelled else { return }
        Log.meeting.info("Automatic live Whisper ready")
        updates.yield(.started)

        let pending = PendingChunks()

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.transcribeLoop(pending: pending, session: session,
                                          languageOverride: languageOverride, into: updates)
            }
            group.addTask {
                await withTaskGroup(of: Void.self) { collectors in
                    for (track, stream) in audio {
                        collectors.addTask {
                            await self.collect(track: track, stream: stream, into: pending)
                        }
                    }
                    for await _ in collectors {}
                }
                pending.finish()
            }
            for await _ in group {}
        }
    }

    /// A pinned language wins. Otherwise each final chunk is measured, and a draft, which covers the
    /// same audio as its final, is not. A failed detection skips its chunk without a vote.
    @concurrent
    private func transcribeLoop(pending: PendingChunks,
                                session: any LiveRemoteSession,
                                languageOverride: @escaping @Sendable () -> String?,
                                into updates: AsyncStream<LiveUpdate>.Continuation) async {
        var majority = LanguageMajority(minimumMeasured: Self.minimumMeasuredChunks)
        for await _ in pending.added {
            while let chunk = pending.next() {
                if Task.isCancelled { return }
                var heard: SampleTranscription?
                do {
                    let language: String
                    if let pinned = languageOverride() {
                        language = pinned
                    } else {
                        if chunk.isFinal { majority.add(try await session.detectLanguage(samples: chunk.samples)) }
                        language = majority.language
                    }
                    heard = try await session.transcribeLive(samples: chunk.samples, languageCode: language)
                    try Task.checkCancellation()
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                    Log.meeting.notice("Automatic live Whisper chunk failed: \(error.localizedDescription)")
                }
                if chunk.isFinal, let heard {
                    Log.meeting.info("Automatic live Whisper chunk (\(String(describing: chunk.track), privacy: .public), \(String(format: "%.1f", chunk.end - chunk.start), privacy: .public) s, lang=\(heard.languageCode ?? "unknown", privacy: .public))")
                } else if chunk.isFinal {
                    Log.meeting.info("Automatic live Whisper chunk empty (\(String(describing: chunk.track), privacy: .public), \(String(format: "%.1f", chunk.end - chunk.start), privacy: .public) s)")
                }
                // A final without text still goes out, so that `LiveTranscript` ends the draft of its audio.
                guard heard != nil || chunk.isFinal else { continue }
                let phrases = heard.map {
                    [TranscriptSegment(start: chunk.start, end: chunk.end, text: $0.text, languageCode: $0.languageCode)]
                } ?? []
                updates.yield(.result(LiveResult(track: chunk.track, start: chunk.start, end: chunk.end,
                                                 phrases: phrases, isFinal: chunk.isFinal,
                                                 finalizedThrough: chunk.isFinal ? chunk.end : chunk.start)))
            }
        }
    }

    @concurrent
    private func collect(track: MeetingTrack,
                         stream: AsyncStream<WrittenAudio>,
                         into chunks: PendingChunks) async {
        var bufferedSamples: [Float] = []
        var preRoll: [Float] = []
        var preRollStart: TimeInterval = 0
        var chunkStart: TimeInterval = 0
        var chunkEnd: TimeInterval = 0
        var lastDraftEnd: TimeInterval = 0
        var speechDuration: TimeInterval = 0
        var trailingSilence: TimeInterval = 0

        func resetBuffer() {
            bufferedSamples.removeAll(keepingCapacity: true)
            preRoll.removeAll(keepingCapacity: true)
            chunkStart = 0
            chunkEnd = 0
            lastDraftEnd = 0
            speechDuration = 0
            trailingSilence = 0
        }

        func enqueue() {
            guard speechDuration >= minFlushDuration, !bufferedSamples.isEmpty else {
                resetBuffer()
                return
            }
            let samples = bufferedSamples
            let start = chunkStart
            let end = chunkEnd
            // A sent draft means speech, and only a final ends that draft in `LiveTranscript`.
            let hasDraft = lastDraftEnd > 0
            resetBuffer()
            guard hasDraft || Self.rmsAmplitude(of: samples) >= silenceRMSThreshold * 0.5 else { return }
            chunks.add(PendingChunk(track: track, start: start, end: end, samples: samples, isFinal: true))
        }

        for await item in stream {
            if Task.isCancelled { return }
            let samples = Self.extractSamples(from: item.buffer)
            guard !samples.isEmpty else { continue }
            let rate = item.buffer.format.sampleRate > 0 ? item.buffer.format.sampleRate : Self.sampleRate
            let duration = Double(samples.count) / rate
            let level = Self.rmsAmplitude(of: samples)

            // A gap (pause/resume or dropped buffers) ends the current utterance.
            if !bufferedSamples.isEmpty, item.filePosition > chunkEnd + 0.25 {
                enqueue()
                if Task.isCancelled { return }
            }

            if level < silenceRMSThreshold {
                if bufferedSamples.isEmpty {
                    if preRoll.isEmpty { preRollStart = item.filePosition }
                    preRoll.append(contentsOf: samples)
                    if preRoll.count > Self.preRollSamples {
                        let drop = preRoll.count - Self.preRollSamples
                        preRoll.removeFirst(drop)
                        preRollStart += Double(drop) / rate
                    }
                    continue
                }
                bufferedSamples.append(contentsOf: samples)
                chunkEnd = item.filePosition + duration
                trailingSilence += duration
                if trailingSilence >= pauseGapDuration {
                    if speechDuration >= minSpeechDuration {
                        enqueue()
                    } else {
                        resetBuffer()
                    }
                }
            } else {
                if bufferedSamples.isEmpty {
                    if !preRoll.isEmpty {
                        bufferedSamples.append(contentsOf: preRoll)
                        chunkStart = preRollStart
                        preRoll.removeAll(keepingCapacity: true)
                    } else {
                        chunkStart = item.filePosition
                    }
                }
                bufferedSamples.append(contentsOf: samples)
                chunkEnd = item.filePosition + duration
                speechDuration += duration
                trailingSilence = 0
                if chunkEnd - chunkStart >= maxChunkDuration {
                    enqueue()
                } else if draftInterval > 0,
                          speechDuration >= minSpeechDuration,
                          chunkEnd - max(chunkStart, lastDraftEnd) >= draftInterval {
                    lastDraftEnd = chunkEnd
                    chunks.add(PendingChunk(track: track, start: chunkStart, end: chunkEnd,
                                            samples: bufferedSamples, isFinal: false))
                }
            }
        }

        if !Task.isCancelled {
            enqueue()
        }
    }

    static func extractSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return [] }
        if let int16 = buffer.int16ChannelData?[0] {
            let scale: Float = 1.0 / 32768.0
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                out[i] = Float(int16[i]) * scale
            }
            return out
        }
        if let float32 = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: float32, count: count))
        }
        return []
    }

    private static func rmsAmplitude(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples {
            sum += sample * sample
        }
        return sqrt(sum / Float(samples.count))
    }
}
