import XCTest
@testable import Mysli

@MainActor
final class UpdateRelaunchGateTests: XCTestCase {
    private var activity = UpdateRelaunchGate.Activity()
    private var checks: [@MainActor () -> Void] = []
    private var relaunches = 0

    private func makeGate() -> UpdateRelaunchGate {
        UpdateRelaunchGate(activity: { [unowned self] in activity },
                           schedule: { [unowned self] _, check in checks.append(check) })
    }

    private func runDueChecks() {
        let due = checks
        checks = []
        due.forEach { $0() }
    }

    func testEachBusyReasonAlonePostponesTheRelaunch() {
        let reasons: [UpdateRelaunchGate.Activity] = [
            .init(recorder: .starting), .init(recorder: .recording), .init(recorder: .paused),
            .init(dictation: .listening(level: 0, warning: false, microphone: nil)),
            .init(dictation: .transcribing), .init(dictation: .polishing),
            .init(pasteRestoreOwed: true), .init(processingMeetings: true)
        ]
        for reason in reasons {
            activity = reason
            XCTAssertTrue(makeGate().shouldPostpone { XCTFail("Mysli is busy") }, "\(reason)")
        }
    }

    func testAnIdleMysliDoesNotPostponeTheRelaunch() {
        let dictations: [DictationPresentation] = [.disabled, .loading, .idle, .noSpeech(microphone: nil), .unpolished, .error]
        for dictation in dictations {
            activity = .init(dictation: dictation)
            XCTAssertFalse(makeGate().shouldPostpone { XCTFail("Sparkle relaunches by itself") }, "\(dictation)")
            XCTAssertTrue(checks.isEmpty)
        }
    }

    func testThePostponedRelaunchRunsOnceWhenTheLastBusyReasonEnds() {
        activity = .init(recorder: .paused, processingMeetings: true)
        let gate = makeGate()
        XCTAssertTrue(gate.shouldPostpone { [unowned self] in relaunches += 1 })
        runDueChecks()
        XCTAssertEqual(relaunches, 0)

        activity.recorder = .idle
        runDueChecks()
        XCTAssertEqual(relaunches, 0, "Meeting processing still runs")

        activity.processingMeetings = false
        runDueChecks()
        XCTAssertEqual(relaunches, 1)

        activity.dictation = .transcribing
        runDueChecks()
        activity.dictation = .idle
        runDueChecks()
        XCTAssertEqual(relaunches, 1)
        XCTAssertTrue(checks.isEmpty, "Nothing is checked after the relaunch")
    }
}
