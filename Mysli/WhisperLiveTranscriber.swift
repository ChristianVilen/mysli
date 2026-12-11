import AVFAudio
import Foundation

/// Live transcription for `MeetingLanguage.automatic`, where Apple's fixed-locale `SpeechTranscriber`
/// cannot auto-detect languages. Never downloads a model and never writes to disk.
protocol AutomaticLiveTranscribing {
    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 languageOverride: @escaping @Sendable () -> String?) -> AsyncStream<LiveUpdate>
}

extension AutomaticLiveTranscribing {
    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>]) -> AsyncStream<LiveUpdate> {
        updates(audio: audio, languageOverride: { nil })
    }
}

/// Rolling on-device Whisper live transcriber for `MeetingLanguage.automatic`.
/// Preloads the already-installed Whisper model while in `.preparing`, buffers non-silent speech
/// per track in memory without blocking audio capture during inference, and emits final
/// `LiveResult` chunks with detected (or user-overridden) language codes.
struct WhisperLiveTranscriber: AutomaticLiveTranscribing {
    static let sampleRate: Double = 16_000
    static let defaultSilencePeakThreshold: Float = 0.002
    /// Bounded pending chunk queue so slow inference never stalls `LiveAudioFeed`.
    static let pendingChunkCapacity = 8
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

    private struct PendingChunk: Sendable {
        let track: MeetingTrack
        let start: TimeInterval
        let end: TimeInterval
        let samples: [Float]
        let isFinal: Bool
    }

    @concurrent
    private func run(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                     languageOverride: @escaping @Sendable () -> String?,
                     into updates: AsyncStream<LiveUpdate>.Continuation) async {
        defer { updates.finish() }
        guard await recognizer.isAvailable() else {
            Log.meeting.notice("No Automatic live transcript: Whisper model is not installed.")
            updates.yield(.unavailable("Download the Whisper speech model in Settings for Automatic live transcript. The full transcript still uses Whisper."))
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

        let (chunks, chunkContinuation) = AsyncStream.makeStream(
            of: PendingChunk.self,
            bufferingPolicy: .bufferingNewest(Self.pendingChunkCapacity)
        )

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.transcribeLoop(chunks: chunks, session: session,
                                          languageOverride: languageOverride, into: updates)
            }
            group.addTask {
                await withTaskGroup(of: Void.self) { collectors in
                    for (track, stream) in audio {
                        collectors.addTask {
                            await self.collect(track: track, stream: stream, into: chunkContinuation)
                        }
                    }
                    for await _ in collectors {}
                }
                chunkContinuation.finish()
            }
            for await _ in group {}
        }
    }

    @concurrent
    private func transcribeLoop(chunks: AsyncStream<PendingChunk>,
                                session: any LiveRemoteSession,
                                languageOverride: @escaping @Sendable () -> String?,
                                into updates: AsyncStream<LiveUpdate>.Continuation) async {
        for await chunk in chunks {
            if Task.isCancelled { return }
            do {
                guard let heard = try await session.transcribeLive(samples: chunk.samples,
                                                                   languageCode: languageOverride()) else {
                    if chunk.isFinal {
                        Log.meeting.info("Automatic live Whisper chunk empty (\(String(describing: chunk.track), privacy: .public), \(String(format: "%.1f", chunk.end - chunk.start), privacy: .public) s)")
                    }
                    continue
                }
                try Task.checkCancellation()
                if chunk.isFinal {
                    Log.meeting.info("Automatic live Whisper chunk (\(String(describing: chunk.track), privacy: .public), \(String(format: "%.1f", chunk.end - chunk.start), privacy: .public) s, lang=\(heard.languageCode ?? "unknown", privacy: .public))")
                }
                let segment = TranscriptSegment(start: chunk.start, end: chunk.end,
                                                text: heard.text, languageCode: heard.languageCode)
                updates.yield(.result(LiveResult(track: chunk.track, start: chunk.start, end: chunk.end,
                                                 phrases: [segment], isFinal: chunk.isFinal,
                                                 finalizedThrough: chunk.isFinal ? chunk.end : chunk.start)))
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    Log.meeting.notice("Automatic live Whisper chunk failed: \(error.localizedDescription)")
                }
            }
        }
    }

    @concurrent
    private func collect(track: MeetingTrack,
                         stream: AsyncStream<WrittenAudio>,
                         into chunks: AsyncStream<PendingChunk>.Continuation) async {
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
            resetBuffer()
            guard Self.rmsAmplitude(of: samples) >= silenceRMSThreshold * 0.5 else { return }
            chunks.yield(PendingChunk(track: track, start: start, end: end, samples: samples, isFinal: true))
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
                    chunks.yield(PendingChunk(track: track, start: chunkStart, end: chunkEnd,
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
