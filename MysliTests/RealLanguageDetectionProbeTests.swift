import XCTest
@testable import Mysli

/// Opt-in real-model probe. It measures how often Whisper's spoken-language detection is wrong,
/// and with what probability, on your own recordings. Use the numbers to pick the confidence
/// limit of the live translation guard. It never downloads a model and skips during `just test`
/// unless `MYSLI_LANGUAGE_PROBE_AUDIO` names a folder of 16 kHz Int16 mono `.caf` files:
///
///     TEST_RUNNER_MYSLI_LANGUAGE_PROBE_AUDIO="$HOME/mysli-language-probe" xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/RealLanguageDetectionProbeTests
///
/// The true language comes from the file name: the part before the first `-` or `.`, lowercased.
/// `english` or `en` is "en", `finnish` or `fi` is "fi", `swedish` or `sv` is "sv", and any other
/// Whisper language code is itself. A file with another prefix is skipped. Examples:
/// `english.caf`, `english-teams.caf`, `fi-standup.caf`. The report goes to the terminal
/// (lines with the prefix `LANGPROBE `) and to `language-probe-report.txt` in the folder.
final class RealLanguageDetectionProbeTests: XCTestCase {
    private struct Measured {
        let start: Int
        let top: String
        let probability: Double?
    }

    private static let windowSeconds = [2, 6, 12, 30]
    private static let limits: [Double] = [0.5, 0.6, 0.7, 0.8, 0.85, 0.9, 0.95]
    private static let sampleRate = 16_000

    func testProbeLanguageDetectionOnOwnRecordings() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_LANGUAGE_PROBE_AUDIO"], !path.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_MYSLI_LANGUAGE_PROBE_AUDIO to a folder of .caf files to run the language probe.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let transcriber = WhisperKitTranscriber()
        let needsDownload = try await transcriber.needsDownload(for: .automatic)
        try XCTSkipIf(needsDownload, "Whisper speech model is not installed on this Mac.")
        let session = try await transcriber.loadSamples(for: .automatic)

        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "caf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let silenceLimit = await MainActor.run { LiveRemoteWhisperWorker.silencePeakThreshold }
        var lines: [String] = []
        var totalMeasured = 0
        for file in files {
            let name = file.lastPathComponent
            guard let truth = Self.trueLanguage(fileName: name) else {
                lines.append("\(name): skipped, the name does not start with a language")
                continue
            }
            let frames = try AudioTrackWriter.frameCount(at: file)
            let samples = try AudioTrackWriter.readSamples(from: file, frames: 0..<frames)
            lines.append("")
            lines.append("\(name)  truth=\(truth)  \(samples.count / Self.sampleRate) s")
            for seconds in Self.windowSeconds {
                var measured: [Measured] = []
                var silent = 0
                var missingProbability = 0
                for (start, window) in Self.windows(of: samples, seconds: seconds) {
                    if (window.lazy.map { abs($0) }.max() ?? 0) < silenceLimit {
                        silent += 1
                        continue
                    }
                    guard let detection = try await session.detectLanguage(samples: window, priority: false) else { continue }
                    let logProbability = detection.logProbabilities[detection.topLanguage]
                    if logProbability == nil { missingProbability += 1 }
                    measured.append(Measured(start: start, top: detection.topLanguage,
                                             probability: logProbability.map { exp(Double($0)) }))
                }
                totalMeasured += measured.count
                lines += Self.report(measured, silent: silent, missingProbability: missingProbability,
                                     truth: truth, seconds: seconds)
            }
        }

        let report = lines.joined(separator: "\n") + "\n"
        for line in lines { print("LANGPROBE " + line) }
        try report.write(to: folder.appendingPathComponent("language-probe-report.txt"),
                         atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(totalMeasured, 0, "No window was measured. Check the .caf files in \(folder.path).")
    }

    private static func trueLanguage(fileName: String) -> String? {
        let prefix = fileName.prefix { $0 != "-" && $0 != "." }.lowercased()
        switch prefix {
        case "english", "en": return "en"
        case "finnish", "fi": return "fi"
        case "swedish", "sv": return "sv"
        default: return WhisperKitTranscriber.supportedLanguageCodes.contains(prefix) ? prefix : nil
        }
    }

    /// Consecutive windows from the start, as (start second, samples). A last window that is shorter is dropped.
    private static func windows(of samples: [Float], seconds: Int) -> [(Int, [Float])] {
        let length = seconds * sampleRate
        return stride(from: 0, through: samples.count - length, by: length).map {
            ($0 / sampleRate, Array(samples[$0..<$0 + length]))
        }
    }

    private static func report(_ measured: [Measured], silent: Int, missingProbability: Int,
                               truth: String, seconds: Int) -> [String] {
        let correct = measured.filter { $0.top == truth }.count
        let percent = measured.isEmpty ? 0 : 100 * Double(correct) / Double(measured.count)
        var out = ["  \(seconds) s windows: measured \(measured.count), silent \(silent), top == truth \(correct) (\(String(format: "%.0f", percent))%)"]
        if missingProbability > 0 {
            out.append("    no probability for top language: \(missingProbability)")
        }
        let correctProbabilities = measured.filter { $0.top == truth }.compactMap(\.probability).sorted()
        if let lowest = correctProbabilities.first {
            let middle = correctProbabilities[correctProbabilities.count / 2]
            out.append("    p when correct: lowest \(String(format: "%.3f", lowest)), middle \(String(format: "%.3f", middle))")
        }
        for limit in limits {
            let label = String(format: "%.2f", limit)
            let atLimit = measured.filter { ($0.probability ?? 0) >= limit }
            if truth == "en" {
                let wrong = atLimit.filter { $0.top != "en" }.count
                out.append("    limit \(label): wrongly foreign \(wrong)")
            } else {
                let passes = atLimit.filter { $0.top == truth }.count
                out.append("    limit \(label): passes \(passes), blocked \(measured.count - passes)")
            }
        }
        for window in measured where window.top != truth {
            let p = window.probability.map { String(format: "%.3f", $0) } ?? "none"
            out.append("    wrong: start \(window.start) s, top \(window.top), p \(p)")
        }
        return out
    }
}
