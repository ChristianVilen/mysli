import AVFAudio
import CoreMedia
import ScreenCaptureKit
import XCTest
@testable import Mysli

final class AudioFormatMatrixTests: XCTestCase {
    private static let channelCounts = [1, 2, 3, 4, 5, 8, 9]
    private static let sampleRates: [Double] = [8_000, 16_000, 24_000, 44_100, 48_000, 96_000]
    private static let commonFormats: [AVAudioCommonFormat] = [.pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32]
    private static let toneFrequency = 440.0
    private static let toneAmplitude = 16_384.0 // 0.5 full scale; sine RMS is ~0.353

    func testMultichannelMixerPreservesSingleChannelVoiceAcrossFormats() throws {
        var mixer = MultichannelMixer()
        for commonFormat in Self.commonFormats {
            for interleaved in [true, false] {
                for sampleRate in Self.sampleRates {
                    let frames = Int(sampleRate * 0.02)
                    let voice = AudioTrackWriterTests.tone(
                        frequency: Self.toneFrequency, amplitude: Self.toneAmplitude,
                        count: frames, sampleRate: sampleRate)
                    let silence = [Int16](repeating: 0, count: frames)
                    for channelCount in Self.channelCounts {
                        let channels = Self.singleVoiceChannels(count: channelCount, voice: voice, silence: silence)
                        let input = try AudioTrackWriterTests.pcmBuffer(
                            channels: channels, sampleRate: sampleRate,
                            commonFormat: commonFormat, interleaved: interleaved)
                        let output = try mixer.mono(input)
                        let label = Self.describe(channelCount, sampleRate, commonFormat, interleaved)
                        XCTAssertEqual(output.frameLength, input.frameLength, label)
                        XCTAssertEqual(output.format.sampleRate, sampleRate, label)
                        if channelCount <= 2 {
                            XCTAssertTrue(output === input, label)
                        } else {
                            XCTAssertEqual(output.format.channelCount, 1, label)
                            XCTAssertEqual(output.format.commonFormat, .pcmFormatFloat32, label)
                            let data = try XCTUnwrap(output.floatChannelData?[0], label)
                            let rms = Self.rms(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
                            XCTAssertGreaterThan(rms, 0.30, "\(label): voice on channel \(channelCount) lost")
                        }
                    }
                }
            }
        }
    }

    func testAudioTrackWriterHandlesFloat32InterleavedMatrix() throws {
        try assertAudioTrackWriterMatrix(commonFormat: .pcmFormatFloat32, interleaved: true)
    }

    func testAudioTrackWriterHandlesFloat32NonInterleavedMatrix() throws {
        try assertAudioTrackWriterMatrix(commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func testAudioTrackWriterHandlesInt16InterleavedMatrix() throws {
        try assertAudioTrackWriterMatrix(commonFormat: .pcmFormatInt16, interleaved: true)
    }

    func testAudioTrackWriterHandlesInt16NonInterleavedMatrix() throws {
        try assertAudioTrackWriterMatrix(commonFormat: .pcmFormatInt16, interleaved: false)
    }

    func testAudioTrackWriterHandlesInt32InterleavedMatrix() throws {
        try assertAudioTrackWriterMatrix(commonFormat: .pcmFormatInt32, interleaved: true)
    }

    func testAudioTrackWriterHandlesInt32NonInterleavedMatrix() throws {
        try assertAudioTrackWriterMatrix(commonFormat: .pcmFormatInt32, interleaved: false)
    }

    func testStereoDownmixKeepsMatchedVoiceLevelAndDoesNotClipFullScale() throws {
        let dir = try makeTemporaryDirectory()
        let frames = 1_600 // 100 ms at 16 kHz
        let voice = AudioTrackWriterTests.tone(frequency: Self.toneFrequency, amplitude: Self.toneAmplitude, count: frames)
        let fullScale = AudioTrackWriterTests.tone(frequency: Self.toneFrequency, amplitude: 32_000, count: frames)
        let silence = [Int16](repeating: 0, count: frames)

        func convertSamples(_ channels: [[Int16]]) throws -> [Int16] {
            let writer = try AudioTrackWriter(url: dir.appendingPathComponent("\(UUID().uuidString).caf"))
            defer { writer.close() }
            let buf = try AudioTrackWriterTests.sampleBuffer(
                channels: channels, at: 0, sampleRate: 16_000, commonFormat: .pcmFormatFloat32, interleaved: true)
            let converted = try writer.convert(buf, clock: RecordingClock(origin: HostTime(seconds: 0)))
            var out: [Int16] = []
            for piece in converted.pieces {
                let ptr = try XCTUnwrap(piece.buffer.int16ChannelData?[0])
                out.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(piece.buffer.frameLength)))
            }
            return out
        }

        let monoOut = try convertSamples([voice])
        let stereoMatchedOut = try convertSamples([voice, voice])
        let stereoRightOnlyOut = try convertSamples([silence, voice])
        let stereoFullScaleOut = try convertSamples([fullScale, fullScale])

        let monoRMS = Self.rms(monoOut.map { Float($0) / 32_768 }[...])
        let matchedRMS = Self.rms(stereoMatchedOut.map { Float($0) / 32_768 }[...])
        let rightOnlyRMS = Self.rms(stereoRightOnlyOut.map { Float($0) / 32_768 }[...])

        // Matched L+R stereo must keep the same level as mono (0.5*L + 0.5*R == voice, not summed +6 dB).
        XCTAssertEqual(matchedRMS, monoRMS, accuracy: 0.01,
                       "Matched stereo RMS \(matchedRMS) differed from mono RMS \(monoRMS)")
        // Right-only voice is attenuated by half (-6 dB) under equal-weight downmix, not dropped to 0.
        XCTAssertEqual(rightOnlyRMS, monoRMS * 0.5, accuracy: 0.01,
                       "Right-only stereo RMS \(rightOnlyRMS) expected ~\(monoRMS * 0.5)")
        // Full-scale L+R must not clip to Int16.max / Int16.min.
        let clipped = stereoFullScaleOut.filter { $0 == .max || $0 == .min }.count
        XCTAssertEqual(clipped, 0, "Matched full-scale stereo clipped \(clipped) samples")
        let fullScalePeak = stereoFullScaleOut.map { abs(Int32($0)) }.max() ?? 0
        XCTAssertEqual(Double(fullScalePeak), 32_000, accuracy: 16,
                       "Full-scale stereo peak \(fullScalePeak) should stay near 32000 without clipping")
    }

    @MainActor
    func testScreenCaptureRecordingContinuesAcrossDeviceFormatMatrix() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try ScreenCaptureRecording(meeting: meeting, clock: RecordingClock(origin: HostTime(seconds: 0))) { interruption in
            XCTFail("Recording stopped on valid format: \(interruption.reason)")
        }
        defer { recording.stop() }
        // Never started: the test invokes the sample output callback directly on the recording queue.
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)

        // Covers every channel count, rate edge, sample type, and interleaving in one continuous recording.
        let cases: [(Int, Double, AVAudioCommonFormat, Bool)] = [
            (1, 8_000, .pcmFormatInt16, true),
            (2, 16_000, .pcmFormatFloat32, false),
            (3, 24_000, .pcmFormatInt32, true),
            (4, 44_100, .pcmFormatFloat32, true),
            (5, 48_000, .pcmFormatInt16, false),
            (8, 48_000, .pcmFormatInt32, false),
            (9, 96_000, .pcmFormatFloat32, true),
        ]
        let segmentSeconds = 0.06
        let chunksPerSegment = 3
        let chunkSeconds = segmentSeconds / Double(chunksPerSegment)
        var time = 0.0

        for (channels, rate, commonFormat, interleaved) in cases {
            let chunkFrames = Int((rate * chunkSeconds).rounded())
            let fullVoice = AudioTrackWriterTests.tone(
                frequency: Self.toneFrequency, amplitude: Self.toneAmplitude,
                count: chunkFrames * chunksPerSegment, sampleRate: rate)
            let silence = [Int16](repeating: 0, count: chunkFrames)
            for chunk in 0..<chunksPerSegment {
                let start = chunk * chunkFrames
                let slice = Array(fullVoice[start..<(start + chunkFrames)])
                let channelData = Self.singleVoiceChannels(count: channels, voice: slice, silence: silence)
                let sampleBuffer = try AudioTrackWriterTests.sampleBuffer(
                    channels: channelData, at: time, sampleRate: rate,
                    commonFormat: commonFormat, interleaved: interleaved)
                recording.queue.sync {
                    recording.stream(stream, didOutputSampleBuffer: sampleBuffer, of: .microphone)
                }
                time += Double(chunkFrames) / rate
            }
        }

        XCTAssertNil(recording.endInterruption)
        XCTAssertGreaterThan(recording.audioLevels().microphone, 0)
        recording.stop()

        let url = meeting.audioURL(.microphone)
        let totalFrames = try AudioTrackWriter.frameCount(at: url)
        let expectedFrames = Int64((time * 16_000).rounded())
        XCTAssertEqual(Double(totalFrames), Double(expectedFrames), accuracy: 160,
                       "Total written length across format switches")

        let samples = try AudioTrackWriter.readSamples(from: url, frames: 0..<totalFrames)
        let segmentFrames = Int((segmentSeconds * 16_000).rounded())
        for (index, formatCase) in cases.enumerated() {
            let lo = index * segmentFrames + 80
            let hi = min(samples.count, (index + 1) * segmentFrames - 80)
            XCTAssertGreaterThan(hi, lo)
            let segmentRMS = Self.rms(samples[lo..<hi])
            let label = Self.describe(formatCase.0, formatCase.1, formatCase.2, formatCase.3)
            XCTAssertGreaterThan(segmentRMS, 0.12, "\(label): single-channel voice missing on disk")
        }
    }

    func testDictationAccumulatorHandlesFloat32Matrix() throws {
        try assertDictationAccumulatorMatrix(commonFormat: .pcmFormatFloat32)
    }

    func testDictationAccumulatorHandlesInt16Matrix() throws {
        try assertDictationAccumulatorMatrix(commonFormat: .pcmFormatInt16)
    }

    func testDictationAccumulatorHandlesInt32Matrix() throws {
        try assertDictationAccumulatorMatrix(commonFormat: .pcmFormatInt32)
    }

    @MainActor
    func testDictationMicrophoneCopiesInterleavedAndNonInterleavedMultichannelFormats() async throws {
        let cases: [(Int, Double, AVAudioCommonFormat, Bool)] = [
            (2, 48_000, .pcmFormatInt16, true),
            (4, 48_000, .pcmFormatInt16, false),
            (5, 44_100, .pcmFormatInt32, true),
            (9, 48_000, .pcmFormatFloat32, false),
        ]
        for (channelCount, rate, commonFormat, interleaved) in cases {
            let source = MatrixDictationAudioSource()
            let queue = DispatchQueue(label: "dictation.matrix.test")
            let microphone = DictationMicrophone(
                microphones: DictationTestMicrophones(), selectedMicrophone: { nil },
                authorized: { true }, makeSource: { source }, queue: queue, startMeter: { _ in {} })
            let label = Self.describe(channelCount, rate, commonFormat, interleaved)
            let capture = try microphone.begin(started: {}, level: { _ in }, failed: { failure in
                XCTFail("\(label): microphone failed with \(failure)")
            })
            await source.started.value()
            let frames = Int((rate * 0.06).rounded())
            let voice = AudioTrackWriterTests.tone(
                frequency: Self.toneFrequency, amplitude: Self.toneAmplitude,
                count: frames, sampleRate: rate)
            let silence = [Int16](repeating: 0, count: frames)
            let channels = Self.singleVoiceChannels(count: channelCount, voice: voice, silence: silence)
            source.receive?(try AudioTrackWriterTests.pcmBuffer(
                channels: channels, sampleRate: rate, commonFormat: commonFormat, interleaved: interleaved))
            capture.seal()
            let audio = try await capture.audio()
            XCTAssertEqual(Double(audio.samples.count), 960, accuracy: 32, label)
            XCTAssertGreaterThan(Self.rms(audio.samples[...]), 0.14, "\(label): voice missing after microphone copy")
            XCTAssertGreaterThan(audio.evidence.voicedSeconds, 0, label)
        }
    }

    // MARK: - Matrix runners

    private func assertAudioTrackWriterMatrix(commonFormat: AVAudioCommonFormat, interleaved: Bool) throws {
        let dir = try makeTemporaryDirectory()
        // One writer reused across all 42 format cases (each case changes format and drains at pause).
        let writer = try AudioTrackWriter(url: dir.appendingPathComponent("matrix.caf"))
        defer { writer.close() }
        let chunks = 2
        let chunkSeconds = 0.02
        let expectedFrames = 640 // 40 ms at 16 kHz
        var clock = RecordingClock(origin: HostTime(seconds: 0))
        var timeline = 0.0

        for sampleRate in Self.sampleRates {
            let chunkFrames = Int((sampleRate * chunkSeconds).rounded())
            let fullVoice = AudioTrackWriterTests.tone(
                frequency: Self.toneFrequency, amplitude: Self.toneAmplitude,
                count: chunkFrames * chunks, sampleRate: sampleRate)
            let silence = [Int16](repeating: 0, count: chunkFrames)
            for channelCount in Self.channelCounts {
                let label = Self.describe(channelCount, sampleRate, commonFormat, interleaved)
                var allSamples: [Int16] = []
                allSamples.reserveCapacity(expectedFrames + 64)

                for chunk in 0..<chunks {
                    let start = chunk * chunkFrames
                    let slice = Array(fullVoice[start..<(start + chunkFrames)])
                    let channelData = Self.singleVoiceChannels(count: channelCount, voice: slice, silence: silence)
                    let sampleBuffer = try AudioTrackWriterTests.sampleBuffer(
                        channels: channelData, at: timeline, sampleRate: sampleRate,
                        commonFormat: commonFormat, interleaved: interleaved)
                    let converted = try writer.convert(sampleBuffer, clock: clock)
                    for piece in converted.pieces {
                        let ptr = try XCTUnwrap(piece.buffer.int16ChannelData?[0], label)
                        allSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(piece.buffer.frameLength)))
                    }
                    timeline += Double(chunkFrames) / sampleRate
                }

                // Pause and send one in-pause buffer to drain and reset the converter for this format.
                clock.pause(at: HostTime(seconds: timeline))
                let tailSilence = Array(repeating: silence, count: channelCount)
                let drainTrigger = try AudioTrackWriterTests.sampleBuffer(
                    channels: tailSilence, at: timeline, sampleRate: sampleRate,
                    commonFormat: commonFormat, interleaved: interleaved)
                let drained = try writer.convert(drainTrigger, clock: clock)
                for piece in drained.pieces {
                    let ptr = try XCTUnwrap(piece.buffer.int16ChannelData?[0], label)
                    allSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(piece.buffer.frameLength)))
                }
                timeline += 0.1
                clock.resume(at: HostTime(seconds: timeline))

                XCTAssertEqual(Double(allSamples.count), Double(expectedFrames), accuracy: 32,
                               "\(label): unexpected resampled length")
                let normalized = allSamples.map { Float($0) / 32_768 }
                XCTAssertGreaterThan(Self.rms(normalized[...]), 0.14,
                                     "\(label): voice on channel \(channelCount) not heard")
            }
        }
    }

    private func assertDictationAccumulatorMatrix(commonFormat: AVAudioCommonFormat) throws {
        let chunks = 2
        let chunkSeconds = 0.02
        let expectedFrames = 640 // 40 ms at 16 kHz

        for interleaved in [true, false] {
            for sampleRate in Self.sampleRates {
                let chunkFrames = Int((sampleRate * chunkSeconds).rounded())
                let fullVoice = AudioTrackWriterTests.tone(
                    frequency: Self.toneFrequency, amplitude: Self.toneAmplitude,
                    count: chunkFrames * chunks, sampleRate: sampleRate)
                let silence = [Int16](repeating: 0, count: chunkFrames)
                for channelCount in Self.channelCounts {
                    let label = Self.describe(channelCount, sampleRate, commonFormat, interleaved)
                    let accumulator = DictationPCMAccumulator()
                    for chunk in 0..<chunks {
                        let start = chunk * chunkFrames
                        let slice = Array(fullVoice[start..<(start + chunkFrames)])
                        let channelData = Self.singleVoiceChannels(count: channelCount, voice: slice, silence: silence)
                        let pcm = try AudioTrackWriterTests.pcmBuffer(
                            channels: channelData, sampleRate: sampleRate,
                            commonFormat: commonFormat, interleaved: interleaved)
                        try accumulator.append(pcm)
                    }
                    let audio = try accumulator.finish()
                    // Upsampling 8 kHz -> 16 kHz with primeMethod = .none flushes a 64-frame (4 ms) filter tail at finish().
                    XCTAssertEqual(Double(audio.samples.count), Double(expectedFrames), accuracy: 80,
                                   "\(label): unexpected resampled length")
                    XCTAssertGreaterThan(Self.rms(audio.samples[...]), 0.14,
                                         "\(label): voice on channel \(channelCount) not heard")
                    XCTAssertGreaterThan(audio.evidence.peak, 0.2, label)
                    XCTAssertGreaterThan(audio.evidence.voicedSeconds, 0, label)
                }
            }
        }
    }

    private static func singleVoiceChannels(count: Int, voice: [Int16], silence: [Int16]) -> [[Int16]] {
        var channels = Array(repeating: silence, count: count)
        channels[count - 1] = voice
        return channels
    }

    private static func rms(_ samples: UnsafeBufferPointer<Float>) -> Double {
        guard !samples.isEmpty else { return 0 }
        let squares = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return sqrt(squares / Double(samples.count))
    }

    private static func rms(_ samples: ArraySlice<Float>) -> Double {
        guard !samples.isEmpty else { return 0 }
        let squares = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return sqrt(squares / Double(samples.count))
    }

    private static func describe(_ channels: Int, _ rate: Double, _ format: AVAudioCommonFormat, _ interleaved: Bool) -> String {
        let name = switch format {
        case .pcmFormatFloat32: "Float32"
        case .pcmFormatInt16: "Int16"
        case .pcmFormatInt32: "Int32"
        default: "\(format.rawValue)"
        }
        return "\(channels)ch \(Int(rate))Hz \(name) \(interleaved ? "interleaved" : "non-interleaved")"
    }
}

private final class MatrixDictationAudioSource: DictationAudioSource, @unchecked Sendable {
    var receive: ((AVAudioPCMBuffer) -> Void)?
    let started = AudioTestSignal()
    func start(device: String?, receive: @escaping (AVAudioPCMBuffer) -> Void, failed: @escaping () -> Void) throws {
        self.receive = receive
        Task { await started.send() }
    }
    func stop() {}
}
