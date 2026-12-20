import XCTest
@testable import Mysli

/// Opt-in real-model probe for Apple's on-device FoundationModels framework.
/// Measures response time and `DictationText.accept` on realistic dictation polish inputs using
/// `DictationClaudeWire.instructions`. Skips during `just test` unless enabled:
///
///     TEST_RUNNER_MYSLI_ON_DEVICE_POLISH_PROBE=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/RealOnDevicePolishTests
final class RealOnDevicePolishTests: XCTestCase {
    private struct Case {
        let name: String
        let localText: String
        let spellings: [String]
        let appName: String
        let precedingText: String?
    }

    private static let cases: [Case] = [
        Case(
            name: "short",
            localText: "Hey Anna can we move the call to three thirty.",
            spellings: ["Anna", "Konvio", "Mysli", "Brightlane"],
            appName: "Slack",
            precedingText: "Let me know what time works for you today."
        ),
        Case(
            name: "short-multiline",
            localText: "Hi Anna,\n\nAre you free tomorrow at two.",
            spellings: ["Anna", "Konvio", "Mysli"],
            appName: "Mail",
            precedingText: nil
        ),
        Case(
            name: "medium",
            localText: "I checked the Convio logs this morning and the timeout happens right after the Brightlane gateway reconnects, no, right before it reconnects. Can you ask Jyri to check whether the retry limit changed in yesterday's build.",
            spellings: ["Konvio", "Brightlane", "Jyri", "Aino", "Mysli", "WhisperKit", "Starlink", "Conetic"],
            appName: "Slack",
            precedingText: "We saw two errors on the staging cluster overnight and need to know if this blocks the Friday release."
        ),
        Case(
            name: "long",
            localText: """
                Thanks everyone for joining the review today. We went through the Convio release checklist and most items are already green, though we still need to confirm the audio routing on external displays before Friday.

                Aino is going to run the final check on the Brightlane test rig tomorrow morning and share the numbers in Slack. Jyri will update the deployment notes so support knows what changed since the last build.

                If anything blocks the rollout please flag it before noon so we can decide whether to hold the release until Monday morning. Otherwise we stick with the current schedule and ship right after lunch.
                """,
            spellings: [
                "Konvio", "Brightlane", "Aino", "Jyri", "Mysli", "WhisperKit", "SpeakerKit",
                "Starlink", "Conetic", "Sparkle", "Homebrew", "Keychain", "EventKit", "AppKit"
            ],
            appName: "Mail",
            precedingText: "Subject: Friday release status\n\nHi team,\n\nHere is a quick summary from the afternoon sync."
        )
    ]

    func testMeasureOnDeviceDictationPolish() async throws {
        guard ProcessInfo.processInfo.environment["MYSLI_ON_DEVICE_POLISH_PROBE"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_MYSLI_ON_DEVICE_POLISH_PROBE=1 to run the on-device polish probe.")
        }

        let polisher = AppleOnDevicePolisher()
        print("ONDEVICE availability=\(polisher.availabilityDescription) isAvailable=\(polisher.isAvailable) contextSize=\(polisher.contextSize)")
        guard polisher.isAvailable else {
            XCTFail("On-device model is not available on this Mac: \(polisher.availabilityDescription)")
            return
        }

        var allPassed = true
        for sample in Self.cases {
            let baseline = try XCTUnwrap(PasteText(sample.localText))
            let request = DictationPolishRequest(
                localText: baseline,
                correctSpellings: sample.spellings,
                appName: sample.appName,
                precedingText: sample.precedingText,
                isEnglish: true
            )
            let content = try DictationClaudeWire.content(request)
            let deadline = await MainActor.run { DictationPolisher.deadline(for: baseline) }

            let start = ContinuousClock.now
            do {
                let output = try await polisher.respond(instructions: DictationClaudeWire.instructions, prompt: content)
                let elapsed = start.duration(to: .now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                let accepted = DictationText.accept(output, baseline: baseline, isEnglish: true)
                let withinDeadline = seconds <= deadline
                let ok = accepted != nil && withinDeadline
                if !ok { allPassed = false }
                print(String(
                    format: "ONDEVICE case=%@ chars=%d elapsed=%.3fs deadline=%.1fs withinDeadline=%@ accepted=%@",
                    sample.name, baseline.value.count, seconds, deadline,
                    withinDeadline ? "true" : "false",
                    accepted != nil ? "true" : "false"
                ))
                if accepted == nil {
                    print("ONDEVICE   baseline: \(baseline.value.debugDescription)")
                    print("ONDEVICE   output:   \(output.debugDescription)")
                } else {
                    print("ONDEVICE   output:   \(accepted!.value.debugDescription)")
                }
            } catch {
                let elapsed = start.duration(to: .now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                allPassed = false
                print(String(
                    format: "ONDEVICE case=%@ chars=%d elapsed=%.3fs deadline=%.1fs ERROR=%@",
                    sample.name, baseline.value.count, seconds, deadline, String(describing: error)
                ))
            }
        }
        XCTAssertTrue(allPassed, "One or more on-device polish inputs missed the deadline or were rejected by DictationText.accept.")
    }
}
