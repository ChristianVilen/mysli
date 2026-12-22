import AppKit
import XCTest
@testable import Mysli

/// Seeded random state-machine tests for core stateful controllers.
/// Each test uses deterministic seeds so any failure prints its seed and reproduces on rerun.
final class StateMachineTests: XCTestCase {
    private struct SeededRNG {
        private var state: UInt64

        init(seed: UInt64) { self.state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func int(in range: Range<Int>) -> Int {
            precondition(!range.isEmpty)
            return range.lowerBound + Int(next() % UInt64(range.count))
        }

        mutating func bool() -> Bool { next() & 1 == 1 }
    }

    // MARK: - 1. RecordingClock state machine

    func testRecordingClockRandomPauseResumeCutMatchesReferenceModel() {
        struct ModelRun {
            let start: Double
            var end: Double?
        }

        for seed in UInt64(1)...20 {
            var rng = SeededRNG(seed: seed)
            let origin = Double(rng.int(in: 0..<500))
            var clock = RecordingClock(origin: HostTime(seconds: origin))
            var now = origin
            var runs = [ModelRun(start: origin, end: nil)]
            var isPaused = false
            var pinnedMappings: [(time: Double, filePos: Double?)] = []

            func modelRecordedTime(at t: Double) -> Double {
                runs.reduce(0.0) { sum, run in
                    let hi = min(run.end ?? t, t)
                    return sum + max(0.0, hi - run.start)
                }
            }

            func modelFilePosition(at t: Double) -> Double? {
                for (index, run) in runs.enumerated() {
                    let inStart = t >= run.start
                    let inEnd = run.end.map { t < $0 } ?? true
                    if inStart && inEnd {
                        return modelRecordedTime(at: t) + Double(index) * RecordingClock.resumeGap
                    }
                }
                return nil
            }

            for step in 0..<60 {
                let ctx = "seed=\(seed) step=\(step)"
                switch rng.int(in: 0..<6) {
                case 0: // Advance time
                    now += Double(rng.int(in: 1..<50)) * 0.25
                case 1: // Pause (sometimes at valid future time, sometimes at stale/duplicate time)
                    let target = rng.bool() ? now + Double(rng.int(in: 1..<10)) * 0.25 : now - 0.5
                    let lastBoundary = runs.last?.end ?? runs.last?.start ?? origin
                    let shouldSucceed = !isPaused && target > lastBoundary
                    let ok = clock.pause(at: HostTime(seconds: target))
                    XCTAssertEqual(ok, shouldSucceed, "\(ctx): pause return")
                    if shouldSucceed {
                        runs[runs.count - 1].end = target
                        isPaused = true
                        now = max(now, target)
                    }
                case 2: // Resume
                    let target = rng.bool() ? now + Double(rng.int(in: 1..<10)) * 0.25 : now - 0.5
                    let lastBoundary = runs.last?.end ?? origin
                    let shouldSucceed = isPaused && target > lastBoundary
                    let ok = clock.resume(at: HostTime(seconds: target))
                    XCTAssertEqual(ok, shouldSucceed, "\(ctx): resume return")
                    if shouldSucceed {
                        runs.append(ModelRun(start: target, end: nil))
                        isPaused = false
                        now = max(now, target)
                    }
                case 3: // Pin a point strictly before the latest committed boundary and verify it never drifts
                    let committedEnd = runs.last?.end ?? runs.last?.start ?? origin
                    if committedEnd > origin {
                        let span = max(1, Int((committedEnd - origin) * 4))
                        let sampleT = origin + Double(rng.int(in: 0..<span)) * 0.25
                        if sampleT < committedEnd {
                            pinnedMappings.append((sampleT, clock.filePosition(at: HostTime(seconds: sampleT))))
                        }
                    }
                case 4: // Cut a buffer straddling random point around now
                    let bufStart = max(0, now - Double(rng.int(in: 0..<20)) * 0.25)
                    let sampleRate = [16_000.0, 48_000.0][rng.int(in: 0..<2)]
                    let frames = rng.int(in: 160..<4_800)
                    let cut = clock.cut(start: HostTime(seconds: bufStart), frameCount: frames, sampleRate: sampleRate)
                    var prevFrameEnd = 0
                    var prevFilePos = -1.0
                    var prevRun = -1
                    for piece in cut.pieces {
                        XCTAssertGreaterThanOrEqual(piece.frames.lowerBound, prevFrameEnd, "\(ctx): overlapping cut frames")
                        XCTAssertLessThan(piece.frames.lowerBound, piece.frames.upperBound, "\(ctx): empty cut piece")
                        XCTAssertLessThanOrEqual(piece.frames.upperBound, frames, "\(ctx): cut exceeds buffer")
                        XCTAssertGreaterThan(piece.run, prevRun, "\(ctx): cut runs must strictly increase")
                        if prevFilePos >= 0 {
                            XCTAssertGreaterThanOrEqual(piece.filePosition, prevFilePos + RecordingClock.resumeGap - 0.01,
                                                        "\(ctx): cross-run piece must respect resume gap")
                        }
                        prevFrameEnd = piece.frames.upperBound
                        prevFilePos = piece.filePosition
                        prevRun = piece.run
                    }
                default: // Query monotonicity & round-trip recordedTime(atFilePosition:)
                    let t1 = origin - 2.0 + Double(rng.int(in: 0..<max(4, Int((now - origin + 5) * 4)))) * 0.25
                    let t2 = t1 + Double(rng.int(in: 0..<20)) * 0.25
                    let r1 = clock.recordedTime(at: HostTime(seconds: t1))
                    let r2 = clock.recordedTime(at: HostTime(seconds: t2))
                    XCTAssertLessThanOrEqual(r1, r2 + 1e-9, "\(ctx): recordedTime must be non-decreasing")
                    XCTAssertEqual(r1, modelRecordedTime(at: t1), accuracy: 1e-9, "\(ctx): recordedTime(t1)")
                    XCTAssertEqual(r2, modelRecordedTime(at: t2), accuracy: 1e-9, "\(ctx): recordedTime(t2)")
                    let expectedPos = modelFilePosition(at: t1)
                    let actualPos = clock.filePosition(at: HostTime(seconds: t1))
                    if let expectedPos {
                        XCTAssertEqual(actualPos ?? -1, expectedPos, accuracy: 1e-9, "\(ctx): filePosition(t1)")
                        XCTAssertEqual(clock.recordedTime(atFilePosition: expectedPos), r1, accuracy: 1e-9,
                                       "\(ctx): recordedTime(atFilePosition:) round-trip")
                    } else {
                        XCTAssertNil(actualPos, "\(ctx): filePosition must be nil outside active runs")
                    }
                }

                // Invariants after every step
                XCTAssertEqual(clock.isPaused, isPaused, "\(ctx): isPaused")
                XCTAssertEqual(clock.pauses.count, isPaused ? runs.count : runs.count - 1, "\(ctx): pause count")
                for pinned in pinnedMappings {
                    let current = clock.filePosition(at: HostTime(seconds: pinned.time))
                    if let expected = pinned.filePos {
                        XCTAssertEqual(current ?? -1, expected, accuracy: 1e-9, "\(ctx): historical filePosition drifted")
                    } else {
                        XCTAssertNil(current, "\(ctx): historical nil filePosition drifted")
                    }
                }
            }
        }
    }

    // MARK: - 2. OrdinaryWindowActivation state machine

    @MainActor
    func testOrdinaryWindowActivationRandomOpenCloseMatchesReferenceModel() {
        for seed in UInt64(1)...20 {
            var rng = SeededRNG(seed: seed)
            var policyLog: [NSApplication.ActivationPolicy] = []
            var activationCount = 0
            var pendingNextTurn: [@MainActor () -> Void] = []

            let sut = OrdinaryWindowActivation(
                setPolicy: { policyLog.append($0) },
                activateApp: { activationCount += 1 },
                nextTurn: { pendingNextTurn.append($0) }
            )
            let windows = (0..<6).map { _ in NSObject() }
            var openSet: Set<Int> = []
            var expectedPolicy: NSApplication.ActivationPolicy = .accessory
            var expectedActivations = 0
            var expectedPending = 0

            for step in 0..<100 {
                let ctx = "seed=\(seed) step=\(step)"
                switch rng.int(in: 0..<4) {
                case 0, 1: // open
                    let idx = rng.int(in: 0..<windows.count)
                    let activate = rng.bool()
                    let wasEmpty = openSet.isEmpty
                    let prevPolicyWrites = policyLog.count
                    openSet.insert(idx)
                    sut.open(windows[idx], activate: activate)
                    if wasEmpty {
                        expectedPolicy = .regular
                        XCTAssertEqual(policyLog.count, prevPolicyWrites + 1, "\(ctx): empty->non-empty must setPolicy once")
                        XCTAssertEqual(policyLog.last, .regular, "\(ctx): must transition to .regular")
                        if activate { expectedPending += 1 }
                    } else {
                        XCTAssertEqual(policyLog.count, prevPolicyWrites, "\(ctx): already regular must not rewrite policy")
                        if activate { expectedActivations += 1 }
                    }
                case 2: // close
                    let idx = rng.int(in: 0..<windows.count)
                    let removed = openSet.remove(idx) != nil
                    let prevPolicyWrites = policyLog.count
                    sut.close(windows[idx])
                    if removed && openSet.isEmpty {
                        expectedPolicy = .accessory
                        XCTAssertEqual(policyLog.count, prevPolicyWrites + 1, "\(ctx): non-empty->empty must setPolicy once")
                        XCTAssertEqual(policyLog.last, .accessory, "\(ctx): must transition to .accessory")
                    } else {
                        XCTAssertEqual(policyLog.count, prevPolicyWrites, "\(ctx): non-emptying close must not change policy")
                    }
                default: // flush one queued nextTurn callback
                    if !pendingNextTurn.isEmpty {
                        let work = pendingNextTurn.removeFirst()
                        expectedPending -= 1
                        expectedActivations += 1
                        work()
                    }
                }

                XCTAssertEqual(sut.hasOpenWindows, !openSet.isEmpty, "\(ctx): hasOpenWindows")
                XCTAssertEqual(activationCount, expectedActivations, "\(ctx): activationCount")
                XCTAssertEqual(pendingNextTurn.count, expectedPending, "\(ctx): pending nextTurn count")
                if let last = policyLog.last {
                    XCTAssertEqual(last, expectedPolicy, "\(ctx): last policy matches model")
                } else {
                    XCTAssertEqual(expectedPolicy, .accessory, "\(ctx): no policy writes only while accessory")
                }
            }
        }
    }

    // MARK: - 3. MeetingRecorder state machine

    @MainActor
    func testMeetingRecorderRandomLifecycleMaintainsSleepLockAndPhaseInvariants() async throws {
        let baseDir = try makeTemporaryDirectory()
        for seed in UInt64(1)...10 {
            var rng = SeededRNG(seed: seed)
            let root = baseDir.appendingPathComponent("seed-\(seed)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

            let capture = FakeMeetingAudioCapture()
            let sleepPreventer = FakeSleepPreventer()
            var hostSeconds = 100.0
            var noticeCloses: [@MainActor () -> Void] = []
            var dateMinute = 0

            let recorder = MeetingRecorder(
                permissions: PermissionsManager(accessibilityTrust: { .wholeMac }, hasScreenCaptureAccess: { true },
                                                microphoneAccess: { .granted }),
                root: { root },
                capture: capture,
                liveTranscriber: FakeLiveTranscriber(),
                notifier: FakeNotifier(),
                sleepPreventer: sleepPreventer,
                alertStartFailure: { _, _ in .dismiss },
                now: {
                    dateMinute += 1
                    return Date(timeIntervalSince1970: 1_766_000_000 + Double(dateMinute * 60))
                },
                hostNow: { HostTime(seconds: hostSeconds) },
                closeSavedNoticeLater: { noticeCloses.append($0) },
                limitStart: { _ in }
            )
            defer { recorder.shutDown() }

            var endedFolders: [MeetingFolder] = []
            recorder.onEnded = { endedFolders.append($0.folder) }
            var userHidControls = false

            for step in 0..<30 {
                let ctx = "seed=\(seed) step=\(step)"
                hostSeconds += Double(rng.int(in: 1..<15))

                switch rng.int(in: 0..<9) {
                case 0: // Start recording
                    capture.startError = nil
                    if await recorder.startRecording(title: "Call \(step)") != nil {
                        userHidControls = false
                    }
                case 1: // Start recording with capture failure
                    capture.startError = NSError(domain: "StateMachine", code: 1)
                    _ = await recorder.startRecording(title: "Failed \(step)")
                    capture.startError = nil
                case 2: // Pause
                    recorder.pause()
                case 3: // Resume
                    recorder.resume()
                case 4: // Dismiss/show controls
                    if rng.bool() {
                        recorder.dismissControls()
                        if recorder.phase.isCapturing { userHidControls = true }
                    } else {
                        recorder.showControls()
                        if recorder.phase.isCapturing { userHidControls = false }
                    }
                case 5: // Interrupt active recording
                    if recorder.phase.isCapturing {
                        capture.recordings.last?.stop()
                        capture.interrupt(reason: "Device disconnected")
                        userHidControls = false
                    }
                case 6: // Stop recording
                    recorder.stopRecording()
                    userHidControls = false
                case 7: // Expire pending saved notice
                    if !noticeCloses.isEmpty {
                        noticeCloses.removeFirst()()
                    }
                default: // Shut down (simulates quit)
                    recorder.shutDown()
                    userHidControls = false
                }

                // Core invariants after every step:
                XCTAssertEqual(sleepPreventer.isPreventing, recorder.phase == .recording,
                               "\(ctx): sleep assertion must be held iff actively recording (phase=\(recorder.phase))")
                XCTAssertEqual(recorder.activeMeeting != nil, recorder.phase.isCapturing,
                               "\(ctx): activeMeeting must exist iff capturing")

                switch recorder.phase {
                case .recording:
                    XCTAssertEqual(recorder.controls?.status, userHidControls ? nil : .recording, "\(ctx): controls status")
                case .paused:
                    XCTAssertEqual(recorder.controls?.status, userHidControls ? nil : .paused, "\(ctx): controls status")
                case .idle:
                    if let status = recorder.controls?.status {
                        switch status {
                        case .saved, .interrupted: break
                        default: XCTFail("\(ctx): unexpected idle controls status \(status)")
                        }
                    }
                    // Every handle created so far must have been stopped when idle.
                    for (idx, handle) in capture.recordings.enumerated() {
                        XCTAssertGreaterThanOrEqual(handle.stopCount, 1, "\(ctx): recording \(idx) leaked unstopped while idle")
                    }
                case .starting:
                    break
                }
            }

            recorder.shutDown()
            XCTAssertEqual(recorder.phase, .idle, "seed=\(seed): shutDown must leave recorder idle")
            XCTAssertFalse(sleepPreventer.isPreventing, "seed=\(seed): shutDown must release sleep assertion")
            // Every ended folder's lock must be released so MeetingProcessor can lock it.
            for folder in endedFolders {
                let lock = try folder.lock()
                XCTAssertNotNil(lock, "seed=\(seed): ended folder \(folder.name) remained locked after recording ended")
            }
        }
    }

    // MARK: - 4. DictationController state machine

    @MainActor
    func testDictationControllerRandomLifecycleMaintainsPresentationAndCleanupInvariants() async {
        for seed in UInt64(1)...10 {
            var rng = SeededRNG(seed: seed)
            let fixture = DictationFixture()
            var isEnabled = false
            var hasAccess = true

            for step in 0..<30 {
                let ctx = "seed=\(seed) step=\(step)"
                switch rng.int(in: 0..<9) {
                case 0: // Enable
                    fixture.controller.setEnabled(true)
                    isEnabled = true
                    await Task.yield()
                case 1: // Disable
                    fixture.controller.setEnabled(false)
                    isEnabled = false
                case 2: // Press key
                    fixture.controller.receive(.pressed)
                case 3: // Release key + advance past release tail
                    fixture.controller.receive(.released)
                    fixture.clock.advance(to: fixture.clock.now + 0.2)
                    await Task.yield()
                case 4: // Cancel
                    fixture.controller.receive(.cancelled)
                case 5: // Advance clock (fires timers / notices)
                    fixture.clock.advance(to: fixture.clock.now + Double(rng.int(in: 1..<10)))
                    await Task.yield()
                case 6: // Microphone failure during active capture
                    fixture.recorder.failed?(.device)
                case 7: // Toggle permission access
                    hasAccess.toggle()
                    fixture.controller.setAccess(hasAccess)
                default: // Replay last dictation
                    fixture.controller.pasteLastAgain()
                    await Task.yield()
                }

                let presentation = fixture.controller.presentation
                if !isEnabled {
                    XCTAssertEqual(presentation, .disabled, "\(ctx): disabled controller must present .disabled")
                    XCTAssertFalse(fixture.controller.isListening, "\(ctx): cannot listen while disabled")
                    XCTAssertFalse(fixture.controller.canPasteLast, "\(ctx): cannot pasteLast while disabled")
                    XCTAssertFalse(fixture.keys.cancellable, "\(ctx): Escape must not stay reserved while disabled")
                }

                if case .listening = presentation {
                    XCTAssertTrue(fixture.controller.isListening, "\(ctx): isListening must match .listening")
                } else {
                    XCTAssertFalse(fixture.controller.isListening, "\(ctx): isListening must be false outside .listening")
                }

                if case .idle = presentation {
                    XCTAssertFalse(fixture.keys.cancellable, "\(ctx): Escape must not stay reserved while idle")
                }

                if !hasAccess || fixture.controller.lastDictation == nil || fixture.controller.isListening {
                    XCTAssertFalse(fixture.controller.canPasteLast, "\(ctx): canPasteLast must respect access, history, and listening")
                }
            }

            fixture.controller.shutDownForTermination()
            XCTAssertFalse(fixture.controller.isListening, "seed=\(seed): termination must stop listening")
            XCTAssertFalse(fixture.keys.cancellable, "seed=\(seed): termination must release Escape reservation")
            for (idx, capture) in fixture.recorder.captures.enumerated() {
                XCTAssertTrue(capture.sealed || capture.cancelled,
                              "seed=\(seed): capture \(idx) was neither sealed nor cancelled by termination")
            }
        }
    }
}
