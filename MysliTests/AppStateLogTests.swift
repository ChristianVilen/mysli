import XCTest
import os
@testable import Mysli

@MainActor
final class AppStateLogTests: XCTestCase {
    private let lines = OSAllocatedUnfairLock(initialState: [LogLine]())
    private var pending: [Int: @MainActor () -> Void] = [:]
    private var scheduled = 0
    private var state = AppStateLog.Setup(
        tools: [.meetings, .dictation], summaryTool: .claude, polishTool: .localOnly, meetingLanguage: .automatic,
        dictationLanguage: .automatic, keys: [.anthropic: .saved, .google: .unreadable], speechModels: .checking)
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testSetupChangesThatComeTogetherMakeOneLineAndTheSameStateMakesNone() {
        let log = makeLog()
        log.setupMayHaveChanged()
        state.speechModels = .ready
        log.setupMayHaveChanged()
        XCTAssertEqual(messages, [])
        settle()
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.contains("speech models=ready") == true, "\(messages)")

        log.setupMayHaveChanged()
        settle()
        XCTAssertEqual(messages.count, 1)

        state.keys[.google] = .missing
        log.setupMayHaveChanged()
        settle()
        XCTAssertEqual(messages.count, 2)
    }

    func testSetupLineLeavesOutTheTextOfASpeechModelFailure() {
        let log = makeLog()
        for (failure, name) in [(SpeechModelState.failed("/Users/anna/secret"), "failed"),
                                (.unsupported("Annas language"), "unsupported")] {
            state.speechModels = failure
            log.setupMayHaveChanged()
            settle()
            XCTAssertTrue(messages.last?.hasSuffix("speech models=\(name)") == true, "\(messages)")
        }
    }

    func testLogsEachStateOfTheAccessibilityPermission() {
        func snapshot(_ trust: AccessibilityTrust) -> PermissionSnapshot {
            PermissionSnapshot(accessibilityTrust: trust, screenRecording: true, microphone: .granted,
                               calendar: .full, notifications: .granted)
        }
        let log = makeLog()
        log.permissionsAtLaunch(snapshot(.someApps))
        XCTAssertTrue(messages.first?.hasPrefix("Permissions: accessibility=someApps, ") == true, "\(messages)")
        for trust in [AccessibilityTrust.someApps, .off, .someApps, .wholeMac] { log.permissionsChanged(snapshot(trust)) }
        XCTAssertEqual(messages.dropFirst(), ["Permission changed: accessibility=missing",
                                              "Permission changed: accessibility=someApps",
                                              "Permission changed: accessibility=granted"])
    }

    func testReportsAPreviousRunWithoutAQuitLine() async throws {
        try put("Mysli-2026-12-20.log", """
            2026-12-20 08:00:00.000 +0000 [41] notice app: Mysli launched: version 1.0.0
            2026-12-20 09:30:00.000 +0000 [41] info meeting: Recording started

            """)
        // The new run already wrote its own first line, in the file of a new day.
        try put("Mysli-2026-12-21.log", "2026-12-21 08:00:00.000 +0000 [42] notice app: Mysli launched: version 1.0.0\n")
        await previousRun(isRunning: false)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.contains("[41]") == true && messages.first?.contains("2026-12-20T09:30:00Z") == true, "\(messages)")
    }

    func testSaysNothingAfterANormalQuitOrWithoutAnEarlierRun() async throws {
        await previousRun(isRunning: false)
        // A background task can still write a line after the quit line.
        try put("Mysli-2026-12-21.log", """
            2026-12-21 07:59:00.000 +0000 [41] notice app: \(AppStateLog.quitLine)
            2026-12-21 07:59:00.001 +0000 [41] info meeting: Late line
            2026-12-21 08:00:00.000 +0000 [42] notice app: Mysli launched: version 1.0.0

            """)
        await previousRun(isRunning: false)
        XCTAssertEqual(messages, [])
    }

    func testASecondCopyThatStillRunsIsNoFailedRun() async throws {
        try put("Mysli-2026-12-21.log", "2026-12-21 07:59:00.000 +0000 [41] info meeting: Recording started\n")
        await previousRun(isRunning: true)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.hasPrefix("Another copy") == true, "\(messages)")
    }

    private var messages: [String] { lines.withLock { $0.map(\.message) } }

    private func makeLog() -> AppStateLog {
        AppStateLog(setup: { self.state }, schedule: { _, work in
            self.scheduled += 1
            let id = self.scheduled
            self.pending[id] = work
            return { self.pending[id] = nil }
        }, log: Log(category: "app", output: LogOutput(unified: { [lines] line in lines.withLock { $0.append(line) } })))
    }

    private func settle() {
        let due = pending.values
        pending = [:]
        for work in due { work() }
    }

    private func previousRun(isRunning: Bool) async {
        await makeLog().logPreviousRun(from: LogFileReader(folder: folder, timeZone: { .gmt }), processID: 42,
                                       isRunning: { _ in isRunning }).value
    }

    private func put(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }
}
