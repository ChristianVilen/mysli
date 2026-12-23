import CoreMedia
import ScreenCaptureKit
import XCTest
import os
@testable import Mysli

@MainActor
final class MicrophoneSwitchTests: XCTestCase {
    private let updates = FakeMicrophoneUpdates()
    private let logged = OSAllocatedUnfairLock(initialState: [LogLine]())
    /// The time limit of each update, in order. A test fires one by hand.
    private var limits: [@MainActor () -> Void] = []
    private var changes = 0
    /// Never started: tests call the recording's sample callback on its queue themselves.
    private lazy var stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)

    func testWithoutAnAnswerTheLimitLetsTheNextRequestSendAnUpdate() async {
        let sut = makeSwitch()
        sut.request("desk")
        await waitUntil { updates.ids.count == 1 }

        limits[0]()
        await settle()
        XCTAssertEqual(updates.ids, ["desk"], "no new attempt without a new request")
        XCTAssertEqual(changes, 1, "macOS can have changed the device without an answer")
        sut.request("desk")
        await waitUntil { updates.ids.count == 2 }

        XCTAssertEqual(updates.ids, ["desk", "desk"])
        let lines = logged.withLock { $0 }
        XCTAssertEqual(lines.map(\.level), [.error])
        XCTAssertFalse(lines.contains { $0.message.contains("desk") }, "a device in the log")
    }

    func testARequestMadeWhileAnUpdateHangsIsSentAtTheLimit() async {
        let sut = makeSwitch()
        sut.request("desk")
        await waitUntil { updates.ids.count == 1 }
        sut.request("usb")
        await settle()
        XCTAssertEqual(updates.ids, ["desk"])

        limits[0]()
        await waitUntil { updates.ids.count == 2 }

        XCTAssertEqual(updates.ids, ["desk", "usb"])
    }

    func testAfterTheLimitARequestForTheMicrophoneOfBeforeAlsoSendsAnUpdate() async {
        let sut = makeSwitch(from: "usb")
        sut.request("desk")
        await waitUntil { updates.ids.count == 1 }

        limits[0]()
        sut.request("usb")
        await waitUntil { updates.ids.count == 2 }

        XCTAssertEqual(updates.ids, ["desk", "usb"])
    }

    func testALateAnswerOfTheOnlyUpdateCountsAsInUse() async {
        let sut = makeSwitch()
        sut.request("desk")
        await waitUntil { updates.ids.count == 1 }
        limits[0]()

        await updates.finish()
        await waitUntil { changes == 2 }
        XCTAssertEqual(changes, 2, "one at the limit, one at the answer")
        sut.request("desk")
        await settle()

        XCTAssertEqual(updates.ids, ["desk"])
    }

    func testALateAnswerAfterANewerUpdateSendsTheLastRequestOnceMore() async {
        let sut = makeSwitch()
        sut.request("desk")
        await waitUntil { updates.ids.count == 1 }
        limits[0]()
        sut.request("usb")
        await updates.finish(update: 1)
        // Without this wait, the two answers can arrive in the other order, and then nothing more is sent.
        await waitUntil { changes == 2 }

        await updates.finish(update: 0)
        await updates.finish(update: 2)
        await settle()
        sut.request("usb")
        await settle()

        XCTAssertEqual(updates.ids, ["desk", "usb", "usb"])
    }

    func testALateAnswerWhileANewerUpdateRunsSendsNothing() async {
        for lateError in [nil, TestError(errorDescription: "busy")] {
            let sut = makeSwitch()
            let first = updates.ids.count
            sut.request("desk")
            await waitUntil { updates.ids.count == first + 1 }
            limits[first]()
            sut.request("usb")
            await waitUntil { updates.ids.count == first + 2 }
            XCTAssertEqual(updates.ids[first...], ["desk", "usb"])

            await updates.finish(update: first, throwing: lateError)
            await settle()
            sut.request("headset")
            await settle()
            XCTAssertEqual(updates.ids[first...], ["desk", "usb"], "one update at a time")
            await updates.finish(update: first + 1)
            await updates.finish(update: first + 2)
            await settle()

            XCTAssertEqual(updates.ids[first...], ["desk", "usb", "headset"])
        }
    }

    func testALimitAfterTheAnswerDoesNothing() async {
        let sut = makeSwitch()
        sut.request("desk")
        await updates.finish()
        await waitUntil { changes == 1 }

        limits[0]()
        sut.request("desk")
        await settle()

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(updates.ids, ["desk"])
        XCTAssertEqual(logged.withLock { $0.map(\.level) }, [.notice])
    }

    func testTheLimitAndTheAnswerAfterStopDoNothing() async {
        for lateError in [nil, TestError(errorDescription: "stopped")] {
            let sut = makeSwitch()
            let first = updates.ids.count
            sut.request("desk")
            await waitUntil { updates.ids.count == first + 1 }
            sut.request("usb")
            sut.stop()

            limits[first]()
            await updates.finish(update: first, throwing: lateError)
            await settle()
            sut.request("headset")
            await settle()

            XCTAssertEqual(updates.ids[first...], ["desk"])
            XCTAssertEqual(changes, 0)
            XCTAssertEqual(logged.withLock { $0.count }, 0)
        }
    }

    // MARK: - Through a recording

    /// The buffers are shorter than one frame of the echo canceller, so they reach the file unchanged,
    /// and it holds each one until the next buffer or the change of the microphone.
    func testARecordingKeepsAllAudioInOrderAroundAnUpdateWithoutAnAnswer() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)),
                                          log: .meeting(into: logged), hostNow: { HostTime(seconds: 0.2) })
        recording.acceptMicrophoneChanges(from: nil, captureID: { $0 }, update: updates.update,
                                          limit: { [unowned self] in limits.append($0) })
        func send(_ sample: Int16, at time: Double) throws {
            let audio = try AudioTrackWriterTests.sampleBuffer(
                channels: [[Int16](repeating: sample, count: 100)], at: time, commonFormat: .pcmFormatInt16)
            recording.queue.sync { recording.stream(stream, didOutputSampleBuffer: audio, of: .microphone) }
        }
        func changesInLog() -> Int {
            logged.withLock { $0.filter { $0.message.hasPrefix("The recording changed to") }.count }
        }

        try send(1_000, at: 0)
        recording.useMicrophone("desk")
        await waitUntil { updates.ids.count == 1 }
        try send(2_000, at: 0.1)
        XCTAssertEqual(try AudioTrackWriter.frameCount(at: meeting.audioURL(.microphone)), 100,
                       "the file grows while macOS does not answer")
        limits[0]()
        try send(3_000, at: 0.2)
        recording.useMicrophone("usb")
        await waitUntil { updates.ids.count == 2 }
        XCTAssertEqual(updates.ids, ["desk", "usb"])
        await updates.finish(update: 0)
        await waitUntil { changesInLog() == 1 }
        try send(4_000, at: 0.3)
        await updates.finish(update: 1)
        await waitUntil { changesInLog() == 2 }
        XCTAssertEqual(changesInLog(), 2)
        try send(5_000, at: 0.4)
        XCTAssertNil(recording.endInterruption)
        recording.stop()

        XCTAssertEqual(try runLengths(in: meeting.audioURL(.microphone)), [
            SampleRun(1_000, 100), SampleRun(0, 1_500), SampleRun(2_000, 100), SampleRun(0, 1_500),
            SampleRun(3_000, 100), SampleRun(0, 1_500), SampleRun(4_000, 100), SampleRun(0, 1_500),
            SampleRun(5_000, 100)])
    }

    func testTheRecordingAppliesTheLatestMicrophoneOneUpdateAtATimeAndNoneForTheOneInUse() async throws {
        let recording = try makeRecording(
            into: MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date()),
            clock: RecordingClock(origin: HostTime(seconds: 0)))
        defer { recording.stop() }
        recording.acceptMicrophoneChanges(from: nil, captureID: { $0 == "unknown" ? nil : $0 }, update: updates.update,
                                          limit: { _ in })

        recording.useMicrophone(nil)
        recording.useMicrophone("unknown")
        recording.useMicrophone("desk")
        await waitUntil { !updates.ids.isEmpty }
        recording.useMicrophone("usb")
        recording.useMicrophone("headset")
        XCTAssertEqual(updates.ids, ["desk"], "System Default is in use already, and an update waits for the last one")
        await updates.finish()
        await updates.finish()
        XCTAssertEqual(updates.ids, ["desk", "headset"])

        recording.useMicrophone(nil)
        await waitUntil { updates.ids.count == 3 }
        recording.stop()
        recording.useMicrophone("desk")
        await updates.finish()
        await settle()
        XCTAssertEqual(updates.ids, ["desk", "headset", nil], "nothing after Stop")
    }

    func testAFailedMicrophoneUpdateKeepsTheRecordingAndTheNextCheckTriesAgain() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)),
                                          log: .meeting(into: logged))
        recording.acceptMicrophoneChanges(from: nil, captureID: { $0 }, update: updates.update, limit: { _ in })
        let microphone = try AudioTrackWriterTests.sampleBuffer(
            channels: [[1_000, 1_000, 1_000, 1_000]], at: 0, commonFormat: .pcmFormatInt16)

        recording.useMicrophone("desk")
        await updates.finish(throwing: TestError(errorDescription: "Desk Mic is busy"))
        await waitUntil { logged.withLock { $0.contains { $0.level == .error } } }
        recording.queue.sync { recording.stream(stream, didOutputSampleBuffer: microphone, of: .microphone) }
        XCTAssertNil(recording.endInterruption)
        recording.useMicrophone("desk")
        await updates.finish()
        recording.stop()

        XCTAssertEqual(updates.ids, ["desk", "desk"])
        XCTAssertEqual(try runLengths(in: meeting.audioURL(.microphone)), [SampleRun(1_000, 4)])
        for line in logged.withLock({ $0 }) {
            XCTAssertFalse(line.message.lowercased().contains("desk"), "a device in the log: \(line.message)")
        }
    }

    /// A headset hears no echo. The filter of the speakers would put an inverted echo into its silence.
    func testAMicrophoneOfTheSameFormatStartsWithoutTheEchoFilterOfTheOldOneAndLosesNoSamples() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let change = 16_000, end = 19_200, chunk = 320
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)),
                                          log: .meeting(into: logged), hostNow: { HostTime(seconds: 1) })
        recording.acceptMicrophoneChanges(from: nil, captureID: { $0 }, update: { _ in }, limit: { _ in })
        var state: UInt64 = 42
        let system = (0..<end).map { _ -> Int16 in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int16(Double(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) / 2_147_483_648 * 12_000)
        }
        let speakers = (0..<change).map { $0 < 160 ? 0 : system[$0 - 160] / 2 }
        func send(_ samples: [Int16], from start: Int, of type: SCStreamOutputType) throws {
            let audio = try AudioTrackWriterTests.sampleBuffer(
                channels: [Array(samples[start..<start + chunk])], at: Double(start) / 16_000, commonFormat: .pcmFormatInt16)
            recording.queue.sync { recording.stream(stream, didOutputSampleBuffer: audio, of: type) }
        }

        for start in stride(from: 0, to: change - chunk, by: chunk) {
            try send(system, from: start, of: .audio)
            try send(speakers, from: start, of: .microphone)
        }
        // The canceller holds this buffer back, because the system audio of that time is not there yet.
        try send(speakers, from: change - chunk, of: .microphone)
        let lines = logged.withLock { $0.count }
        recording.useMicrophone("headset")
        await waitUntil { logged.withLock { $0.count > lines } }
        try send(system, from: change - chunk, of: .audio)
        let headset = [Int16](repeating: 0, count: end)
        for start in stride(from: change - 4 * chunk, to: end, by: chunk) {
            if start >= change { try send(system, from: start, of: .audio) }
            try send(headset, from: start, of: .microphone)
        }
        recording.stop()

        let written = try samples(in: meeting.audioURL(.microphone))
        XCTAssertEqual(written.count, end, "the overlap of 80 ms is dropped")
        XCTAssertTrue(written[(change - chunk)..<change].contains { $0 != 0 }, "the held samples are in the file")
        XCTAssertLessThan(written[change...].map { abs(Int32($0)) }.max() ?? 0, 10, "echo in the silence of the headset")
    }

    private func makeSwitch(from applied: String? = nil) -> MicrophoneSwitch {
        MicrophoneSwitch(from: applied, captureID: { $0 }, update: updates.update,
                         limit: { [unowned self] in limits.append($0) }, log: .meeting(into: logged),
                         onChanged: { [unowned self] in changes += 1 })
    }

    /// Lets the tasks of the switch run, before a check that nothing more was sent.
    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }
}

/// Fake of `SCStream.updateConfiguration`. That it can fail and that it answers late is from the Apple
/// documentation. Not verified in a real recording. Nobody has seen that macOS never answers, or that it
/// answers two updates in another order.
@MainActor
private final class FakeMicrophoneUpdates {
    private(set) var ids: [String?] = []
    private var answers: [Int: CheckedContinuation<Void, any Error>] = [:]

    func update(_ id: String?) async throws {
        let number = ids.count
        ids.append(id)
        try await withCheckedThrowingContinuation { answers[number] = $0 }
    }

    /// Waits for an update, and ends it. Without a number, it takes the only one that runs.
    func finish(update number: Int? = nil, throwing error: (any Error)? = nil) async {
        await waitUntil { number.map { answers[$0] != nil } ?? !answers.isEmpty }
        guard let running = number ?? answers.keys.first, let answer = answers.removeValue(forKey: running) else {
            return XCTFail("No update runs")
        }
        if let error { answer.resume(throwing: error) } else { answer.resume() }
    }
}
