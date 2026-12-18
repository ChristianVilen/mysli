import Accelerate
import Foundation

/// A contiguous chunk of 16 kHz mono Int16 microphone audio after echo cancellation,
/// tagged with its exact 16 kHz file sample position.
struct CleanedAudioChunk: Equatable {
    let startSample: Int64
    var samples: [Int16]
}

/// Cumulative privacy-safe diagnostics for one recording's echo cancellation pass.
struct EchoCancellationStats: Equatable, Sendable {
    let processedFrames: Int
    let activeFrames: Int
    let bypassFrames: Int
    let lookaheadFallbacks: Int
    let passthroughChunks: Int
    let delayShifts: Int
    let finalCoarseDelaySamples: Int
    let maxAbsCoarseDelaySamples: Int
    let activeInputEnergy: Double
    let activeOutputEnergy: Double

    var processedSeconds: Double {
        Double(processedFrames * MeetingEchoCanceller.frameSize) / Double(MeetingEchoCanceller.sampleRate)
    }

    var activeSeconds: Double {
        Double(activeFrames * MeetingEchoCanceller.frameSize) / Double(MeetingEchoCanceller.sampleRate)
    }

    var bypassSeconds: Double {
        Double(bypassFrames * MeetingEchoCanceller.frameSize) / Double(MeetingEchoCanceller.sampleRate)
    }

    var stateLabel: String {
        if processedFrames == 0 { return "inactive" }
        return activeFrames > 0 ? "active" : "bypass"
    }

    /// Net attenuation (dB, positive means reduction) across active AEC frames, or nil when inactive/silent.
    var activeAttenuationDB: Double? {
        guard activeFrames > 0, activeInputEnergy > 0 else { return nil }
        return 10.0 * log10(activeInputEnergy / max(activeOutputEnergy, 1.0))
    }

    var finalCoarseDelayMilliseconds: Int {
        Int((Double(finalCoarseDelaySamples) * 1000.0 / Double(MeetingEchoCanceller.sampleRate)).rounded())
    }

    var maxCoarseDelayMilliseconds: Int {
        Int((Double(maxAbsCoarseDelaySamples) * 1000.0 / Double(MeetingEchoCanceller.sampleRate)).rounded())
    }

    var logLine: LogMessage {
        let processed = String(format: "%.1f", processedSeconds)
        let active = String(format: "%.1f", activeSeconds)
        let bypass = String(format: "%.1f", bypassSeconds)
        let attenuation = activeAttenuationDB.map { String(format: "%.1f dB", $0) } ?? "n/a"
        return "Echo cancellation at Stop: state=\(stateLabel, privacy: .public), processed=\(processed, privacy: .public) s, active=\(active, privacy: .public) s, bypass=\(bypass, privacy: .public) s, attenuation=\(attenuation, privacy: .public), finalDelay=\(finalCoarseDelayMilliseconds) ms, maxDelay=\(maxCoarseDelayMilliseconds) ms, delayShifts=\(delayShifts), fallbacks=\(lookaheadFallbacks + passthroughChunks)"
    }
}

/// Coordinates stream alignment, coarse acoustic delay estimation, and SpeexDSP echo cancellation
/// for one meeting recording on `ScreenCaptureRecording.queue`.
///
/// Both tracks share `RecordingClock`, so samples are indexed by their 16 kHz file sample position.
/// System audio is written zero-latency elsewhere and copied here as the reference; microphone
/// audio is buffered by at most `maxLookaheadSamples` (~50 ms, plus any negative coarse-delay
/// lookahead) when microphone delivery runs ahead of system delivery, and flushed cleanly on
/// pause, stop, or interruption.
final class MeetingEchoCanceller {
    static let sampleRate = SpeexEchoCanceller.sampleRate
    static let frameSize = SpeexEchoCanceller.frameSize
    /// Bounded lookahead window (~50 ms) when mic delivery runs ahead of system delivery.
    static let maxLookaheadSamples = 800
    /// Places the direct-path echo peak ~20 ms into the 250 ms adaptive filter, leaving headroom
    /// for jitter and ~230 ms of room reverberation tail.
    static let targetFilterHeadroom = 320
    /// Supports slight negative timestamp skew (-30 ms) up to external/Bluetooth speakers (+600 ms).
    static let minCoarseDelay = -480
    static let maxCoarseDelay = 9_600
    /// How often (in active mic samples) to run GCC-PHAT coarse delay estimation (250 ms).
    static let delayCheckIntervalSamples = 4_000
    /// Flush a stranded < 10 ms mic remainder only when system audio is >= 1 s ahead (mic stalled).
    private static let stalePartialFlushGapSamples: Int64 = 16_000
    /// Confirming checks must be separated by at least 750 ms so two 75%-overlapping 1 s windows
    /// cannot self-confirm a single transient double-talk or noise peak.
    private static let candidateMinSeparationSamples: Int64 = 12_000
    /// Unconfirmed delay-change candidates expire after 3 s so unrelated noise spikes cannot pair.
    private static let candidateExpirySamples: Int64 = 48_000

    private static let initialLockMinRelative = 0
    private static let initialLockMaxRelative = 960
    private static let lockedMinRelative = 48
    private static let lockedMaxRelative = 1_600
    private static let candidateAgreementTolerance = 80
    /// Only an unmistakable single-window echo peak locks immediately; moderate peaks require a
    /// separated confirming check.
    private static let singleShotLockPSR: Float = 14.0

    private let speex = SpeexEchoCanceller()
    private let delayEstimator = CoarseDelayEstimator()
    private var systemRing = TimelineSampleRing(capacity: 32_768)
    private var micHistoryRing = TimelineSampleRing(capacity: 32_768)

    private var pendingMic: [Int16] = []
    private var pendingMicHead = 0
    private var pendingMicStartSample: Int64 = 0
    private var lastMicEndSample: Int64?
    private var activeRun: Int?

    private var referenceScratch = [Int16](repeating: 0, count: frameSize)
    private var micWindowFloat = [Float](repeating: 0, count: CoarseDelayEstimator.windowLength)
    private var refWindowFloat = [Float](repeating: 0, count: CoarseDelayEstimator.windowLength)

    private var samplesSinceDelayCheck = 0
    private var hasLockedDelay = false
    private var pendingDelayCandidate: (lag: Int, atSample: Int64)?

    private(set) var coarseDelaySamples: Int = 0
    private(set) var lastEstimatedDelaySamples: Int?
    private(set) var lastDelayConfidence: Float = 0

    private var lookaheadFallbacks = 0
    private var passthroughChunks = 0
    private var delayShifts = 0
    private var maxAbsCoarseDelaySamples = 0

    var isBypassing: Bool { speex.isBypassing }

    var stats: EchoCancellationStats {
        let active = speex.activeFrames
        let bypass = speex.bypassFrames
        return EchoCancellationStats(
            processedFrames: active + bypass,
            activeFrames: active,
            bypassFrames: bypass,
            lookaheadFallbacks: lookaheadFallbacks,
            passthroughChunks: passthroughChunks,
            delayShifts: delayShifts,
            finalCoarseDelaySamples: coarseDelaySamples,
            maxAbsCoarseDelaySamples: maxAbsCoarseDelaySamples,
            activeInputEnergy: speex.activeInputEnergy,
            activeOutputEnergy: speex.activeOutputEnergy
        )
    }

    private var pendingMicCount: Int { pendingMic.count - pendingMicHead }
    private var pendingMicEndSample: Int64 { pendingMicStartSample + Int64(pendingMicCount) }

    /// Feeds converted 16 kHz mono Int16 system samples into the reference ring buffer and drains
    /// any buffered microphone frames that are now aligned.
    func feedSystem(_ samples: UnsafeBufferPointer<Int16>, at startSample: Int64, run: Int) -> [CleanedAudioChunk] {
        guard !samples.isEmpty else { return [] }
        var output: [CleanedAudioChunk] = []
        if let currentRun = activeRun {
            if run < currentRun { return [] }
            if run > currentRun {
                output.append(contentsOf: flush())
                resetStateForNewRun(run)
            }
        } else {
            activeRun = run
        }

        systemRing.write(samples, at: startSample)
        drainReadyMicFrames(into: &output)
        return Self.coalesce(output)
    }

    /// Convenience overload for Swift arrays (used by tests and offline benchmarks).
    func feedSystem(_ samples: [Int16], at startSample: Int64, run: Int = 0) -> [CleanedAudioChunk] {
        samples.withUnsafeBufferPointer { feedSystem($0, at: startSample, run: run) }
    }

    /// Feeds converted 16 kHz mono Int16 microphone samples and returns any echo-cancelled chunks
    /// ready to write to disk and forward to live consumers.
    func feedMicrophone(_ samples: UnsafeBufferPointer<Int16>, at startSample: Int64, run: Int) -> [CleanedAudioChunk] {
        guard !samples.isEmpty else { return [] }
        var output: [CleanedAudioChunk] = []
        if let currentRun = activeRun {
            if run < currentRun {
                passthroughChunks += 1
                return [CleanedAudioChunk(startSample: startSample, samples: Array(samples))]
            }
            if run > currentRun {
                output.append(contentsOf: flush())
                resetStateForNewRun(run)
            }
        } else {
            activeRun = run
        }

        var effectiveStart = startSample
        var effectiveOffset = 0
        if let lastEnd = lastMicEndSample {
            if effectiveStart < lastEnd {
                // Never emit overlapping duplicate sample positions.
                let overlap = Int(min(Int64(samples.count), lastEnd - effectiveStart))
                effectiveOffset = overlap
                effectiveStart += Int64(overlap)
                guard effectiveOffset < samples.count else { return Self.coalesce(output) }
            } else if effectiveStart > lastEnd {
                // A real gap (> 50 ms) opened on the microphone track; flush prior audio and reset
                // the adaptive filter so pre-gap far-end history never bleeds across the gap.
                output.append(contentsOf: flushPendingMic(forceAll: true))
                speex.resetAdaptiveFilter()
            }
        }

        let effectiveCount = samples.count - effectiveOffset
        let effectiveSlice = UnsafeBufferPointer(start: samples.baseAddress!.advanced(by: effectiveOffset),
                                                 count: effectiveCount)

        if pendingMicCount == 0 {
            pendingMic.removeAll(keepingCapacity: true)
            pendingMicHead = 0
            pendingMicStartSample = effectiveStart
        }
        pendingMic.append(contentsOf: effectiveSlice)
        micHistoryRing.write(effectiveSlice, at: effectiveStart)
        lastMicEndSample = effectiveStart + Int64(effectiveCount)

        drainReadyMicFrames(into: &output)
        return Self.coalesce(output)
    }

    /// Convenience overload for Swift arrays (used by tests and offline benchmarks).
    func feedMicrophone(_ samples: [Int16], at startSample: Int64, run: Int = 0) -> [CleanedAudioChunk] {
        samples.withUnsafeBufferPointer { feedMicrophone($0, at: startSample, run: run) }
    }

    /// Flushes and resets state for `run` if it is still the active run.
    /// A late pause/drain event from an older run never clobbers a newer run's reference buffer.
    func finishRun(_ run: Int) -> [CleanedAudioChunk] {
        guard activeRun == run else { return [] }
        let flushed = flush()
        reset()
        return flushed
    }

    /// Flushes every remaining buffered microphone sample (including the 1-frame WOLA overlap
    /// tail and any partial < 10 ms remainder) so pause, stop, or interruption loses zero audio.
    func flush() -> [CleanedAudioChunk] {
        let chunks = flushPendingMic(forceAll: true)
        return Self.coalesce(chunks)
    }

    /// Resets filter weights, overlap state, alignment buffers, and delay tracking cleanly across
    /// pause/resume or microphone format-change boundaries.
    func reset() {
        speex.reset()
        systemRing.reset()
        micHistoryRing.reset()
        pendingMic.removeAll(keepingCapacity: true)
        pendingMicHead = 0
        pendingMicStartSample = 0
        lastMicEndSample = nil
        activeRun = nil
        samplesSinceDelayCheck = 0
        hasLockedDelay = false
        pendingDelayCandidate = nil
        coarseDelaySamples = 0
        lastEstimatedDelaySamples = nil
        lastDelayConfidence = 0
    }

    private func resetStateForNewRun(_ run: Int) {
        reset()
        activeRun = run
    }

    private func drainReadyMicFrames(into output: inout [CleanedAudioChunk]) {
        while pendingMicCount >= Self.frameSize {
            let micStart = pendingMicStartSample
            if samplesSinceDelayCheck >= Self.delayCheckIntervalSamples {
                samplesSinceDelayCheck = 0
                maybeUpdateCoarseDelay(upTo: micStart + Int64(Self.frameSize), flushingInto: &output)
            }

            let neededRefEnd = micStart - Int64(coarseDelaySamples) + Int64(Self.frameSize)
            let referenceReady = systemRing.hasWritten && systemRing.endSample >= neededRefEnd
            let lookaheadLimit = Self.maxLookaheadSamples + max(0, -coarseDelaySamples)
            let lookaheadExceeded = pendingMicCount > lookaheadLimit
            guard referenceReady || lookaheadExceeded else { break }
            if !referenceReady { lookaheadFallbacks += 1 }

            let emitted = processNextMicFrame()
            output.append(contentsOf: emitted)
            samplesSinceDelayCheck += Self.frameSize
        }

        // If a short (< 10 ms) mic remainder sits far behind a much later system buffer (e.g.
        // ScreenCaptureKit started system audio seconds after mic and mic stopped arriving),
        // flush it cleanly instead of holding it until stop.
        if pendingMicCount > 0 && pendingMicCount < Self.frameSize,
           systemRing.hasWritten,
           systemRing.endSample > pendingMicEndSample + Self.stalePartialFlushGapSamples {
            output.append(contentsOf: flushPendingMic(forceAll: true))
        }

        compactPendingMicIfNeeded()
    }

    private func flushPendingMic(forceAll: Bool) -> [CleanedAudioChunk] {
        var output: [CleanedAudioChunk] = []
        while pendingMicCount >= Self.frameSize {
            output.append(contentsOf: processNextMicFrame())
        }
        if let tail = speex.flush() {
            output.append(CleanedAudioChunk(startSample: tail.startSample, samples: tail.samples))
        }
        if forceAll && pendingMicCount > 0 {
            let remainder = Array(pendingMic[pendingMicHead...])
            output.append(CleanedAudioChunk(startSample: pendingMicStartSample, samples: remainder))
            pendingMic.removeAll(keepingCapacity: true)
            pendingMicHead = 0
            pendingMicStartSample = 0
        } else {
            compactPendingMicIfNeeded()
        }
        return output
    }

    private func processNextMicFrame() -> [CleanedAudioChunk] {
        var emitted: [CleanedAudioChunk] = []
        let micStart = pendingMicStartSample

        let refStart = micStart - Int64(coarseDelaySamples)
        systemRing.read(range: refStart..<(refStart + Int64(Self.frameSize)), into: &referenceScratch)

        let micSlice = pendingMic[pendingMicHead..<(pendingMicHead + Self.frameSize)]
        let refSlice = referenceScratch[0..<Self.frameSize]
        let frames = speex.process(mic: micSlice, reference: refSlice, startSample: micStart)
        for frame in frames {
            emitted.append(CleanedAudioChunk(startSample: frame.startSample, samples: frame.samples))
        }

        pendingMicHead += Self.frameSize
        pendingMicStartSample += Int64(Self.frameSize)
        return emitted
    }

    private func maybeUpdateCoarseDelay(upTo windowEnd: Int64, flushingInto output: inout [CleanedAudioChunk]) {
        guard systemRing.hasWritten && micHistoryRing.hasWritten else { return }
        let availableStart = micHistoryRing.startSample
        let clampedEnd = min(windowEnd, micHistoryRing.endSample)
        let windowCount = Int(min(Int64(CoarseDelayEstimator.windowLength), clampedEnd - availableStart))
        guard windowCount >= CoarseDelayEstimator.minimumWindowSamples else { return }

        let windowStart = clampedEnd - Int64(windowCount)
        // Skip estimation if system audio has no samples overlapping the read window.
        guard systemRing.endSample > windowStart else { return }

        if let candidate = pendingDelayCandidate,
           clampedEnd - candidate.atSample > Self.candidateExpirySamples {
            pendingDelayCandidate = nil
        }

        micHistoryRing.readFloats(range: windowStart..<clampedEnd, into: &micWindowFloat)
        systemRing.readFloats(range: windowStart..<clampedEnd, into: &refWindowFloat)

        guard let estimate = delayEstimator.estimate(mic: micWindowFloat, reference: refWindowFloat, count: windowCount) else {
            return
        }

        lastEstimatedDelaySamples = estimate.lagSamples
        lastDelayConfidence = estimate.peakToSidelobeRatio

        let relative = estimate.lagSamples - coarseDelaySamples
        // Only shift coarse delay negative when the acoustic lag itself is negative; for small
        // positive lags (0..20 ms), coarseDelay = 0 keeps the filter causal without needing
        // future system samples.
        let rawDesired = estimate.lagSamples - Self.targetFilterHeadroom
        let floorDelay = estimate.lagSamples >= 0 ? 0 : Self.minCoarseDelay
        let desiredCoarse = min(Self.maxCoarseDelay, max(floorDelay, rawDesired))

        if !hasLockedDelay {
            if coarseDelaySamples == 0 && (Self.initialLockMinRelative...Self.initialLockMaxRelative).contains(estimate.lagSamples) {
                hasLockedDelay = true
                pendingDelayCandidate = nil
                return
            }
            if estimate.peakToSidelobeRatio >= Self.singleShotLockPSR {
                applyCoarseDelay(desiredCoarse, flushingInto: &output)
                hasLockedDelay = true
                pendingDelayCandidate = nil
            } else if let candidate = pendingDelayCandidate,
                      abs(candidate.lag - estimate.lagSamples) <= Self.candidateAgreementTolerance {
                if clampedEnd - candidate.atSample >= Self.candidateMinSeparationSamples {
                    applyCoarseDelay(desiredCoarse, flushingInto: &output)
                    hasLockedDelay = true
                    pendingDelayCandidate = nil
                }
            } else {
                pendingDelayCandidate = (lag: estimate.lagSamples, atSample: clampedEnd)
            }
            return
        }

        if (Self.lockedMinRelative...Self.lockedMaxRelative).contains(relative) {
            pendingDelayCandidate = nil
            return
        }

        if let candidate = pendingDelayCandidate,
           abs(candidate.lag - estimate.lagSamples) <= Self.candidateAgreementTolerance {
            if clampedEnd - candidate.atSample >= Self.candidateMinSeparationSamples {
                applyCoarseDelay(desiredCoarse, flushingInto: &output)
                pendingDelayCandidate = nil
            }
        } else {
            pendingDelayCandidate = (lag: estimate.lagSamples, atSample: clampedEnd)
        }
    }

    private func applyCoarseDelay(_ newDelay: Int, flushingInto output: inout [CleanedAudioChunk]) {
        guard newDelay != coarseDelaySamples else { return }
        if let tail = speex.flush() {
            output.append(CleanedAudioChunk(startSample: tail.startSample, samples: tail.samples))
        }
        speex.resetAdaptiveFilter()
        coarseDelaySamples = newDelay
        delayShifts += 1
        maxAbsCoarseDelaySamples = max(maxAbsCoarseDelaySamples, abs(newDelay))
    }

    private func compactPendingMicIfNeeded() {
        if pendingMicHead == pendingMic.count {
            pendingMic.removeAll(keepingCapacity: true)
            pendingMicHead = 0
        } else if pendingMicHead >= 4_096 {
            pendingMic.removeFirst(pendingMicHead)
            pendingMicHead = 0
        }
    }

    private static func coalesce(_ chunks: [CleanedAudioChunk]) -> [CleanedAudioChunk] {
        var merged: [CleanedAudioChunk] = []
        merged.reserveCapacity(chunks.count)
        for chunk in chunks where !chunk.samples.isEmpty {
            if let last = merged.last, last.startSample + Int64(last.samples.count) == chunk.startSample {
                merged[merged.count - 1].samples.append(contentsOf: chunk.samples)
            } else {
                merged.append(chunk)
            }
        }
        return merged
    }
}

/// Power-of-2 ring buffer of Int16 samples addressed by 16 kHz `Int64` timeline sample positions.
/// Reads outside `[startSample ..< endSample]` return zeros, which handles sparse ScreenCaptureKit
/// `.audio` silence gaps automatically.
struct TimelineSampleRing {
    let capacity: Int
    private let mask: Int
    private var storage: [Int16]
    private(set) var startSample: Int64 = 0
    private(set) var endSample: Int64 = 0
    private(set) var hasWritten = false

    init(capacity: Int) {
        precondition(capacity > 0 && (capacity & (capacity - 1)) == 0, "capacity must be a power of 2")
        self.capacity = capacity
        self.mask = capacity - 1
        self.storage = [Int16](repeating: 0, count: capacity)
    }

    mutating func reset() {
        storage.withUnsafeMutableBufferPointer { buf in
            _ = memset(buf.baseAddress!, 0, buf.count * MemoryLayout<Int16>.size)
        }
        startSample = 0
        endSample = 0
        hasWritten = false
    }

    mutating func write(_ samples: UnsafeBufferPointer<Int16>, at position: Int64) {
        let count = samples.count
        guard count > 0 else { return }

        if !hasWritten {
            hasWritten = true
            startSample = position
            endSample = position
        }

        if position > endSample {
            let gap = position - endSample
            if gap >= Int64(capacity) {
                storage.withUnsafeMutableBufferPointer { buf in
                    _ = memset(buf.baseAddress!, 0, buf.count * MemoryLayout<Int16>.size)
                }
                startSample = position
                endSample = position
            } else {
                zeroFill(from: endSample, count: Int(gap))
                endSample = position
                startSample = max(startSample, endSample - Int64(capacity))
            }
        }

        let writeEnd = position + Int64(count)
        let newEnd = max(endSample, writeEnd)
        let minRetainedStart = newEnd - Int64(capacity)
        let newStart: Int64
        if position < startSample {
            let extendedStart = max(position, minRetainedStart)
            if writeEnd < startSample && extendedStart < startSample {
                let gapStart = max(writeEnd, extendedStart)
                if gapStart < startSample {
                    zeroFill(from: gapStart, count: Int(startSample - gapStart))
                }
            }
            newStart = extendedStart
        } else {
            newStart = max(startSample, minRetainedStart)
        }

        // Only copy the suffix that lands inside the retained window `[newStart ..< newEnd]`.
        let effectiveStart = max(position, newStart)
        if effectiveStart < writeEnd {
            let srcOffset = Int(effectiveStart - position)
            let copyCount = Int(writeEnd - effectiveStart)
            copyIn(from: samples.baseAddress!.advanced(by: srcOffset), count: copyCount, at: effectiveStart)
        }

        endSample = newEnd
        startSample = min(newStart, endSample)
    }

    func read(range: Range<Int64>, into dest: inout [Int16]) {
        let count = Int(range.upperBound - range.lowerBound)
        guard count > 0 else { return }
        if dest.count < count { dest = [Int16](repeating: 0, count: count) }

        dest.withUnsafeMutableBufferPointer { dst in
            _ = memset(dst.baseAddress!, 0, count * MemoryLayout<Int16>.size)
            guard hasWritten else { return }
            let overlapStart = max(range.lowerBound, startSample)
            let overlapEnd = min(range.upperBound, endSample)
            guard overlapStart < overlapEnd else { return }

            let dstOffset = Int(overlapStart - range.lowerBound)
            let total = Int(overlapEnd - overlapStart)
            let ringStart = ringIndex(overlapStart)
            let firstPart = min(total, capacity - ringStart)
            storage.withUnsafeBufferPointer { src in
                _ = memcpy(dst.baseAddress!.advanced(by: dstOffset),
                           src.baseAddress!.advanced(by: ringStart),
                           firstPart * MemoryLayout<Int16>.size)
                let secondPart = total - firstPart
                if secondPart > 0 {
                    _ = memcpy(dst.baseAddress!.advanced(by: dstOffset + firstPart),
                               src.baseAddress!,
                               secondPart * MemoryLayout<Int16>.size)
                }
            }
        }
    }

    func readFloats(range: Range<Int64>, into dest: inout [Float]) {
        let count = Int(range.upperBound - range.lowerBound)
        guard count > 0 else { return }
        if dest.count < count { dest = [Float](repeating: 0, count: count) }

        dest.withUnsafeMutableBufferPointer { dst in
            _ = memset(dst.baseAddress!, 0, count * MemoryLayout<Float>.size)
            guard hasWritten else { return }
            let overlapStart = max(range.lowerBound, startSample)
            let overlapEnd = min(range.upperBound, endSample)
            guard overlapStart < overlapEnd else { return }

            let dstOffset = Int(overlapStart - range.lowerBound)
            let total = Int(overlapEnd - overlapStart)
            let ringStart = ringIndex(overlapStart)
            let firstPart = min(total, capacity - ringStart)
            storage.withUnsafeBufferPointer { src in
                vDSP_vflt16(src.baseAddress!.advanced(by: ringStart), 1,
                            dst.baseAddress!.advanced(by: dstOffset), 1,
                            vDSP_Length(firstPart))
                let secondPart = total - firstPart
                if secondPart > 0 {
                    vDSP_vflt16(src.baseAddress!, 1,
                                dst.baseAddress!.advanced(by: dstOffset + firstPart), 1,
                                vDSP_Length(secondPart))
                }
            }
        }
    }

    private mutating func zeroFill(from start: Int64, count: Int) {
        let ringStart = ringIndex(start)
        let firstPart = min(count, capacity - ringStart)
        storage.withUnsafeMutableBufferPointer { buf in
            _ = memset(buf.baseAddress!.advanced(by: ringStart), 0, firstPart * MemoryLayout<Int16>.size)
            let secondPart = count - firstPart
            if secondPart > 0 {
                _ = memset(buf.baseAddress!, 0, secondPart * MemoryLayout<Int16>.size)
            }
        }
    }

    private mutating func copyIn(from src: UnsafePointer<Int16>, count: Int, at start: Int64) {
        let ringStart = ringIndex(start)
        let firstPart = min(count, capacity - ringStart)
        storage.withUnsafeMutableBufferPointer { buf in
            _ = memcpy(buf.baseAddress!.advanced(by: ringStart), src, firstPart * MemoryLayout<Int16>.size)
            let secondPart = count - firstPart
            if secondPart > 0 {
                _ = memcpy(buf.baseAddress!, src.advanced(by: firstPart), secondPart * MemoryLayout<Int16>.size)
            }
        }
    }

    private func ringIndex(_ sample: Int64) -> Int {
        Int(sample & Int64(mask))
    }
}

/// Estimates coarse speaker-to-microphone delay via regularized speech-band GCC-PHAT.
///
/// Sign convention: a positive `lagSamples` means the microphone signal lags the system reference
/// (`mic[n] ≈ alpha * reference[n - lagSamples]`), which is the normal physical speaker-to-mic path.
/// Magnitude-based peak picking handles both normal and 180°-inverted polarity speaker/DAC paths.
final class CoarseDelayEstimator {
    struct Estimate: Equatable {
        let lagSamples: Int
        let peakToSidelobeRatio: Float
    }

    static let sampleRate = 16_000
    static let windowLength = 16_384
    static let minimumWindowSamples = 4_000
    static let minimumOverlapSamples = 2_000
    static let fftLength = 32_768
    static let log2n: vDSP_Length = 15
    static let halfFFTLength = fftLength / 2

    static let minLag = -640
    static let maxLag = 9_600
    /// Minimum RMS (in Int16 amplitude units, ~-47 dBFS) on both streams to attempt delay estimation.
    static let minimumSignalRMS: Float = 150
    /// Minimum peak-to-sidelobe z-score to accept an acoustic echo peak (rejects headphones/noise).
    static let minimumPSR: Float = 6.5

    private static let minSpeechBin = Int((120.0 * Double(fftLength) / Double(sampleRate)).rounded(.up))
    private static let maxSpeechBin = Int((6_500.0 * Double(fftLength) / Double(sampleRate)).rounded(.down))
    private static let peakExclusionRadius = 32

    private let fftSetup: FFTSetup
    private var micReal = [Float](repeating: 0, count: halfFFTLength)
    private var micImag = [Float](repeating: 0, count: halfFFTLength)
    private var refReal = [Float](repeating: 0, count: halfFFTLength)
    private var refImag = [Float](repeating: 0, count: halfFFTLength)
    private var crossReal = [Float](repeating: 0, count: halfFFTLength)
    private var crossImag = [Float](repeating: 0, count: halfFFTLength)
    private var magnitude = [Float](repeating: 0, count: halfFFTLength)
    private var denominator = [Float](repeating: 0, count: halfFFTLength)
    private var correlation = [Float](repeating: 0, count: fftLength)

    init() {
        guard let setup = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("vDSP_create_fftsetup failed")
        }
        fftSetup = setup
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// Computes regularized GCC-PHAT between aligned `mic[0..<count]` and `reference[0..<count]`.
    func estimate(mic: [Float], reference: [Float], count: Int) -> Estimate? {
        guard count >= Self.minimumWindowSamples, count <= Self.windowLength,
              mic.count >= count, reference.count >= count else {
            return nil
        }

        var micRMS: Float = 0
        var refRMS: Float = 0
        vDSP_rmsqv(mic, 1, &micRMS, vDSP_Length(count))
        vDSP_rmsqv(reference, 1, &refRMS, vDSP_Length(count))
        guard micRMS >= Self.minimumSignalRMS && refRMS >= Self.minimumSignalRMS else {
            return nil
        }

        packAndForwardFFT(input: mic, count: count, real: &micReal, imag: &micImag)
        packAndForwardFFT(input: reference, count: count, real: &refReal, imag: &refImag)

        let halfN = Self.halfFFTLength
        let minBin = Self.minSpeechBin
        let maxBin = Self.maxSpeechBin
        let bandCount = maxBin - minBin + 1

        var meanMag: Float = 0
        refReal.withUnsafeMutableBufferPointer { refR in
            refImag.withUnsafeMutableBufferPointer { refI in
                micReal.withUnsafeMutableBufferPointer { micR in
                    micImag.withUnsafeMutableBufferPointer { micI in
                        crossReal.withUnsafeMutableBufferPointer { crossR in
                            crossImag.withUnsafeMutableBufferPointer { crossI in
                                var refSplit = DSPSplitComplex(realp: refR.baseAddress!, imagp: refI.baseAddress!)
                                var micSplit = DSPSplitComplex(realp: micR.baseAddress!, imagp: micI.baseAddress!)
                                var crossSplit = DSPSplitComplex(realp: crossR.baseAddress!, imagp: crossI.baseAddress!)

                                // Conjugate = -1 computes conj(refSplit) * micSplit = M(k) * conj(S(k)),
                                // placing delay d (mic[n] = ref[n - d]) at positive lag +d.
                                vDSP_zvmul(&refSplit, 1, &micSplit, 1, &crossSplit, 1, vDSP_Length(halfN), -1)

                                // Zero bins outside the speech band (including DC and Nyquist at bin 0).
                                _ = memset(crossR.baseAddress!, 0, minBin * MemoryLayout<Float>.size)
                                _ = memset(crossI.baseAddress!, 0, minBin * MemoryLayout<Float>.size)
                                let highStart = maxBin + 1
                                let highCount = halfN - highStart
                                if highCount > 0 {
                                    _ = memset(crossR.baseAddress!.advanced(by: highStart), 0, highCount * MemoryLayout<Float>.size)
                                    _ = memset(crossI.baseAddress!.advanced(by: highStart), 0, highCount * MemoryLayout<Float>.size)
                                }

                                var bandSplit = DSPSplitComplex(
                                    realp: crossR.baseAddress!.advanced(by: minBin),
                                    imagp: crossI.baseAddress!.advanced(by: minBin)
                                )
                                magnitude.withUnsafeMutableBufferPointer { mag in
                                    denominator.withUnsafeMutableBufferPointer { denom in
                                        let magPtr = mag.baseAddress!.advanced(by: minBin)
                                        let denomPtr = denom.baseAddress!.advanced(by: minBin)
                                        vDSP_zvabs(&bandSplit, 1, magPtr, 1, vDSP_Length(bandCount))
                                        vDSP_meanv(magPtr, 1, &meanMag, vDSP_Length(bandCount))
                                        guard meanMag > 1e-6 else { return }

                                        var eps = max(meanMag * 0.02, 1e-6)
                                        vDSP_vsadd(magPtr, 1, &eps, denomPtr, 1, vDSP_Length(bandCount))
                                        vDSP_vdiv(denomPtr, 1, bandSplit.realp, 1, bandSplit.realp, 1, vDSP_Length(bandCount))
                                        vDSP_vdiv(denomPtr, 1, bandSplit.imagp, 1, bandSplit.imagp, 1, vDSP_Length(bandCount))
                                    }
                                }

                                guard meanMag > 1e-6 else { return }

                                vDSP_fft_zrip(fftSetup, &crossSplit, 1, Self.log2n, FFTDirection(kFFTDirection_Inverse))
                                correlation.withUnsafeMutableBufferPointer { out in
                                    out.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexOut in
                                        vDSP_ztoc(&crossSplit, 1, complexOut, 2, vDSP_Length(halfN))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        guard meanMag > 1e-6 else { return nil }
        return extractPeak(windowCount: count)
    }

    private func packAndForwardFFT(input: [Float], count: Int, real: inout [Float], imag: inout [Float]) {
        let halfN = Self.halfFFTLength
        real.withUnsafeMutableBufferPointer { rBuf in
            imag.withUnsafeMutableBufferPointer { iBuf in
                _ = memset(rBuf.baseAddress!, 0, halfN * MemoryLayout<Float>.size)
                _ = memset(iBuf.baseAddress!, 0, halfN * MemoryLayout<Float>.size)

                let pairs = count / 2
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                input.withUnsafeBufferPointer { src in
                    src.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: pairs) { complexSrc in
                        vDSP_ctoz(complexSrc, 2, &split, 1, vDSP_Length(pairs))
                    }
                    if count % 2 == 1 {
                        rBuf[pairs] = src[count - 1]
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2n, FFTDirection(kFFTDirection_Forward))
            }
        }
    }

    private func extractPeak(windowCount: Int) -> Estimate? {
        let n = Self.fftLength
        // Never search lags with less than `minimumOverlapSamples` of actual linear overlap.
        let maxSearchable = max(0, windowCount - Self.minimumOverlapSamples)
        let effectiveMaxLag = min(Self.maxLag, maxSearchable)
        let effectiveMinLag = max(Self.minLag, -maxSearchable)
        guard effectiveMinLag <= effectiveMaxLag else { return nil }

        let posCount = effectiveMaxLag + 1
        let negStart = n + effectiveMinLag
        let negCount = -effectiveMinLag

        var bestMagnitude: Float = 0
        var bestValue: Float = 0
        var bestLag = 0

        correlation.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!

            var posMax: Float = 0, posMin: Float = 0
            var posMaxIdx: vDSP_Length = 0, posMinIdx: vDSP_Length = 0
            vDSP_maxvi(base, 1, &posMax, &posMaxIdx, vDSP_Length(posCount))
            vDSP_minvi(base, 1, &posMin, &posMinIdx, vDSP_Length(posCount))
            if abs(posMax) >= abs(posMin) {
                bestMagnitude = abs(posMax)
                bestValue = posMax
                bestLag = Int(posMaxIdx)
            } else {
                bestMagnitude = abs(posMin)
                bestValue = posMin
                bestLag = Int(posMinIdx)
            }

            if negCount > 0 {
                let negPtr = base.advanced(by: negStart)
                var negMax: Float = 0, negMin: Float = 0
                var negMaxIdx: vDSP_Length = 0, negMinIdx: vDSP_Length = 0
                vDSP_maxvi(negPtr, 1, &negMax, &negMaxIdx, vDSP_Length(negCount))
                vDSP_minvi(negPtr, 1, &negMin, &negMinIdx, vDSP_Length(negCount))
                if abs(negMax) > bestMagnitude {
                    bestMagnitude = abs(negMax)
                    bestValue = negMax
                    bestLag = effectiveMinLag + Int(negMaxIdx)
                }
                if abs(negMin) > bestMagnitude {
                    bestMagnitude = abs(negMin)
                    bestValue = negMin
                    bestLag = effectiveMinLag + Int(negMinIdx)
                }
            }
        }

        guard bestMagnitude > 0 else { return nil }

        // Compute background statistics strictly over non-excluded slices (never adding and
        // subtracting the peak in Float32, which would suffer catastrophic cancellation).
        let exclLow = max(effectiveMinLag, bestLag - Self.peakExclusionRadius)
        let exclHigh = min(effectiveMaxLag, bestLag + Self.peakExclusionRadius)

        var bgSum = 0.0
        var bgSumSq = 0.0
        var bgCount = 0

        func accumulateSlice(bufferOffset: Int, length: Int) {
            guard length > 0 else { return }
            correlation.withUnsafeBufferPointer { buf in
                let ptr = buf.baseAddress!.advanced(by: bufferOffset)
                var sliceSum: Float = 0
                var sliceSumSq: Float = 0
                vDSP_sve(ptr, 1, &sliceSum, vDSP_Length(length))
                vDSP_svesq(ptr, 1, &sliceSumSq, vDSP_Length(length))
                bgSum += Double(sliceSum)
                bgSumSq += Double(sliceSumSq)
                bgCount += length
            }
        }

        // Non-excluded positive lag ranges inside [0 ... effectiveMaxLag].
        if exclHigh < 0 {
            accumulateSlice(bufferOffset: 0, length: posCount)
        } else {
            let posExclLow = max(0, exclLow)
            let posExclHigh = min(effectiveMaxLag, exclHigh)
            accumulateSlice(bufferOffset: 0, length: posExclLow)
            accumulateSlice(bufferOffset: posExclHigh + 1, length: effectiveMaxLag - posExclHigh)
        }

        // Non-excluded negative lag ranges inside [effectiveMinLag ... -1].
        if negCount > 0 {
            if exclLow >= 0 {
                accumulateSlice(bufferOffset: negStart, length: negCount)
            } else {
                let negExclLow = max(effectiveMinLag, exclLow)
                let negExclHigh = min(-1, exclHigh)
                accumulateSlice(bufferOffset: negStart, length: negExclLow - effectiveMinLag)
                accumulateSlice(bufferOffset: n + negExclHigh + 1, length: -1 - negExclHigh)
            }
        }

        guard bgCount > 1 else { return nil }

        let mean = bgSum / Double(bgCount)
        let variance = max(0, bgSumSq / Double(bgCount) - mean * mean)
        let stdDev = sqrt(variance)
        guard stdDev > 1e-12 else { return nil }

        let psr = Float(abs(Double(bestValue) - mean) / stdDev)
        guard psr >= Self.minimumPSR else { return nil }
        return Estimate(lagSamples: bestLag, peakToSidelobeRatio: psr)
    }
}
