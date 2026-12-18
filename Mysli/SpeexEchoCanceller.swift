import CSpeexDSP

/// One 10 ms echo-cancelled frame with its 16 kHz file sample position.
struct EchoCancelledFrame {
    let startSample: Int64
    let samples: [Int16]
}

/// Isolated adapter over Xiph SpeexDSP's MDF acoustic echo canceller and residual echo suppressor.
///
/// Only this file imports `CSpeexDSP`. Callers drive it with aligned 16 kHz mono Int16 frames
/// (`frameSize` = 160 samples = 10 ms).
///
/// Noise suppression, AGC, dereverb, and VAD are kept off so local and room voices stay uncolored
/// for Whisper transcription and SpeakerKit diarization. When the far-end reference stays silent
/// longer than the filter tail, preprocessing bypasses completely so solo speech passes through
/// bit-exact untouched.
final class SpeexEchoCanceller {
    static let sampleRate = 16_000
    static let frameSize = 160
    /// 250 ms adaptive filter tail (25 blocks of 10 ms).
    static let filterLength = 4_000
    /// Return to bit-exact bypass after 320 ms of silent system audio (> 250 ms tail).
    static let bypassAfterSilentFrames = 32
    /// ~-66 dBFS peak threshold below which a reference frame counts as silent.
    static let silencePeakThreshold: Int16 = 16

    private static let echoSuppressDB: Int32 = -40
    private static let echoSuppressActiveDB: Int32 = -15

    private var echoState: OpaquePointer
    private var preprocessState: OpaquePointer
    private var isPreprocessingActive = false
    private var silentReferenceFrames = 0
    /// `speex_preprocess_run` uses a 50% WOLA window (1-frame = 10 ms latency). Tracking the
    /// exact file position of the one buffered frame keeps output sample-aligned with zero drift.
    private var pendingFramePosition: Int64?
    /// Expected `startSample` of the next contiguous frame, used to detect mid-run mic gaps.
    private var expectedNextSample: Int64?

    private var aecScratch = [Int16](repeating: 0, count: frameSize)
    private var flushScratch = [Int16](repeating: 0, count: frameSize)

    private(set) var activeFrames = 0
    private(set) var bypassFrames = 0
    private(set) var activeInputEnergy: Double = 0
    private(set) var activeOutputEnergy: Double = 0

    var isBypassing: Bool { !isPreprocessingActive }

    init() {
        let echo = Self.makeEchoState()
        echoState = echo
        preprocessState = Self.makePreprocessState(echoState: echo)
    }

    deinit {
        // Destroy preprocess first because it holds a raw pointer to echoState.
        speex_preprocess_state_destroy(preprocessState)
        speex_echo_state_destroy(echoState)
    }

    /// Processes one 160-sample microphone frame against its aligned 160-sample reference frame.
    /// Returns 0, 1, or 2 frames depending on bypass / WOLA transitions; every input sample is
    /// emitted exactly once at its exact `startSample` once flushed.
    func process(mic: ArraySlice<Int16>, reference: ArraySlice<Int16>, startSample: Int64) -> [EchoCancelledFrame] {
        precondition(mic.count == Self.frameSize && reference.count == Self.frameSize)
        var emitted: [EchoCancelledFrame] = []

        // Never bridge WOLA overlap or MDF's 250 ms reference shift register across a mic gap.
        if let expected = expectedNextSample, startSample != expected {
            if let flushed = flush() {
                emitted.append(flushed)
            }
            recreateEchoState()
        }
        expectedNextSample = startSample + Int64(Self.frameSize)

        let referenceIsSilent = Self.isSilent(reference)

        if !isPreprocessingActive {
            if referenceIsSilent {
                bypassFrames += 1
                emitted.append(EchoCancelledFrame(startSample: startSample, samples: Array(mic)))
                return emitted
            }
            isPreprocessingActive = true
            silentReferenceFrames = 0
            activeFrames += 1
            activeInputEnergy += Self.energy(of: mic)
            runLinearAEC(mic: mic, reference: reference)
            // First preprocess call primes inbuf/outbuf; its output is the empty prior overlap.
            _ = aecScratch.withUnsafeMutableBufferPointer { buf in
                speex_preprocess_run(preprocessState, buf.baseAddress!)
            }
            pendingFramePosition = startSample
            return emitted
        }

        if referenceIsSilent {
            silentReferenceFrames += 1
            if silentReferenceFrames >= Self.bypassAfterSilentFrames {
                // System audio has been silent longer than the 250 ms filter tail. Complete the
                // pending WOLA frame cleanly with zero-padded tail, reset preprocess, and emit
                // the current frame bit-exact in bypass.
                if let flushed = flush() {
                    emitted.append(flushed)
                }
                bypassFrames += 1
                emitted.append(EchoCancelledFrame(startSample: startSample, samples: Array(mic)))
                return emitted
            }
        } else {
            silentReferenceFrames = 0
        }

        activeFrames += 1
        activeInputEnergy += Self.energy(of: mic)
        runLinearAEC(mic: mic, reference: reference)
        _ = aecScratch.withUnsafeMutableBufferPointer { buf in
            speex_preprocess_run(preprocessState, buf.baseAddress!)
        }
        if let pending = pendingFramePosition {
            activeOutputEnergy += Self.energy(of: aecScratch[...])
            emitted.append(EchoCancelledFrame(startSample: pending, samples: aecScratch))
        }
        pendingFramePosition = startSample
        return emitted
    }

    /// Reconstructs and emits the 1-frame WOLA tail held inside the preprocessor, if any.
    func flush() -> EchoCancelledFrame? {
        guard let pending = pendingFramePosition else { return nil }
        for index in 0..<Self.frameSize {
            flushScratch[index] = 0
        }
        _ = flushScratch.withUnsafeMutableBufferPointer { buf in
            speex_preprocess_run(preprocessState, buf.baseAddress!)
        }
        let result = EchoCancelledFrame(startSample: pending, samples: flushScratch)
        activeOutputEnergy += Self.energy(of: flushScratch[...])
        resetPreprocessState()
        return result
    }

    /// Resets the adaptive filter cleanly (for example after a coarse delay jump).
    func resetAdaptiveFilter() {
        recreateEchoState()
    }

    /// Full reset across pause/resume or device-switch boundaries.
    func reset() {
        recreateEchoState()
        resetPreprocessState()
        expectedNextSample = nil
    }

    private func runLinearAEC(mic: ArraySlice<Int16>, reference: ArraySlice<Int16>) {
        mic.withUnsafeBufferPointer { micBuf in
            reference.withUnsafeBufferPointer { refBuf in
                aecScratch.withUnsafeMutableBufferPointer { outBuf in
                    speex_echo_cancellation(echoState, micBuf.baseAddress!, refBuf.baseAddress!, outBuf.baseAddress!)
                }
            }
        }
    }

    /// Destroys and recreates `echoState` instead of calling `speex_echo_state_reset`.
    /// Upstream `mdf.c`'s `speex_echo_state_reset` only zeroes the first half of `last_y` and
    /// leaves `leak_estimate` stale; if the user switches from speakers to headphones while
    /// paused, that stale half stays frozen while `adapted == 0` and suppresses local speech.
    private func recreateEchoState() {
        let fresh = Self.makeEchoState()
        speex_preprocess_ctl(preprocessState, SPEEX_PREPROCESS_SET_ECHO_STATE, UnsafeMutableRawPointer(fresh))
        speex_echo_state_destroy(echoState)
        echoState = fresh
    }

    private func resetPreprocessState() {
        speex_preprocess_state_destroy(preprocessState)
        preprocessState = Self.makePreprocessState(echoState: echoState)
        isPreprocessingActive = false
        silentReferenceFrames = 0
        pendingFramePosition = nil
    }

    private static func isSilent(_ samples: ArraySlice<Int16>) -> Bool {
        let limit = Int32(silencePeakThreshold)
        for sample in samples {
            if abs(Int32(sample)) > limit { return false }
        }
        return true
    }

    private static func energy(of samples: ArraySlice<Int16>) -> Double {
        var sum = 0.0
        for sample in samples {
            let value = Double(sample)
            sum += value * value
        }
        return sum
    }

    private static func makeEchoState() -> OpaquePointer {
        guard let echo = speex_echo_state_init(Int32(frameSize), Int32(filterLength)) else {
            preconditionFailure("speex_echo_state_init failed")
        }
        var rate = CInt(sampleRate)
        speex_echo_ctl(echo, SPEEX_ECHO_SET_SAMPLING_RATE, &rate)
        return echo
    }

    private static func makePreprocessState(echoState: OpaquePointer) -> OpaquePointer {
        guard let preprocess = speex_preprocess_state_init(Int32(frameSize), Int32(sampleRate)) else {
            preconditionFailure("speex_preprocess_state_init failed")
        }
        // SpeexDSP gates the entire gain stage on `denoise_enabled`; setting `noise_suppress` to
        // 0 dB leaves background noise and local speech unattenuated while still suppressing
        // residual echo estimated from `echoState`.
        var denoise: Int32 = 1
        var noiseSuppress: Int32 = 0
        var agc: Int32 = 0
        var dereverb: Int32 = 0
        var vad: Int32 = 0
        var echoSuppress = echoSuppressDB
        var echoSuppressActive = echoSuppressActiveDB

        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_DENOISE, &denoise)
        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &noiseSuppress)
        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_AGC, &agc)
        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_DEREVERB, &dereverb)
        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_VAD, &vad)
        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS, &echoSuppress)
        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE, &echoSuppressActive)
        speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_ECHO_STATE, UnsafeMutableRawPointer(echoState))
        return preprocess
    }
}
