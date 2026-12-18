import Accelerate
import XCTest
@testable import Mysli

final class MeetingEchoCancellationTests: XCTestCase {
    private static let sampleRate = MeetingEchoCanceller.sampleRate
    private static let chunkSize = 320 // 20 ms ScreenCaptureKit buffer at 16 kHz

    func testEchoOnlyWithBuiltInSpeakerDelayAndReverbIsStronglyAttenuated() {
        let totalSamples = 2 * Self.sampleRate + 8_000 // 2.5 s
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 101, amplitude: 14_000, fundamentalHz: 145)
        // Typical MacBook speaker-to-mic path: 65 ms direct path + early reflections and tail.
        let mic = convolveEcho(system, taps: [
            (delay: 1_040, gain: 0.45), // 65 ms
            (delay: 1_240, gain: 0.20), // 77.5 ms
            (delay: 1_620, gain: 0.12), // 101 ms
            (delay: 2_180, gain: 0.06), // 136 ms
            (delay: 2_800, gain: 0.03), // 175 ms
        ])

        let canceller = MeetingEchoCanceller()
        let cleaned = runStreaming(canceller: canceller, system: system, mic: mic)
        XCTAssertEqual(cleaned.count, totalSamples)

        // Measure ERLE over the converged second half (1.2 s ..< 2.5 s).
        let evalRange = 19_200..<totalSamples
        let erle = erleDB(before: mic[evalRange], after: cleaned[evalRange])
        XCTAssertGreaterThan(erle, 15.0, "Expected strong echo attenuation (ERLE > 15 dB), got \(String(format: "%.1f", erle)) dB")
    }

    func testEchoOnlyWithLongExternalSpeakerDelayTriggersCoarseAlignmentAndCancels() {
        let totalSamples = 3 * Self.sampleRate + 4_000 // 3.25 s
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 202, amplitude: 14_000, fundamentalHz: 165)
        // 320 ms delay (5,120 samples) — beyond SpeexDSP's 250 ms filter tail without coarse alignment.
        let directDelay = 5_120
        let mic = convolveEcho(system, taps: [
            (delay: directDelay, gain: 0.50),
            (delay: directDelay + 240, gain: 0.18),
            (delay: directDelay + 640, gain: 0.08),
        ])

        let canceller = MeetingEchoCanceller()
        let cleaned = runStreaming(canceller: canceller, system: system, mic: mic)
        XCTAssertEqual(cleaned.count, totalSamples)

        let estimated = canceller.lastEstimatedDelaySamples
        XCTAssertNotNil(estimated, "Coarse delay estimator should lock onto the 320 ms echo")
        if let estimated {
            XCTAssertEqual(estimated, directDelay, accuracy: 24)
        }
        XCTAssertGreaterThan(canceller.coarseDelaySamples, 4_000, "Coarse delay should shift echo peak into filter headroom")

        // Measure ERLE after initial coarse lock and filter convergence (1.8 s ..< 3.25 s).
        let evalRange = 28_800..<totalSamples
        let erle = erleDB(before: mic[evalRange], after: cleaned[evalRange])
        XCTAssertGreaterThan(erle, 15.0, "Expected strong echo attenuation after coarse alignment, got \(String(format: "%.1f", erle)) dB")
    }

    func testCoarseDelayEstimatorFindsPositiveLongAndNegativeLagsAndRejectsUncorrelatedAudio() {
        let estimator = CoarseDelayEstimator()
        let count = CoarseDelayEstimator.windowLength
        let referenceInt = makeSpeechLikeSignal(count: count + 6_000, seed: 303, amplitude: 12_000, fundamentalHz: 150)
        var refFloatAll = [Float](repeating: 0, count: referenceInt.count)
        vDSP_vflt16(referenceInt, 1, &refFloatAll, 1, vDSP_Length(referenceInt.count))

        let refWindow = Array(refFloatAll[500..<(500 + count)])
        for expectedLag in [1_280, 5_600, -240] {
            var mic = [Float](repeating: 0, count: count)
            let startDst = max(0, expectedLag - 500)
            let endDst = min(count, referenceInt.count - 500 + expectedLag)
            if startDst < endDst {
                var gain: Float = 0.5
                refFloatAll.withUnsafeBufferPointer { src in
                    mic.withUnsafeMutableBufferPointer { dst in
                        vDSP_vsmul(src.baseAddress!.advanced(by: 500 - expectedLag + startDst), 1,
                                   &gain,
                                   dst.baseAddress!.advanced(by: startDst), 1,
                                   vDSP_Length(endDst - startDst))
                    }
                }
            }
            let estimate = estimator.estimate(mic: mic, reference: refWindow, count: count)
            XCTAssertNotNil(estimate, "Should estimate lag \(expectedLag)")
            if let estimate {
                XCTAssertEqual(estimate.lagSamples, expectedLag, accuracy: 4, "lag \(expectedLag)")
                XCTAssertGreaterThan(estimate.peakToSidelobeRatio, CoarseDelayEstimator.minimumPSR)
            }
        }

        // Uncorrelated loud speech-like signals (headphones) must not produce a false lock.
        let unrelatedInt = makeSpeechLikeSignal(count: count, seed: 999, amplitude: 12_000, fundamentalHz: 215)
        var micFloat = [Float](repeating: 0, count: count)
        vDSP_vflt16(unrelatedInt, 1, &micFloat, 1, vDSP_Length(count))
        XCTAssertNil(estimator.estimate(mic: micFloat, reference: refWindow, count: count))
    }

    func testDoubleTalkReducesEchoWhilePreservingLocalSpeech() {
        let totalSamples = 2 * Self.sampleRate + 8_000 // 2.5 s
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 404, amplitude: 13_000, fundamentalHz: 135)
        let echo = convolveEcho(system, taps: [
            (delay: 960, gain: 0.50),  // 60 ms
            (delay: 1_280, gain: 0.16), // 80 ms
        ])
        // Local speaker stays silent for 1.25 s while AEC converges, then speaks simultaneously.
        let doubleTalkStart = 20_000
        var localSpeech = [Int16](repeating: 0, count: totalSamples)
        let talkSegment = makeSpeechLikeSignal(count: totalSamples - doubleTalkStart, seed: 505,
                                               amplitude: 9_000, fundamentalHz: 260)
        localSpeech.replaceSubrange(doubleTalkStart..<totalSamples, with: talkSegment)

        var mic = [Int16](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            mic[i] = clampInt16(Int32(localSpeech[i]) + Int32(echo[i]))
        }

        let canceller = MeetingEchoCanceller()
        let cleaned = runStreaming(canceller: canceller, system: system, mic: mic)
        XCTAssertEqual(cleaned.count, totalSamples)

        let evalRange = (doubleTalkStart + 1_600)..<totalSamples
        // Measure echo component projected onto the known echo waveform (invariant to benign DC-notch phase).
        let rawEchoComponent = projectedPower(of: mic[evalRange], onto: echo[evalRange])
        let cleanedEchoComponent = projectedPower(of: cleaned[evalRange], onto: echo[evalRange])
        let echoSuppressionDB = 10.0 * log10(rawEchoComponent / max(cleanedEchoComponent, 1e-9))

        let localCorrelation = normalizedCorrelation(cleaned[evalRange], localSpeech[evalRange])
        let rmsRatio = rms(cleaned[evalRange]) / max(rms(localSpeech[evalRange]), 1e-9)

        XCTAssertGreaterThan(echoSuppressionDB, 12.0,
                             "Echo energy should drop strongly during double-talk (got \(String(format: "%.1f", echoSuppressionDB)) dB)")
        XCTAssertGreaterThan(localCorrelation, 0.85,
                             "Local speech should stay cleanly correlated during double-talk (got \(String(format: "%.3f", localCorrelation)))")
        XCTAssertGreaterThan(rmsRatio, 0.75, "Local speech must not be crushed during double-talk (ratio \(String(format: "%.2f", rmsRatio)))")
        XCTAssertLessThan(rmsRatio, 1.25, "Local speech must not be boosted/clipped during double-talk (ratio \(String(format: "%.2f", rmsRatio)))")
    }

    func testHeadphonesZeroEchoPassesLocalSpeechCleanlyWithoutAttenuation() {
        let totalSamples = 2 * Self.sampleRate
        // Loud remote audio playing in headphones (zero acoustic coupling into mic).
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 606, amplitude: 16_000, fundamentalHz: 140)
        let localSpeech = makeSpeechLikeSignal(count: totalSamples, seed: 707, amplitude: 8_500, fundamentalHz: 260)

        let canceller = MeetingEchoCanceller()
        let cleaned = runStreaming(canceller: canceller, system: system, mic: localSpeech)
        XCTAssertEqual(cleaned.count, totalSamples)

        // Compare against a reference pass with an almost-silent system signal (to isolate any
        // distortion caused by loud headphones audio from SpeexDSP's benign 46 Hz DC notch).
        let tinyTrigger = [Int16](repeating: 20, count: totalSamples)
        let baseline = runStreaming(canceller: MeetingEchoCanceller(), system: tinyTrigger, mic: localSpeech)

        let evalRange = 1_600..<totalSamples
        let vsBaselineCorr = normalizedCorrelation(cleaned[evalRange], baseline[evalRange])
        let vsRawCorr = normalizedCorrelation(cleaned[evalRange], localSpeech[evalRange])
        let rmsRatio = rms(cleaned[evalRange]) / max(rms(localSpeech[evalRange]), 1e-9)
        let peak = cleaned[evalRange].reduce(Int32(0)) { max($0, abs(Int32($1))) }

        XCTAssertGreaterThan(vsBaselineCorr, 0.99,
                             "Loud headphone playback must not distort local speech (corr vs baseline=\(String(format: "%.4f", vsBaselineCorr)))")
        XCTAssertGreaterThan(vsRawCorr, 0.92,
                             "Local speech waveform should stay clean (corr vs raw=\(String(format: "%.3f", vsRawCorr)))")
        XCTAssertEqual(rmsRatio, 1.0, accuracy: 0.08, "Headphones local speech must not be attenuated or amplified")
        XCTAssertLessThan(peak, 32_000, "Headphones local speech must not clip")

        // Verify no individual 100 ms speech window is chopped or ducked.
        for start in stride(from: evalRange.lowerBound, to: evalRange.upperBound - 1_600, by: 1_600) {
            let win = start..<(start + 1_600)
            let winRatio = rms(cleaned[win]) / max(rms(localSpeech[win]), 1e-9)
            XCTAssertGreaterThan(winRatio, 0.88, "Window at \(start) should not be chopped (ratio \(String(format: "%.2f", winRatio)))")
        }
    }

    func testSystemSilenceEntersBitExactBypassAfterFilterTail() {
        let canceller = MeetingEchoCanceller()
        let activeSamples = 6_400 // 400 ms active system audio
        let silentGapSamples = 8_000 // 500 ms silent system audio (> 320 ms bypass threshold)
        let soloSamples = 4_800 // 300 ms quiet solo speech
        let total = activeSamples + silentGapSamples + soloSamples

        var system = [Int16](repeating: 0, count: total)
        let activeSys = makeSpeechLikeSignal(count: activeSamples, seed: 808, amplitude: 10_000, fundamentalHz: 150)
        system.replaceSubrange(0..<activeSamples, with: activeSys)

        let mic = makeSpeechLikeSignal(count: total, seed: 909, amplitude: 2_500, fundamentalHz: 205)
        let cleaned = runStreaming(canceller: canceller, system: system, mic: mic)
        XCTAssertEqual(cleaned.count, total)
        XCTAssertTrue(canceller.isBypassing, "Canceller should return to bypass after silent system tail")

        let soloStart = activeSamples + silentGapSamples
        XCTAssertEqual(Array(cleaned[soloStart..<total]), Array(mic[soloStart..<total]),
                       "Quiet solo speech after system silence must pass through bit-exact untouched")
    }

    func testSparseSystemSilenceGapsOutOfOrderDeliveryFlushAndPauseReset() {
        // 1) Sparse system buffers (no .audio during 0.5 s .. 1.5 s) + mic running 40 ms ahead of system.
        let total = 2 * Self.sampleRate
        var system = [Int16](repeating: 0, count: total)
        let speech = makeSpeechLikeSignal(count: total, seed: 1111, amplitude: 12_000, fundamentalHz: 155)
        for i in 0..<8_000 { system[i] = speech[i] }
        for i in 24_000..<total { system[i] = speech[i] }
        let mic = convolveEcho(system, taps: [(delay: 800, gain: 0.4)])

        let canceller = MeetingEchoCanceller()
        var outByPosition: [Int64: Int16] = [:]
        outByPosition.reserveCapacity(total + 64)
        func collect(_ chunks: [CleanedAudioChunk]) {
            for chunk in chunks {
                for (offset, sample) in chunk.samples.enumerated() {
                    let pos = chunk.startSample + Int64(offset)
                    XCTAssertNil(outByPosition[pos], "Duplicate sample emitted at \(pos)")
                    outByPosition[pos] = sample
                }
            }
        }

        // Feed mic 2 chunks (40 ms, within 50 ms lookahead) ahead of system, and omit system during 0.5..1.5 s.
        let lead = 2 * Self.chunkSize
        for start in stride(from: 0, to: total, by: Self.chunkSize) {
            let end = min(start + Self.chunkSize, total)
            collect(canceller.feedMicrophone(Array(mic[start..<end]), at: Int64(start), run: 0))

            let sysStart = start - lead
            if sysStart >= 0 {
                let sysEnd = min(sysStart + Self.chunkSize, total)
                if sysEnd <= 8_000 || sysStart >= 24_000 {
                    collect(canceller.feedSystem(Array(system[sysStart..<sysEnd]), at: Int64(sysStart), run: 0))
                }
            }
        }
        for sysStart in stride(from: total - lead, to: total, by: Self.chunkSize) {
            let sysEnd = min(sysStart + Self.chunkSize, total)
            collect(canceller.feedSystem(Array(system[sysStart..<sysEnd]), at: Int64(sysStart), run: 0))
        }
        let partialTail: [Int16] = (0..<37).map { Int16(($0 * 53) % 1_000) }
        collect(canceller.feedMicrophone(partialTail, at: Int64(total), run: 0))
        collect(canceller.flush())

        let expectedTotal = total + partialTail.count
        XCTAssertEqual(outByPosition.count, expectedTotal, "Every mic sample including partial tail must be emitted once")
        for i in 0..<partialTail.count {
            XCTAssertEqual(outByPosition[Int64(total + i)], partialTail[i], "Partial tail flushed untouched")
        }

        // 2) Pause/resume run transition: run 0 has loud echo, run 1 after 3 s resume gap has quiet solo speech.
        canceller.reset()
        let run0Sys = makeSpeechLikeSignal(count: 6_400, seed: 1212, amplitude: 14_000, fundamentalHz: 150)
        let run0Mic = convolveEcho(run0Sys, taps: [(delay: 640, gain: 0.5)])
        var run0Count = 0
        for start in stride(from: 0, to: run0Sys.count, by: Self.chunkSize) {
            let end = start + Self.chunkSize
            run0Count += canceller.feedSystem(Array(run0Sys[start..<end]), at: Int64(start), run: 0).reduce(0) { $0 + $1.samples.count }
            run0Count += canceller.feedMicrophone(Array(run0Mic[start..<end]), at: Int64(start), run: 0).reduce(0) { $0 + $1.samples.count }
        }

        let run1Start: Int64 = Int64(run0Sys.count) + 48_000
        let run1Mic = makeSpeechLikeSignal(count: 1_600, seed: 1313, amplitude: 3_000, fundamentalHz: 210)
        var run1Chunks: [CleanedAudioChunk] = []
        for offset in stride(from: 0, to: run1Mic.count, by: Self.chunkSize) {
            let end = offset + Self.chunkSize
            let chunks = canceller.feedMicrophone(Array(run1Mic[offset..<end]), at: run1Start + Int64(offset), run: 1)
            for chunk in chunks {
                if chunk.startSample < run1Start {
                    run0Count += chunk.samples.count
                } else {
                    run1Chunks.append(chunk)
                }
            }
        }
        run1Chunks.append(contentsOf: canceller.flush())

        XCTAssertEqual(run0Count, run0Sys.count, "Run 0 tail must flush before resetting for run 1")
        let run1Samples = run1Chunks.flatMap(\.samples)
        XCTAssertEqual(run1Samples, run1Mic, "Post-resume solo audio must start fresh in bypass with zero pre-pause bleed")
    }

    func testSwitchFromSpeakersToHeadphonesAfterResetHasNoPhantomSuppression() {
        let canceller = MeetingEchoCanceller()
        // Phase 1: converge on loud speaker echo so SpeexDSP's `adapted == 1` and `last_y` is populated.
        let speakerCount = 2 * Self.sampleRate
        let speakerSys = makeSpeechLikeSignal(count: speakerCount, seed: 1414, amplitude: 14_000, fundamentalHz: 150)
        let speakerMic = convolveEcho(speakerSys, taps: [(delay: 960, gain: 0.50)])
        _ = runStreaming(canceller: canceller, system: speakerSys, mic: speakerMic)

        // Phase 2: pause/reset and switch to headphones (loud unrelated system audio + local speech).
        canceller.reset()
        let hpCount = Self.sampleRate + 8_000 // 1.5 s
        let hpSys = makeSpeechLikeSignal(count: hpCount, seed: 1515, amplitude: 16_000, fundamentalHz: 140)
        let hpLocal = makeSpeechLikeSignal(count: hpCount, seed: 1616, amplitude: 8_500, fundamentalHz: 255)
        let cleaned = runStreaming(canceller: canceller, system: hpSys, mic: hpLocal)

        let evalRange = 1_600..<hpCount
        let rmsRatio = rms(cleaned[evalRange]) / max(rms(hpLocal[evalRange]), 1e-9)
        let corr = normalizedCorrelation(cleaned[evalRange], hpLocal[evalRange])
        XCTAssertEqual(rmsRatio, 1.0, accuracy: 0.08,
                       "Reset must clear stale Speex echo residual state (got ratio \(String(format: "%.2f", rmsRatio)))")
        XCTAssertGreaterThan(corr, 0.92, "Local speech after speaker->headphones reset must stay unattenuated")
    }

    func testInvertedPolarityLongDelayStillAlignsAndCancels() {
        let totalSamples = 3 * Self.sampleRate + 4_000 // 3.25 s
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 1717, amplitude: 14_000, fundamentalHz: 160)
        let directDelay = 5_120 // 320 ms with 180-degree phase inversion
        let mic = convolveEcho(system, taps: [
            (delay: directDelay, gain: -0.50),
            (delay: directDelay + 240, gain: -0.15),
        ])

        let canceller = MeetingEchoCanceller()
        let cleaned = runStreaming(canceller: canceller, system: system, mic: mic)
        XCTAssertEqual(cleaned.count, totalSamples)
        XCTAssertEqual(canceller.lastEstimatedDelaySamples ?? 0, directDelay, accuracy: 24)
        XCTAssertGreaterThan(canceller.coarseDelaySamples, 4_000)

        let evalRange = 28_800..<totalSamples
        let erle = erleDB(before: mic[evalRange], after: cleaned[evalRange])
        XCTAssertGreaterThan(erle, 15.0, "Inverted-polarity echo should cancel cleanly (got \(String(format: "%.1f", erle)) dB)")
    }

    func testNegativeCoarseDelayWithMicLeadingSystemStillCancels() {
        let totalSamples = 2 * Self.sampleRate + 8_000 // 2.5 s
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 1818, amplitude: 14_000, fundamentalHz: 155)
        // Simulate -15 ms (-240 sample) timestamp skew: mic[n] = 0.5 * system[n + 240].
        let negSkew = 240
        var mic = [Int16](repeating: 0, count: totalSamples)
        for i in 0..<(totalSamples - negSkew) {
            mic[i] = clampInt16(Int32((0.5 * Double(system[i + negSkew])).rounded()))
        }

        let canceller = MeetingEchoCanceller()
        var cleaned = [Int16](repeating: 0, count: totalSamples)
        var written = 0
        func record(_ chunks: [CleanedAudioChunk]) {
            for chunk in chunks {
                let start = Int(chunk.startSample)
                for (i, sample) in chunk.samples.enumerated() { cleaned[start + i] = sample }
                written += chunk.samples.count
            }
        }
        // Deliver mic 20 ms (320 samples) ahead of system throughout.
        let micLead = Self.chunkSize
        for start in stride(from: 0, to: totalSamples, by: Self.chunkSize) {
            let end = min(start + Self.chunkSize, totalSamples)
            record(canceller.feedMicrophone(Array(mic[start..<end]), at: Int64(start), run: 0))
            let sysStart = start - micLead
            if sysStart >= 0 {
                let sysEnd = min(sysStart + Self.chunkSize, totalSamples)
                record(canceller.feedSystem(Array(system[sysStart..<sysEnd]), at: Int64(sysStart), run: 0))
            }
        }
        for sysStart in stride(from: totalSamples - micLead, to: totalSamples, by: Self.chunkSize) {
            let sysEnd = min(sysStart + Self.chunkSize, totalSamples)
            record(canceller.feedSystem(Array(system[sysStart..<sysEnd]), at: Int64(sysStart), run: 0))
        }
        record(canceller.flush())

        XCTAssertEqual(written, totalSamples)
        XCTAssertLessThan(canceller.coarseDelaySamples, 0, "Negative lag should lock a negative coarse delay")
        let evalRange = 20_000..<(totalSamples - negSkew)
        let erle = erleDB(before: mic[evalRange], after: cleaned[evalRange])
        XCTAssertGreaterThan(erle, 12.0, "Negative coarse delay with mic leading system must still cancel (got \(String(format: "%.1f", erle)) dB)")
    }

    func testNonFrameAlignedMicChunksAfterSystemSilenceAndMidRunMicGap() {
        let canceller = MeetingEchoCanceller()
        // 2.2 s system silence (> ring capacity) followed by active echo, fed in 171-sample mic
        // chunks (matching 48 kHz 512-frame resampling) with a 200 ms mid-run mic dropout gap.
        let silenceEnd = 35_200 // 2.2 s
        let activeCount = 32_000 // 2.0 s
        let total = silenceEnd + activeCount
        let activeSys = makeSpeechLikeSignal(count: activeCount, seed: 1919, amplitude: 14_000, fundamentalHz: 150)
        let activeMic = convolveEcho(activeSys, taps: [(delay: 800, gain: 0.45)])

        let gapStart = silenceEnd + 4_800
        let gapEnd = gapStart + 3_200 // 200 ms mic dropout

        var emitted: [Int64: Int16] = [:]
        emitted.reserveCapacity(activeCount)
        func record(_ chunks: [CleanedAudioChunk]) {
            for chunk in chunks {
                for (i, sample) in chunk.samples.enumerated() {
                    let pos = chunk.startSample + Int64(i)
                    XCTAssertNil(emitted[pos], "Duplicate sample at \(pos)")
                    emitted[pos] = sample
                }
            }
        }

        // Feed one early system chunk at 0, then silence until `silenceEnd`, then active system ahead of mic.
        record(canceller.feedSystem([Int16](repeating: 100, count: 320), at: 0, run: 0))
        var sysPos = silenceEnd
        var micPos = silenceEnd
        let nonAlignedChunk = 171
        while micPos < total {
            let sysEnd = min(sysPos + 320, total)
            if sysPos < sysEnd {
                record(canceller.feedSystem(Array(activeSys[(sysPos - silenceEnd)..<(sysEnd - silenceEnd)]),
                                            at: Int64(sysPos), run: 0))
                sysPos = sysEnd
            }
            let micEnd = min(micPos + nonAlignedChunk, total)
            if micEnd <= gapStart || micPos >= gapEnd {
                record(canceller.feedMicrophone(Array(activeMic[(micPos - silenceEnd)..<(micEnd - silenceEnd)]),
                                                at: Int64(micPos), run: 0))
            }
            micPos = micEnd
        }
        record(canceller.flush())

        // Verify post-gap echo re-converges cleanly with zero sample loss/duplication.
        let evalStart = gapEnd + 12_000
        var beforeSlice: [Int16] = []
        var afterSlice: [Int16] = []
        for pos in evalStart..<total {
            beforeSlice.append(activeMic[pos - silenceEnd])
            afterSlice.append(try! XCTUnwrap(emitted[Int64(pos)]))
        }
        let erle = erleDB(before: beforeSlice[...], after: afterSlice[...])
        XCTAssertGreaterThan(erle, 15.0, "Non-160-aligned chunks + mid-run gap should still cancel cleanly (got \(String(format: "%.1f", erle)) dB)")
    }

    func testLateFinishRunDoesNotClobberNewerRunReference() {
        let canceller = MeetingEchoCanceller()
        let run0Count = 1_600
        let run0Sys = makeSpeechLikeSignal(count: run0Count, seed: 2020, amplitude: 12_000, fundamentalHz: 150)
        _ = canceller.feedSystem(run0Sys, at: 0, run: 0)
        _ = canceller.feedMicrophone(run0Sys, at: 0, run: 0)

        // Run 1 system audio arrives BEFORE a lagging run-0 `finishRun(0)`.
        let run1Start: Int64 = 49_600
        let run1Count = 2 * Self.sampleRate
        let run1Sys = makeSpeechLikeSignal(count: run1Count, seed: 2121, amplitude: 14_000, fundamentalHz: 165)
        let run1Mic = convolveEcho(run1Sys, taps: [(delay: 800, gain: 0.45)])

        _ = canceller.feedSystem(Array(run1Sys[0..<1_600]), at: run1Start, run: 1)
        let staleFinish = canceller.finishRun(0)
        XCTAssertTrue(staleFinish.isEmpty, "Late finishRun(0) must be a no-op once run 1 is active")

        var out = [Int16](repeating: 0, count: run1Count)
        func store(_ chunks: [CleanedAudioChunk]) {
            for chunk in chunks {
                let offset = Int(chunk.startSample - run1Start)
                guard offset >= 0 else { continue }
                for (i, sample) in chunk.samples.enumerated() where offset + i < run1Count {
                    out[offset + i] = sample
                }
            }
        }
        for start in stride(from: 0, to: run1Count, by: Self.chunkSize) {
            let end = min(start + Self.chunkSize, run1Count)
            if start >= 1_600 {
                store(canceller.feedSystem(Array(run1Sys[start..<end]), at: run1Start + Int64(start), run: 1))
            }
            store(canceller.feedMicrophone(Array(run1Mic[start..<end]), at: run1Start + Int64(start), run: 1))
        }
        store(canceller.flush())

        let run1ERLE = erleDB(before: run1Mic[16_000..<run1Count], after: out[16_000..<run1Count])
        XCTAssertGreaterThan(run1ERLE, 15.0, "Run 1 must keep its reference ring and cancel cleanly")
    }

    func testMidCallDelayJumpReconverges() {
        let canceller = MeetingEchoCanceller()
        // 50 ms for 1.5 s, then switches to 310 ms (e.g. output switched to external speaker).
        let jumpTotal = 4 * Self.sampleRate + 8_000 // 4.5 s
        let jumpAt = 24_000 // 1.5 s
        let jumpSys = makeSpeechLikeSignal(count: jumpTotal, seed: 2222, amplitude: 14_000, fundamentalHz: 155)
        var jumpMic = [Int16](repeating: 0, count: jumpTotal)
        for i in 0..<jumpTotal {
            let delay = i < jumpAt ? 800 : 4_960 // 50 ms -> 310 ms
            if i >= delay {
                jumpMic[i] = clampInt16(Int32((0.45 * Double(jumpSys[i - delay])).rounded()))
            }
        }
        let jumpCleaned = runStreaming(canceller: canceller, system: jumpSys, mic: jumpMic)
        XCTAssertGreaterThan(canceller.coarseDelaySamples, 4_000, "2-check hysteresis should track mid-call jump to 310 ms")
        let postJumpERLE = erleDB(before: jumpMic[56_000..<jumpTotal], after: jumpCleaned[56_000..<jumpTotal])
        XCTAssertGreaterThan(postJumpERLE, 15.0, "Filter should re-converge after mid-call delay jump (got \(String(format: "%.1f", postJumpERLE)) dB)")
    }

    func testBluetoothMaxDelayAndTimelineRingOutOfOrderWrites() {
        // 1) TimelineSampleRing backward write within capacity keeps earlier samples and zero-fills gap.
        var ring = TimelineSampleRing(capacity: 64)
        let later: [Int16] = [10, 20, 30, 40]
        let earlier: [Int16] = [1, 2, 3, 4]
        later.withUnsafeBufferPointer { ring.write($0, at: 100) }
        earlier.withUnsafeBufferPointer { ring.write($0, at: 90) }
        var readBack = [Int16](repeating: -1, count: 14)
        ring.read(range: 90..<104, into: &readBack)
        XCTAssertEqual(readBack, [1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 10, 20, 30, 40])

        // 2) 600 ms (9,600 samples) Bluetooth-scale delay locks and cancels cleanly.
        let totalSamples = 3 * Self.sampleRate + 8_000 // 3.5 s
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 2323, amplitude: 14_000, fundamentalHz: 155)
        let bluetoothDelay = 9_600 // 600 ms (at maxCoarseDelay boundary)
        let mic = convolveEcho(system, taps: [(delay: bluetoothDelay, gain: 0.45)])

        let canceller = MeetingEchoCanceller()
        let cleaned = runStreaming(canceller: canceller, system: system, mic: mic)
        XCTAssertEqual(canceller.lastEstimatedDelaySamples ?? 0, bluetoothDelay, accuracy: 24)
        XCTAssertGreaterThan(canceller.coarseDelaySamples, 9_000)

        let evalRange = 36_000..<totalSamples
        let erle = erleDB(before: mic[evalRange], after: cleaned[evalRange])
        XCTAssertGreaterThan(erle, 15.0, "600 ms Bluetooth echo should align and cancel (got \(String(format: "%.1f", erle)) dB)")
    }

    func testStatsTrackBypassActiveAttenuationAndFallbacksForStopLog() {
        // Silent reference stays in bit-exact bypass with no attenuation figure.
        let bypassSamples = Self.sampleRate / 2 // 0.5 s = 50 frames
        let silentSystem = [Int16](repeating: 0, count: bypassSamples)
        let micSpeech = makeSpeechLikeSignal(count: bypassSamples, seed: 707, amplitude: 9_000, fundamentalHz: 170)
        let bypassCanceller = MeetingEchoCanceller()
        _ = runStreaming(canceller: bypassCanceller, system: silentSystem, mic: micSpeech)
        let bypassStats = bypassCanceller.stats
        XCTAssertEqual(bypassStats.stateLabel, "bypass")
        XCTAssertEqual(bypassStats.processedFrames, 50)
        XCTAssertEqual(bypassStats.activeFrames, 0)
        XCTAssertEqual(bypassStats.bypassFrames, 50)
        XCTAssertNil(bypassStats.activeAttenuationDB)
        XCTAssertEqual(
            bypassStats.logLine.text,
            "Echo cancellation at Stop: state=bypass, processed=0.5 s, active=0.0 s, bypass=0.5 s, attenuation=n/a, finalDelay=0 ms, maxDelay=0 ms, delayShifts=0, fallbacks=0"
        )

        // Active echo path reports positive attenuation and counts stale-run passthrough fallbacks.
        let activeSamples = 2 * Self.sampleRate // 2.0 s = 200 frames
        let system = makeSpeechLikeSignal(count: activeSamples, seed: 808, amplitude: 14_000, fundamentalHz: 155)
        let micEcho = convolveEcho(system, taps: [(delay: 960, gain: 0.45), (delay: 1_280, gain: 0.18)])
        let activeCanceller = MeetingEchoCanceller()
        _ = runStreaming(canceller: activeCanceller, system: system, mic: micEcho)
        // Simulate a stale-run chunk arriving after run 1 starts.
        _ = activeCanceller.feedSystem([Int16](repeating: 0, count: 160), at: Int64(activeSamples), run: 1)
        _ = activeCanceller.feedMicrophone([Int16](repeating: 0, count: 160), at: 0, run: 0)

        let activeStats = activeCanceller.stats
        XCTAssertEqual(activeStats.stateLabel, "active")
        XCTAssertEqual(activeStats.processedFrames, 200)
        XCTAssertGreaterThan(activeStats.activeFrames, 150)
        XCTAssertEqual(activeStats.passthroughChunks, 1)
        XCTAssertGreaterThan(activeStats.activeAttenuationDB ?? 0, 5.0)
        let line = activeStats.logLine.text
        XCTAssertTrue(line.contains("state=active"), line)
        XCTAssertTrue(line.contains("processed=2.0 s"), line)
        XCTAssertTrue(line.contains("dB"), line)
        XCTAssertTrue(line.contains("fallbacks=1"), line)
    }

    func testBriefSpuriousLongDelayBurstDoesNotKnockBuiltInSpeakerLockOffZeroDelay() {
        let totalSamples = 3 * Self.sampleRate // 3.0 s
        let system = makeSpeechLikeSignal(count: totalSamples, seed: 919, amplitude: 14_000, fundamentalHz: 150)
        // Normal built-in speaker echo (40 ms) throughout, except a brief 300 ms burst of
        // 500 ms-delayed echo injected mid-recording (simulating a single-window transient).
        var mic = convolveEcho(system, taps: [(delay: 640, gain: 0.40)])
        let burstStart = Self.sampleRate + 4_000 // 1.25 s
        let burstEnd = burstStart + 4_800        // 1.55 s (300 ms burst)
        let bogusLag = 8_000                     // 500 ms
        for i in burstStart..<burstEnd {
            mic[i] = clampInt16(Int32(Float(system[i - bogusLag]) * 0.65))
        }

        let canceller = MeetingEchoCanceller()
        _ = runStreaming(canceller: canceller, system: system, mic: mic)
        XCTAssertEqual(canceller.coarseDelaySamples, 0, "A 300 ms transient burst must not trigger a coarse-delay jump")
        XCTAssertEqual(canceller.stats.delayShifts, 0)
    }

    // MARK: - Deterministic synthetic signals & metrics

    private func runStreaming(canceller: MeetingEchoCanceller, system: [Int16], mic: [Int16]) -> [Int16] {
        var result = [Int16](repeating: 0, count: mic.count)
        var written = 0
        func record(_ chunks: [CleanedAudioChunk]) {
            for chunk in chunks {
                let start = Int(chunk.startSample)
                chunk.samples.withUnsafeBufferPointer { src in
                    result.withUnsafeMutableBufferPointer { dst in
                        _ = memcpy(dst.baseAddress!.advanced(by: start), src.baseAddress!,
                                   chunk.samples.count * MemoryLayout<Int16>.size)
                    }
                }
                written += chunk.samples.count
            }
        }
        system.withUnsafeBufferPointer { sysBuf in
            mic.withUnsafeBufferPointer { micBuf in
                for start in stride(from: 0, to: mic.count, by: Self.chunkSize) {
                    let count = min(Self.chunkSize, mic.count - start)
                    let sysSlice = UnsafeBufferPointer(start: sysBuf.baseAddress!.advanced(by: start), count: count)
                    let micSlice = UnsafeBufferPointer(start: micBuf.baseAddress!.advanced(by: start), count: count)
                    record(canceller.feedSystem(sysSlice, at: Int64(start), run: 0))
                    record(canceller.feedMicrophone(micSlice, at: Int64(start), run: 0))
                }
            }
        }
        record(canceller.flush())
        XCTAssertEqual(written, mic.count, "Every input sample must be emitted exactly once")
        return result
    }

    /// Generates a fast, deterministic speech-band signal (250 Hz–3.5 kHz harmonics via phasor
    /// rotation + syllable envelope + band-limited colored noise) without per-sample `sin()` cost.
    private func makeSpeechLikeSignal(count: Int, seed: UInt64, amplitude: Double, fundamentalHz: Double) -> [Int16] {
        var state = seed
        let rate = Double(Self.sampleRate)

        let w1 = 2 * .pi * fundamentalHz / rate
        let c1 = cos(w1), s1 = sin(w1)
        var x1 = 1.0, y1 = 0.0

        let w2 = 2 * .pi * (fundamentalHz * 2.0) / rate
        let c2 = cos(w2), s2 = sin(w2)
        var x2 = 1.0, y2 = 0.0

        let wEnv = 2 * .pi * 3.5 / rate
        let cEnv = cos(wEnv), sEnv = sin(wEnv)
        var xEnv = 1.0, yEnv = 0.0

        var samples = [Int16](repeating: 0, count: count)
        var lowpass = 0.0
        var prevLowpass = 0.0
        var highpass = 0.0

        for i in 0..<count {
            let nx1 = x1 * c1 - y1 * s1
            y1 = x1 * s1 + y1 * c1
            x1 = nx1

            let nx2 = x2 * c2 - y2 * s2
            y2 = x2 * s2 + y2 * c2
            x2 = nx2

            let nxEnv = xEnv * cEnv - yEnv * sEnv
            yEnv = xEnv * sEnv + yEnv * cEnv
            xEnv = nxEnv

            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let white = Double(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) * (1.0 / 2_147_483_648.0)

            lowpass = 0.55 * lowpass + 0.45 * white
            highpass = 0.90 * (highpass + lowpass - prevLowpass)
            prevLowpass = lowpass

            let syllable = 0.40 + 0.60 * max(0.0, yEnv)
            let value = syllable * amplitude * (0.35 * y1 + 0.22 * y2 + 0.85 * highpass)
            samples[i] = clampInt16(Int32(value))
        }
        return samples
    }

    private func convolveEcho(_ system: [Int16], taps: [(delay: Int, gain: Double)]) -> [Int16] {
        var acc = [Float](repeating: 0, count: system.count)
        var sysFloat = [Float](repeating: 0, count: system.count)
        vDSP_vflt16(system, 1, &sysFloat, 1, vDSP_Length(system.count))

        for tap in taps where tap.delay < system.count {
            var gain = Float(tap.gain)
            let n = vDSP_Length(system.count - tap.delay)
            sysFloat.withUnsafeBufferPointer { src in
                acc.withUnsafeMutableBufferPointer { dst in
                    vDSP_vsma(src.baseAddress!, 1, &gain,
                              dst.baseAddress!.advanced(by: tap.delay), 1,
                              dst.baseAddress!.advanced(by: tap.delay), 1, n)
                }
            }
        }
        var low: Float = Float(Int16.min)
        var high: Float = Float(Int16.max)
        vDSP_vclip(acc, 1, &low, &high, &acc, 1, vDSP_Length(system.count))
        var out = [Int16](repeating: 0, count: system.count)
        vDSP_vfix16(acc, 1, &out, 1, vDSP_Length(system.count))
        return out
    }

    private func clampInt16(_ value: Int32) -> Int16 {
        Int16(min(Int32(Int16.max), max(Int32(Int16.min), value)))
    }

    private func erleDB(before: ArraySlice<Int16>, after: ArraySlice<Int16>) -> Double {
        let pBefore = meanPower(before)
        let pAfter = meanPower(after)
        return 10.0 * log10(pBefore / max(pAfter, 1e-9))
    }

    private func meanPower(_ samples: ArraySlice<Int16>) -> Double {
        guard !samples.isEmpty else { return 0 }
        var floats = [Float](repeating: 0, count: samples.count)
        samples.withUnsafeBufferPointer { buf in
            vDSP_vflt16(buf.baseAddress!, 1, &floats, 1, vDSP_Length(samples.count))
        }
        var sumSq: Float = 0
        vDSP_svesq(floats, 1, &sumSq, vDSP_Length(samples.count))
        return Double(sumSq) / Double(samples.count)
    }

    private func rms(_ samples: ArraySlice<Int16>) -> Double {
        sqrt(meanPower(samples))
    }

    /// Mean power of the component of `signal` linearly correlated with `reference`.
    private func projectedPower(of signal: ArraySlice<Int16>, onto reference: ArraySlice<Int16>) -> Double {
        precondition(signal.count == reference.count && !signal.isEmpty)
        let n = vDSP_Length(signal.count)
        var a = [Float](repeating: 0, count: signal.count)
        var b = [Float](repeating: 0, count: reference.count)
        signal.withUnsafeBufferPointer { vDSP_vflt16($0.baseAddress!, 1, &a, 1, n) }
        reference.withUnsafeBufferPointer { vDSP_vflt16($0.baseAddress!, 1, &b, 1, n) }
        var dot: Float = 0
        var normB: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, n)
        vDSP_svesq(b, 1, &normB, n)
        guard normB > 0 else { return 0 }
        return (Double(dot) * Double(dot)) / (Double(normB) * Double(signal.count))
    }

    private func normalizedCorrelation(_ signal: ArraySlice<Int16>, _ reference: ArraySlice<Int16>) -> Double {
        precondition(signal.count == reference.count && !signal.isEmpty)
        let n = vDSP_Length(signal.count)
        var a = [Float](repeating: 0, count: signal.count)
        var b = [Float](repeating: 0, count: reference.count)
        signal.withUnsafeBufferPointer { vDSP_vflt16($0.baseAddress!, 1, &a, 1, n) }
        reference.withUnsafeBufferPointer { vDSP_vflt16($0.baseAddress!, 1, &b, 1, n) }
        var dot: Float = 0, normA: Float = 0, normB: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, n)
        vDSP_svesq(a, 1, &normA, n)
        vDSP_svesq(b, 1, &normB, n)
        guard normA > 0 && normB > 0 else { return 0 }
        return Double(dot) / sqrt(Double(normA) * Double(normB))
    }
}
