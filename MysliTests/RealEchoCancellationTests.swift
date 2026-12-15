import AVFAudio
import XCTest
@testable import Mysli

/// Benchmarks acoustic echo cancellation on a real meeting folder containing raw speaker + mic
/// tracks (`me.caf` + `them.caf`, either directly or inside `audio/`, or `microphone.caf` +
/// `system.caf`). Skipped unless MYSLI_ECHO_AUDIO is set. xcodebuild passes MYSLI_ variables to
/// tests only with a TEST_RUNNER_ prefix:
///
///     TEST_RUNNER_MYSLI_ECHO_AUDIO="$HOME/mysli-meetings/<meeting folder>" \
///     TEST_RUNNER_MYSLI_ECHO_OUT="/tmp/echo-check" \
///     xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/RealEchoCancellationTests
final class RealEchoCancellationTests: XCTestCase {
    func testBenchmarkEchoCancellationOnRealMeetingAudio() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let audioPath = environment["MYSLI_ECHO_AUDIO"], !audioPath.isEmpty else {
            throw XCTSkip("Set MYSLI_ECHO_AUDIO to a folder containing me.caf/them.caf or microphone.caf/system.caf.")
        }

        let root = URL(fileURLWithPath: audioPath, isDirectory: true)
        let (systemURL, micURL) = try resolveTrackPair(in: root)
        let system = try readInt16Samples(from: systemURL)
        let mic = try readInt16Samples(from: micURL)
        let count = min(system.count, mic.count)
        XCTAssertGreaterThan(count, 0, "Tracks must contain audio samples")

        let canceller = MeetingEchoCanceller()
        var cleaned = [Int16](repeating: 0, count: count)
        var emittedCount = 0
        let chunkSize = 320 // 20 ms buffers at 16 kHz

        let clock = ContinuousClock()
        let start = clock.now
        func store(_ chunks: [CleanedAudioChunk]) {
            for chunk in chunks {
                let offset = Int(chunk.startSample)
                XCTAssertGreaterThanOrEqual(offset, 0)
                XCTAssertLessThanOrEqual(offset + chunk.samples.count, count)
                for (i, sample) in chunk.samples.enumerated() where offset + i >= 0 && offset + i < count {
                    cleaned[offset + i] = sample
                }
                emittedCount += chunk.samples.count
            }
        }
        for pos in stride(from: 0, to: count, by: chunkSize) {
            let end = min(pos + chunkSize, count)
            store(canceller.feedSystem(Array(system[pos..<end]), at: Int64(pos), run: 0))
            store(canceller.feedMicrophone(Array(mic[pos..<end]), at: Int64(pos), run: 0))
        }
        store(canceller.flush())
        let elapsed = clock.now - start

        XCTAssertEqual(emittedCount, count, "Every microphone sample should be emitted once")

        let audioSeconds = Double(count) / Double(MeetingEchoCanceller.sampleRate)
        let wallSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let beforeRMS = rmsDBFS(mic[0..<count])
        let afterRMS = rmsDBFS(cleaned[0..<count])
        let overallERLE = erleDB(before: mic[0..<count], after: cleaned[0..<count])
        let activeSystemERLE = activeSystemWindowERLE(system: system[0..<count], before: mic[0..<count], after: cleaned[0..<count])

        let delayText: String
        if let estimated = canceller.lastEstimatedDelaySamples {
            let ms = Double(estimated) * 1_000 / Double(MeetingEchoCanceller.sampleRate)
            delayText = "\(estimated) samples (\(String(format: "%.1f", ms)) ms, PSR=\(String(format: "%.1f", canceller.lastDelayConfidence)))"
        } else {
            delayText = "none (no confident acoustic peak detected)"
        }
        let coarseMs = Double(canceller.coarseDelaySamples) * 1_000 / Double(MeetingEchoCanceller.sampleRate)

        let report = """
        source: \(root.path)
        duration: \(String(format: "%.2f", audioSeconds)) s
        wall time: \(String(format: "%.3f", wallSeconds)) s (\(String(format: "%.1f", audioSeconds / max(wallSeconds, 1e-6)))x realtime)
        estimated delay: \(delayText)
        applied coarse delay: \(canceller.coarseDelaySamples) samples (\(String(format: "%.1f", coarseMs)) ms)
        mic RMS before: \(String(format: "%.1f", beforeRMS)) dBFS
        mic RMS after:  \(String(format: "%.1f", afterRMS)) dBFS
        overall ERLE:   \(String(format: "%.1f", overallERLE)) dB
        active-system ERLE: \(activeSystemERLE.map { String(format: "%.1f dB", $0) } ?? "n/a")
        """
        print(report)

        if let outputPath = environment["MYSLI_ECHO_OUT"], !outputPath.isEmpty {
            let outDir = URL(fileURLWithPath: outputPath, isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            try writeInt16CAF(cleaned, to: outDir.appendingPathComponent("me-cleaned.caf"))
            try (report + "\n").write(to: outDir.appendingPathComponent("echo-benchmark.txt"),
                                       atomically: true, encoding: .utf8)
        }
    }

    private func resolveTrackPair(in folder: URL) throws -> (system: URL, mic: URL) {
        let fm = FileManager.default
        let candidates: [(URL, URL)] = [
            (folder.appendingPathComponent("audio/them.caf"), folder.appendingPathComponent("audio/me.caf")),
            (folder.appendingPathComponent("them.caf"), folder.appendingPathComponent("me.caf")),
            (folder.appendingPathComponent("audio/system.caf"), folder.appendingPathComponent("audio/microphone.caf")),
            (folder.appendingPathComponent("system.caf"), folder.appendingPathComponent("microphone.caf")),
        ]
        for pair in candidates {
            if fm.fileExists(atPath: pair.0.path) && fm.fileExists(atPath: pair.1.path) {
                return pair
            }
        }
        throw NSError(domain: "RealEchoCancellationTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Could not find them.caf+me.caf or system.caf+microphone.caf in \(folder.path)"])
    }

    private func readInt16Samples(from url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        XCTAssertEqual(file.processingFormat.sampleRate, Double(MeetingEchoCanceller.sampleRate))
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        var samples: [Int16] = []
        samples.reserveCapacity(Int(file.length))
        while file.framePosition < file.length {
            try file.read(into: chunk)
            guard chunk.frameLength > 0 else { break }
            samples.append(contentsOf: UnsafeBufferPointer(start: try XCTUnwrap(chunk.int16ChannelData)[0],
                                                           count: Int(chunk.frameLength)))
        }
        return samples
    }

    private func writeInt16CAF(_ samples: [Int16], to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let format = AudioTrackWriter.fileFormat
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        let chunkSize = 16_000
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkSize)))
        for start in stride(from: 0, to: samples.count, by: chunkSize) {
            let count = min(chunkSize, samples.count - start)
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { src in
                buffer.int16ChannelData![0].update(from: src.baseAddress!.advanced(by: start), count: count)
            }
            try file.write(from: buffer)
        }
        file.close()
    }

    private func rmsDBFS(_ samples: ArraySlice<Int16>) -> Double {
        let power = meanPower(samples)
        let normalized = sqrt(power) / 32_768.0
        return normalized > 0 ? 20.0 * log10(normalized) : -.infinity
    }

    private func erleDB(before: ArraySlice<Int16>, after: ArraySlice<Int16>) -> Double {
        let pBefore = meanPower(before)
        let pAfter = meanPower(after)
        return 10.0 * log10(pBefore / max(pAfter, 1e-9))
    }

    /// Computes ERLE across 100 ms windows where system audio is active (> -35 dBFS).
    private func activeSystemWindowERLE(system: ArraySlice<Int16>, before: ArraySlice<Int16>, after: ArraySlice<Int16>) -> Double? {
        let window = 1_600
        guard system.count >= window else { return nil }
        let activeThresholdPower = pow(32_768.0 * pow(10.0, -35.0 / 20.0), 2)
        var beforeSum = 0.0
        var afterSum = 0.0
        var windows = 0
        for start in stride(from: system.startIndex, through: system.endIndex - window, by: window) {
            let range = start..<(start + window)
            guard meanPower(system[range]) >= activeThresholdPower else { continue }
            beforeSum += meanPower(before[range])
            afterSum += meanPower(after[range])
            windows += 1
        }
        guard windows > 0 && beforeSum > 0 else { return nil }
        return 10.0 * log10(beforeSum / max(afterSum, 1e-9))
    }

    private func meanPower(_ samples: ArraySlice<Int16>) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return sum / Double(samples.count)
    }
}
