import AVFAudio
import CoreMedia
import ScreenCaptureKit
import XCTest
import os
@testable import Mysli

final class AudioTrackWriterTests: XCTestCase {
    @MainActor
    func testRecordingPublishesIndependentTrackLevelsAndIgnoresBuffersAfterStop() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)))
        defer { recording.stop() }
        let microphone = try buffer(tone(frequency: 440, amplitude: 16_384, count: 320), at: 0)
        let system = try buffer(tone(frequency: 1_000, amplitude: 8_192, count: 320), at: 0)

        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: microphone, of: .microphone)
            recording.stream(stream, didOutputSampleBuffer: system, of: .audio)
        }

        let levels = recording.audioLevels()
        XCTAssertGreaterThan(levels.system, 0)
        XCTAssertGreaterThan(levels.microphone, levels.system, "the louder microphone track")

        recording.stop()
        XCTAssertEqual(recording.audioLevels(), RecordingAudioLevels(microphone: 0, system: 0))

        let afterStop = try buffer([.min, .min, .min, .min], at: 0.00025)
        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: afterStop, of: .microphone)
            recording.stream(stream, didOutputSampleBuffer: afterStop, of: .audio)
        }
        XCTAssertEqual(recording.audioLevels(), RecordingAudioLevels(microphone: 0, system: 0))
    }

    @MainActor
    func testARecordingWritesBothTracksFromTheOriginOfItsClock() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 100)))
        let microphone = try buffer([1_000, 1_000, 1_000, 1_000], at: 101)
        let system = try buffer([1_000, 1_000, 1_000, 1_000], at: 101)

        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: microphone, of: .microphone)
            recording.stream(stream, didOutputSampleBuffer: system, of: .audio)
        }
        recording.stop()

        for track in MeetingTrack.allCases {
            XCTAssertEqual(try runLengths(in: meeting.audioURL(track)), [SampleRun(0, 16_000), SampleRun(1_000, 4)], "\(track)")
        }
    }

    @MainActor
    func testAFirstBufferOfTheRecordingNinetySecondsAfterTheOriginStopsItAndWritesNoSilence() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let interrupted = expectation(description: "the recording stopped")
        let recording = try ScreenCaptureRecording(meeting: meeting, clock: RecordingClock(origin: HostTime(seconds: 100))) { _ in
            interrupted.fulfill()
        }
        defer { recording.stop() }
        let late = try buffer([1_000, 1_000, 1_000, 1_000], at: 190)

        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: late, of: .microphone)
        }

        await fulfillment(of: [interrupted], timeout: 1)
        XCTAssertEqual(recording.endInterruption, RecordingInterruption(
            reason: "Mysli could not match the audio clock (offset 90 s).", safeCode: .audioClockOffset))
        for track in MeetingTrack.allCases {
            XCTAssertEqual(try frameCount(in: meeting.audioURL(track)), 0, "\(track)")
        }
    }

    @MainActor
    func testAFirstBufferOfTheRecordingMoreThanASecondBeforeTheOriginStopsIt() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let interrupted = expectation(description: "the recording stopped")
        let recording = try ScreenCaptureRecording(meeting: meeting, clock: RecordingClock(origin: HostTime(seconds: 100))) { _ in
            interrupted.fulfill()
        }
        defer { recording.stop() }
        let system = try buffer([1_000, 1_000, 1_000, 1_000], at: 98)

        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: system, of: .audio)
        }

        await fulfillment(of: [interrupted], timeout: 1)
        XCTAssertEqual(recording.endInterruption, RecordingInterruption(
            reason: "Mysli could not match the audio clock (offset -2 s).", safeCode: .audioClockOffset))
    }

    /// ScreenCaptureKit can send no system audio while the Mac is silent, as in a waiting room.
    @MainActor
    func testAMuchLaterFirstBufferOfTheOtherTrackKeepsRecordingAndIsWrittenAfterItsSilence() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 100)))
        let microphone = try buffer([1_000, 1_000, 1_000, 1_000], at: 100.2)
        let system = try buffer([1_000, 1_000, 1_000, 1_000], at: 145)

        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: microphone, of: .microphone)
            recording.stream(stream, didOutputSampleBuffer: system, of: .audio)
        }
        XCTAssertGreaterThan(recording.audioLevels().microphone, 0, "still recording")
        XCTAssertGreaterThan(recording.audioLevels().system, 0, "still recording")
        recording.stop()

        XCTAssertEqual(try runLengths(in: meeting.audioURL(.microphone)), [SampleRun(0, 3_200), SampleRun(1_000, 4)])
        XCTAssertEqual(try runLengths(in: meeting.audioURL(.system)), [SampleRun(0, 720_000), SampleRun(1_000, 4)])
    }

    @MainActor
    func testAfterAPausedClockIsAppliedLaterBuffersGiveNoReadingAndNoWrittenAudio() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)))
        var paused = RecordingClock(origin: HostTime(seconds: 0))
        paused.pause(at: HostTime(seconds: 0.5))
        let afterPause = try buffer(tone(frequency: 440, amplitude: 8_192, count: 320), at: 1)
        let beforePause = try buffer(tone(frequency: 440, amplitude: 8_192, count: 320), at: 0)
        let beforePauseSystem = try buffer(tone(frequency: 1_000, amplitude: 8_192, count: 320), at: 0)

        recording.apply(paused)
        // The buffers after the pause go first, so no reading can be left over from earlier ones.
        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: afterPause, of: .microphone)
            recording.stream(stream, didOutputSampleBuffer: afterPause, of: .audio)
        }
        XCTAssertEqual(recording.audioLevels(), .silent, "after the pause")
        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: beforePause, of: .microphone)
            recording.stream(stream, didOutputSampleBuffer: beforePauseSystem, of: .audio)
        }
        let levels = recording.audioLevels()
        XCTAssertGreaterThan(levels.microphone, 0, "before the pause")
        XCTAssertGreaterThan(levels.system, 0, "before the pause")
        recording.stop()

        for (track, audio) in recording.writtenAudio {
            var positions: [TimeInterval] = []
            for await written in audio { positions.append(written.filePosition) }
            XCTAssertEqual(positions.first, 0, "\(track): starts at the buffer before the pause")
            XCTAssertTrue(positions.allSatisfy { $0 < 0.5 }, "\(track): only audio before the pause")
        }
    }

    @MainActor
    func testTheWrittenAudioOfEachTrackCarriesItsFilePosition() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        var clock = RecordingClock(origin: HostTime(seconds: 0))
        clock.pause(at: HostTime(seconds: 0.01))
        clock.resume(at: HostTime(seconds: 5))
        let recording = try makeRecording(into: meeting, clock: clock)
        let sampleBuffers = try [buffer(Array(repeating: 1_000, count: 160), at: 0),
                                 buffer(Array(repeating: 1_000, count: 160), at: 5)]

        recording.queue.sync {
            for sampleBuffer in sampleBuffers {
                recording.stream(stream, didOutputSampleBuffer: sampleBuffer, of: .microphone)
                recording.stream(stream, didOutputSampleBuffer: sampleBuffer, of: .audio)
            }
        }
        recording.stop()

        for (track, audio) in recording.writtenAudio {
            var positions: [TimeInterval] = []
            for await written in audio { positions.append(written.filePosition) }
            XCTAssertEqual(positions, [0, 3.01], "\(track): the pause's recorded time plus the resume gap")
        }
    }

    @MainActor
    func testStopFinishesTheWrittenAudioOfBothTracks() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)))
        let finished = expectation(description: "both streams finished")
        finished.expectedFulfillmentCount = 2
        for audio in recording.writtenAudio.values {
            Task {
                for await _ in audio {}
                finished.fulfill()
            }
        }

        recording.stop()

        await fulfillment(of: [finished], timeout: 1)
    }

    func testRMSUsesWrittenSamplesWithoutCountingTimelinePadding() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        let samples: [Int16] = [16_384, -16_384, 16_384, -16_384]

        let written = try writer.append(buffer(samples, at: 1), clock: RecordingClock(origin: HostTime(seconds: 0)))
        writer.close()

        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(try XCTUnwrap(written.first).rms, 0.5, accuracy: 0.000001)
    }

    func testSilenceAndNegativeFullScaleHaveFiniteRMS() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        let clock = RecordingClock(origin: HostTime(seconds: 0))

        XCTAssertEqual(try writer.append(buffer([0, 0, 0, 0], at: 0), clock: clock).map(\.rms), [0])
        XCTAssertEqual(try writer.append(buffer([.min, .min, .min, .min], at: 0.00025), clock: clock).map(\.rms), [1])
        writer.close()
    }

    func testPauseAndResumeLeaveTheResumeGapAndNoPausedAudio() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        var clock = RecordingClock(origin: HostTime(seconds: 0))

        _ = try writer.append(buffer(Array(repeating: 1_000, count: 160), at: 0), clock: clock)
        clock.pause(at: HostTime(seconds: 0.01))
        _ = try writer.append(buffer(Array(repeating: .min, count: 160), at: 0.01), clock: clock)
        _ = try writer.append(buffer(Array(repeating: .min, count: 160), at: 0.02), clock: clock)
        clock.resume(at: HostTime(seconds: 0.03))
        _ = try writer.append(buffer(Array(repeating: 2_000, count: 160), at: 0.03), clock: clock)
        writer.close()

        XCTAssertEqual(try runLengths(in: url), [SampleRun(1_000, 160), SampleRun(0, 48_000), SampleRun(2_000, 160)])
    }

    func testTheDrainAtThePauseKeepsPrePauseSamplesOutOfTheAudioAfterTheGap() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        var clock = RecordingClock(origin: HostTime(seconds: 0))
        let rate = 48_000.0
        let pauseFrame = 48_480, resumeFrame = 96_240
        let signal: [Int16] = (0..<144_000).map { frame in
            frame < pauseFrame ? -8_192 : frame < resumeFrame ? .min : 8_192
        }

        for start in stride(from: 0, to: signal.count, by: 960) {
            if start == 48_000 { clock.pause(at: HostTime(seconds: Double(pauseFrame) / rate)) }
            if start == 96_000 { clock.resume(at: HostTime(seconds: Double(resumeFrame) / rate)) }
            _ = try writer.append(buffer(Array(signal[start..<start + 960]), at: Double(start) / rate,
                                         sampleRate: rate), clock: clock)
        }
        writer.close()

        let samples = try samples(in: url)
        let runZero = try converted(Array(signal[..<pauseFrame]), sampleRate: rate)
        let gapEnd = 64_160 // 1.01 s of run 0, then the 3 s gap, at 16 kHz
        XCTAssertNil(firstDifference(Array(samples.prefix(runZero.count)), runZero), "run 0 before the gap")
        XCTAssertEqual(Set(samples[runZero.count..<gapEnd]), [0], "the gap")
        XCTAssertGreaterThan(samples.count, gapEnd)
        XCTAssertEqual(samples[gapEnd...].indices.filter { samples[$0] < 0 }, [], "pre-pause frames after the gap")
    }

    func testStopWhilePausedKeepsEveryFrameBeforeThePause() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        var clock = RecordingClock(origin: HostTime(seconds: 0))
        let rate = 48_000.0
        let pauseFrame = 48_480
        let signal: [Int16] = (0..<72_000).map { $0 < pauseFrame ? -8_192 : .min }

        for start in stride(from: 0, to: signal.count, by: 960) {
            if start == 48_000 { clock.pause(at: HostTime(seconds: Double(pauseFrame) / rate)) }
            _ = try writer.append(buffer(Array(signal[start..<start + 960]), at: Double(start) / rate,
                                         sampleRate: rate), clock: clock)
        }
        writer.close()

        let runZero = try converted(Array(signal[..<pauseFrame]), sampleRate: rate)
        XCTAssertNil(firstDifference(try samples(in: url), runZero))
    }

    func testASignalOnlyOnALaterChannelOfAFourChannelDeviceIsWrittenAtItsLevel() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        let silent = [Int16](repeating: 0, count: 160)
        let speech = [Int16](repeating: 1_000, count: 160)

        _ = try writer.append(buffer(channels: [silent, silent, speech, silent], at: 0),
                              clock: RecordingClock(origin: HostTime(seconds: 0)))
        writer.close()

        XCTAssertEqual(try runLengths(in: url), [SampleRun(1_000, 160)])
    }

    func testEveryLayoutKeepsAllChannelsAndIsCutAtAPause() throws {
        var clock = RecordingClock(origin: HostTime(seconds: 0))
        clock.pause(at: HostTime(seconds: 0.0025))
        clock.resume(at: HostTime(seconds: 0.005))
        // Frames 40 to 79 are in the pause. No other set of the channels has the same sum.
        let channels = [1_000, 200, 30, 4].map { level in
            (0..<160).map { frame -> Int16 in frame < 40 ? level : frame < 80 ? .max : 2 * level }
        }

        for (isFloat, interleaved) in [(true, true), (true, false), (false, true), (false, false)] {
            let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
            let writer = try AudioTrackWriter(url: url)
            _ = try writer.append(buffer(channels: channels, at: 0, isFloat: isFloat, interleaved: interleaved), clock: clock)
            writer.close()

            XCTAssertEqual(try runLengths(in: url), [SampleRun(1_234, 40), SampleRun(0, 48_000), SampleRun(2_468, 80)],
                           "float \(isFloat), interleaved \(interleaved)")
        }
    }

    func testASumOverFullScaleIsClamped() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        let loud = [Int16](repeating: 30_000, count: 80) + [Int16](repeating: -30_000, count: 80)

        _ = try writer.append(buffer(channels: [loud, loud, loud], at: 0),
                              clock: RecordingClock(origin: HostTime(seconds: 0)))
        writer.close()

        XCTAssertEqual(try runLengths(in: url), [SampleRun(.max, 80), SampleRun(.min, 80)])
    }

    func testAChangeOfTheChannelCountIsAFormatChangeAtTheSameRate() throws {
        let writer = try AudioTrackWriter(url: makeTemporaryDirectory().appendingPathComponent("track.caf"))
        defer { writer.close() }
        let clock = RecordingClock(origin: HostTime(seconds: 0))
        let samples = [Int16](repeating: 100, count: 160)

        let changes = try [4, 4, 8].enumerated().map { index, channelCount in
            try writer.convert(buffer(channels: Array(repeating: samples, count: channelCount), at: Double(index) / 100),
                               clock: clock).formatChanged
        }

        XCTAssertEqual(changes, [false, false, true])
    }

    /// The order of the buffers of two devices around a change is not verified in a real recording.
    func testAfterAMicrophoneChangeAnOverlapIsDroppedSoLaterAudioKeepsItsTime() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        let clock = RecordingClock(origin: HostTime(seconds: 0))
        func append(_ sample: Int16, count: Int = 1_600, at time: Double) throws {
            _ = try writer.append(buffer([Int16](repeating: sample, count: count), at: time), clock: clock)
        }

        try append(1_000, at: 0)
        writer.realign(until: HostTime(seconds: 5))
        try append(2_000, at: 0.04) // the new device starts 60 ms before the end of the old one
        try append(1_111, count: 160, at: 0.05) // a late buffer of the old device
        try append(3_000, at: 0.14)
        try append(4_000, at: 0.2) // 40 ms, inside the tolerance
        writer.close()

        XCTAssertEqual(try runLengths(in: url), [
            SampleRun(1_000, 1_600), SampleRun(2_000, 640), SampleRun(3_000, 1_600), SampleRun(4_000, 1_600)])
    }

    func testAnOverlapOfANewDeviceWithAnotherRateIsDroppedAtItsOwnRate() throws {
        let writer = try AudioTrackWriter(url: makeTemporaryDirectory().appendingPathComponent("track.caf"))
        defer { writer.close() }
        let clock = RecordingClock(origin: HostTime(seconds: 0))
        let old = try buffer([Int16](repeating: 1_000, count: 1_600), at: 0)
        let new = try [0.04, 0.14].map { try buffer([Int16](repeating: 2_000, count: 4_800), at: $0, sampleRate: 48_000) }

        _ = try writer.convert(old, clock: clock)
        writer.realign(until: HostTime(seconds: 5))
        let starts = try new.map { try XCTUnwrap(writer.convert($0, clock: clock).pieces.first).startSample }

        XCTAssertEqual(starts[0], 1_600)
        // The converter holds a few frames back (6 at 48 kHz, measured).
        XCTAssertEqual(Double(starts[1]), 0.14 * 16_000, accuracy: 10)
    }

    func testAnOverlapLongerThanOneBufferIsDroppedCompletely() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        let clock = RecordingClock(origin: HostTime(seconds: 0))

        _ = try writer.append(buffer([Int16](repeating: 1_000, count: 1_600), at: 0), clock: clock)
        writer.realign(until: HostTime(seconds: 5))
        for index in 0..<6 {
            _ = try writer.append(buffer([Int16](repeating: 2_000, count: 320), at: 0.04 + Double(index) * 0.02), clock: clock)
        }
        writer.close()

        XCTAssertEqual(try runLengths(in: url), [SampleRun(1_000, 1_600), SampleRun(2_000, 960)])
    }

    func testLongAfterAMicrophoneChangeAnOverlapIsKept() throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let writer = try AudioTrackWriter(url: url)
        let clock = RecordingClock(origin: HostTime(seconds: 0))

        writer.realign(until: HostTime(seconds: 0.03))
        _ = try writer.append(buffer([Int16](repeating: 1_000, count: 1_600), at: 0), clock: clock)
        _ = try writer.append(buffer([Int16](repeating: 2_000, count: 1_600), at: 0.04), clock: clock)
        writer.close()

        XCTAssertEqual(try runLengths(in: url), [SampleRun(1_000, 1_600), SampleRun(2_000, 1_600)])
    }

    @MainActor
    func testTheRecordingAppliesTheLatestMicrophoneOneUpdateAtATimeAndNoneForTheOneInUse() async throws {
        let recording = try makeRecording(
            into: MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date()),
            clock: RecordingClock(origin: HostTime(seconds: 0)))
        defer { recording.stop() }
        let updates = FakeMicrophoneUpdates()
        recording.acceptMicrophoneChanges(from: nil, captureID: { $0 == "unknown" ? nil : $0 }, update: updates.update)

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
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(updates.ids, ["desk", "headset", nil], "nothing after Stop")
    }

    @MainActor
    func testAFailedMicrophoneUpdateKeepsTheRecordingAndTheNextCheckTriesAgain() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let logged = OSAllocatedUnfairLock(initialState: [LogLine]())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)),
                                          log: log(into: logged))
        let updates = FakeMicrophoneUpdates()
        recording.acceptMicrophoneChanges(from: nil, captureID: { $0 }, update: updates.update)
        let microphone = try buffer([1_000, 1_000, 1_000, 1_000], at: 0)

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
    @MainActor
    func testAMicrophoneOfTheSameFormatStartsWithoutTheEchoFilterOfTheOldOneAndLosesNoSamples() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let logged = OSAllocatedUnfairLock(initialState: [LogLine]())
        let change = 16_000, end = 19_200, chunk = 320
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)),
                                          log: log(into: logged), hostNow: { HostTime(seconds: 1) })
        recording.acceptMicrophoneChanges(from: nil, captureID: { $0 }) { _ in }
        var state: UInt64 = 42
        let system = (0..<end).map { _ -> Int16 in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int16(Double(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) / 2_147_483_648 * 12_000)
        }
        let speakers = (0..<change).map { $0 < 160 ? 0 : system[$0 - 160] / 2 }
        func send(_ samples: [Int16], from start: Int, of type: SCStreamOutputType) throws {
            let buffer = try buffer(Array(samples[start..<start + chunk]), at: Double(start) / 16_000)
            recording.queue.sync { recording.stream(stream, didOutputSampleBuffer: buffer, of: type) }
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

    @MainActor
    func testTheLogGivesTheFormatOfTheFirstBufferAndEachChangeOnce() throws {
        let logged = OSAllocatedUnfairLock(initialState: [LogLine]())
        let recording = try makeRecording(
            into: MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date()),
            clock: RecordingClock(origin: HostTime(seconds: 0)), log: log(into: logged))
        defer { recording.stop() }
        let samples = [Int16](repeating: 100, count: 160)
        let buffers = try [
            buffer(channels: Array(repeating: samples, count: 4), at: 0),
            buffer(channels: Array(repeating: samples, count: 4), at: 0.01),
            buffer(channels: Array(repeating: samples, count: 8), at: 0.02, isFloat: false, interleaved: false),
            buffer(channels: Array(repeating: samples, count: 8), at: 0.03, isFloat: false, interleaved: false),
        ]

        recording.queue.sync {
            for buffer in buffers { recording.stream(stream, didOutputSampleBuffer: buffer, of: .microphone) }
        }

        XCTAssertEqual(logged.withLock { $0.map(\.message) }, [
            "First microphone buffer starts 0.000 s after the clock origin (16000.0 Hz, 4 ch, Float32, interleaved)",
            "The microphone format changed to 16000.0 Hz, 8 ch, Int16, non-interleaved",
        ])
    }

    /// The quietest room noise that counts as sound is two steps of 16-bit audio.
    @MainActor
    func testTheMicrophoneActivityTellsDigitalSilenceFromVeryQuietSound() throws {
        let recording = try makeRecording(
            into: MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date()),
            clock: RecordingClock(origin: HostTime(seconds: 0)))
        defer { recording.stop() }
        func send(_ sample: Int16, at time: Double, of type: SCStreamOutputType = .microphone) throws {
            let buffer = try buffer([Int16](repeating: sample, count: 160), at: time)
            recording.queue.sync { recording.stream(stream, didOutputSampleBuffer: buffer, of: type) }
        }

        try send(1_000, at: 0, of: .audio)
        XCTAssertEqual(recording.microphoneActivity(), MicrophoneActivity())
        try send(2, at: 0.01)
        try send(1, at: 0.02)
        try send(0, at: 0.03)

        let activity = recording.microphoneActivity()
        XCTAssertEqual(try XCTUnwrap(activity.lastSound).seconds, 0.01, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(activity.lastBuffer).seconds, 0.03, accuracy: 0.001)
    }

    @MainActor
    func testABufferThatCannotBeConvertedLogsItsFormatAndThenTheCause() async throws {
        let logged = OSAllocatedUnfairLock(initialState: [LogLine]())
        let interrupted = expectation(description: "the recording stopped")
        let recording = try ScreenCaptureRecording(
            meeting: MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date()),
            clock: RecordingClock(origin: HostTime(seconds: 0)), log: log(into: logged)) { _ in interrupted.fulfill() }
        defer { recording.stop() }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16_000),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: nil,
            formatDescription: nil, sampleCount: 160, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result), noErr)
        let unreadable = try XCTUnwrap(result)

        recording.queue.sync {
            recording.stream(stream, didOutputSampleBuffer: unreadable, of: .microphone)
        }

        await fulfillment(of: [interrupted], timeout: 1)
        let lines = logged.withLock { $0 }
        XCTAssertEqual(lines.prefix(2).map(\.message), [
            "First microphone buffer starts 0.000 s after the clock origin (no readable format description)",
            "The recording was interrupted: could not process a microphone buffer, MeetingCaptureError (2)",
        ])
        XCTAssertEqual(lines.prefix(2).map(\.level), [.notice, .error])
    }

    func testSpeechWindowsFindsSpeechSkipsSilenceAndDropsShortTailAfterFullWindow() throws {
        let withShortTail = try makeTrackFile(runs: [
            (16_000, 1_000),  // window 0: speech
            (16_000, 100),    // window 1: below speechPeak (~0.003 < 0.015)
            (15_990, 0),      // window 2: mostly silence, speech at the end
            (10, -1_000),
            (2_000, 1_000),   // short tail (< 4_000 minimumTailFrames) with speech -> dropped
        ])
        XCTAssertEqual(
            try AudioTrackWriter.speechWindows(in: withShortTail, windowFrames: 16_000, minimumTailFrames: 4_000),
            [0..<16_000, 32_000..<48_000]
        )

        let withFullTail = try makeTrackFile(runs: [
            (16_000, 1_000),
            (16_000, 0),
            (4_000, 1_000),   // tail == minimumTailFrames -> kept
        ])
        XCTAssertEqual(
            try AudioTrackWriter.speechWindows(in: withFullTail, windowFrames: 16_000, minimumTailFrames: 4_000),
            [0..<16_000, 32_000..<36_000]
        )
    }

    func testSpeechWindowsKeepsAShortFileWhenItIsTheOnlyWindow() throws {
        let shortSpeech = try makeTrackFile(runs: [(32_000, 1_000)])
        XCTAssertEqual(
            try AudioTrackWriter.speechWindows(in: shortSpeech, windowFrames: 30 * 16_000, minimumTailFrames: 5 * 16_000),
            [0..<32_000]
        )

        let shortSilence = try makeTrackFile(runs: [(32_000, 0)])
        XCTAssertEqual(
            try AudioTrackWriter.speechWindows(in: shortSilence, windowFrames: 30 * 16_000, minimumTailFrames: 5 * 16_000),
            []
        )

        let empty = try makeTrackFile(runs: [])
        XCTAssertEqual(
            try AudioTrackWriter.speechWindows(in: empty, windowFrames: 30 * 16_000, minimumTailFrames: 5 * 16_000),
            []
        )
    }

    @MainActor
    func testRecordingCancelsAcousticEchoBeforeWritingMicrophoneFileMeterAndLiveFeed() async throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        let recording = try makeRecording(into: meeting, clock: RecordingClock(origin: HostTime(seconds: 0)))
        let total = 32_000 // 2 seconds at 16 kHz
        let delay = 800 // 50 ms speaker-to-mic delay

        var state: UInt64 = 42
        var systemSamples = [Int16](repeating: 0, count: total)
        var lowpass = 0.0, prevLowpass = 0.0, highpass = 0.0
        for i in 0..<total {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let white = (Double((state >> 11) & ((1 << 53) - 1)) / Double(1 << 53)) * 2.0 - 1.0
            lowpass = 0.55 * lowpass + 0.45 * white
            highpass = 0.90 * (highpass + lowpass - prevLowpass)
            prevLowpass = lowpass
            let t = Double(i) / 16_000
            let sample = 14_000 * (0.4 * sin(2 * .pi * 190 * t) + 0.8 * highpass)
            systemSamples[i] = Int16(clamping: Int32(sample.rounded()))
        }
        var micSamples = [Int16](repeating: 0, count: total)
        for i in delay..<total {
            micSamples[i] = Int16(clamping: Int32((0.5 * Double(systemSamples[i - delay])).rounded()))
        }

        for start in stride(from: 0, to: total, by: 320) {
            let time = Double(start) / 16_000
            let sysBuf = try buffer(Array(systemSamples[start..<start + 320]), at: time)
            let micBuf = try buffer(Array(micSamples[start..<start + 320]), at: time)
            recording.queue.sync {
                recording.stream(stream, didOutputSampleBuffer: sysBuf, of: .audio)
                recording.stream(stream, didOutputSampleBuffer: micBuf, of: .microphone)
            }
        }
        let levelsAfterConvergence = recording.audioLevels()
        recording.stop()

        let writtenSystem = try samples(in: meeting.audioURL(.system))
        let writtenMic = try samples(in: meeting.audioURL(.microphone))
        XCTAssertEqual(writtenSystem, systemSamples, "System track must be written zero-latency untouched")
        XCTAssertEqual(writtenMic.count, total, "Cleaned mic track must keep exact length")

        // Second half (1.0..2.0 s) after convergence must show strong echo attenuation on disk,
        // in the live feed, and on the mic audio meter.
        let evalRange = 16_000..<total
        let rawPower = micSamples[evalRange].reduce(0.0) { $0 + Double($1) * Double($1) }
        let cleanedPower = writtenMic[evalRange].reduce(0.0) { $0 + Double($1) * Double($1) }
        let erle = 10.0 * log10(rawPower / max(cleanedPower, 1e-9))
        XCTAssertGreaterThan(erle, 15.0, "me.caf should have echo strongly cancelled (got \(String(format: "%.1f", erle)) dB)")
        XCTAssertLessThan(levelsAfterConvergence.microphone, levelsAfterConvergence.system * 0.65,
                          "Live mic level meter should reflect strongly echo-cancelled audio")

        var liveMicRMS: [Double] = []
        for await chunk in try XCTUnwrap(recording.writtenAudio[.microphone]) where chunk.filePosition >= 1.0 {
            liveMicRMS.append(chunk.rms)
        }
        XCTAssertFalse(liveMicRMS.isEmpty)
        let avgLiveMicRMS = liveMicRMS.reduce(0, +) / Double(liveMicRMS.count)
        let rawMicRMS = sqrt(rawPower / Double(evalRange.count)) / 32_768
        XCTAssertLessThan(avgLiveMicRMS, rawMicRMS * 0.25, "LiveAudioFeed should receive cleaned mic audio")
    }

    @MainActor
    func testRecordingAt48kHzAcrossPauseResumeWithStaggeredDeliveryWritesCleanAudioAndNoPrePauseBleed() throws {
        let meeting = try MeetingFolder.create(in: makeTemporaryDirectory(), startingAt: Date())
        var clock = RecordingClock(origin: HostTime(seconds: 0))
        let recording = try makeRecording(into: meeting, clock: clock)
        let rate = 48_000.0
        let chunk = 960 // 20 ms at 48 kHz

        // Run 0: 0..0.5 s active echo at 48 kHz; pause at 0.5 s, resume at 1.0 s; run 1: 1.0..1.5 s solo mic.
        let pauseTime = 0.5
        let resumeTime = 1.0
        let run1End = 1.5
        let totalFrames48 = Int(run1End * rate)
        var sys48 = [Int16](repeating: 0, count: totalFrames48)
        var mic48 = [Int16](repeating: 0, count: totalFrames48)
        var state: UInt64 = 77
        for i in 0..<totalFrames48 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let white = Double(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) / 2_147_483_648.0
            let t = Double(i) / rate
            if t < pauseTime {
                sys48[i] = Int16(clamping: Int32((12_000 * (0.5 * sin(2 * .pi * 220 * t) + 0.5 * white)).rounded()))
                if i >= 2_400 { mic48[i] = Int16(clamping: Int32((0.5 * Double(sys48[i - 2_400])).rounded())) }
            } else if t >= resumeTime {
                // Solo local tone in run 1 while system stays silent.
                mic48[i] = Int16(clamping: Int32((8_000 * sin(2 * .pi * 300 * t)).rounded()))
            }
        }

        // Feed run 0 at 48 kHz.
        for start in stride(from: 0, to: Int(pauseTime * rate), by: chunk) {
            let t = Double(start) / rate
            let sBuf = try buffer(Array(sys48[start..<start + chunk]), at: t, sampleRate: rate)
            let mBuf = try buffer(Array(mic48[start..<start + chunk]), at: t, sampleRate: rate)
            recording.queue.sync {
                recording.stream(stream, didOutputSampleBuffer: sBuf, of: .audio)
                recording.stream(stream, didOutputSampleBuffer: mBuf, of: .microphone)
            }
        }

        // Apply pause and deliver several in-pause buffers (triggers drainConverted on first, no-op on rest).
        clock.pause(at: HostTime(seconds: pauseTime))
        recording.apply(clock)
        for offset in 0..<3 {
            let t = pauseTime + Double(offset * chunk) / rate
            let pausedBuf = try buffer([Int16](repeating: 10_000, count: chunk), at: t, sampleRate: rate)
            recording.queue.sync {
                recording.stream(stream, didOutputSampleBuffer: pausedBuf, of: .microphone)
                recording.stream(stream, didOutputSampleBuffer: pausedBuf, of: .audio)
            }
        }

        // Resume and deliver run 1 at 48 kHz.
        clock.resume(at: HostTime(seconds: resumeTime))
        recording.apply(clock)
        for start in stride(from: Int(resumeTime * rate), to: totalFrames48, by: chunk) {
            let t = Double(start) / rate
            let mBuf = try buffer(Array(mic48[start..<start + chunk]), at: t, sampleRate: rate)
            recording.queue.sync {
                recording.stream(stream, didOutputSampleBuffer: mBuf, of: .microphone)
            }
        }
        recording.stop()

        let micSamples = try samples(in: meeting.audioURL(.microphone))
        // Run 0 (~8,000 frames) + 3 s resume gap (48,000 frames) + Run 1 (~8,000 frames).
        let gapStart = 8_050 // allow ~6 drained converter samples after 0.5 s
        let gapEnd = 56_000   // 0.5 s + 3.0 s resume gap at 16 kHz
        XCTAssertGreaterThan(micSamples.count, gapEnd + 7_500)
        XCTAssertEqual(Set(micSamples[gapStart..<gapEnd]), [0], "Resume gap must stay exact silence")
        let run1RMS = sqrt(micSamples[gapEnd...].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(micSamples.count - gapEnd))
        XCTAssertGreaterThan(run1RMS, 4_000, "Run 1 solo speech after 48 kHz pause/resume must be preserved")
    }

    private func tone(frequency: Double, amplitude: Double, count: Int) -> [Int16] {
        Self.tone(frequency: frequency, amplitude: amplitude, count: count, sampleRate: 16_000)
    }

    static func tone(frequency: Double, amplitude: Double, count: Int, sampleRate: Double = 16_000) -> [Int16] {
        (0..<count).map { index in
            let sample = amplitude * sin(2 * .pi * frequency * Double(index) / sampleRate)
            return Int16(clamping: Int32(sample.rounded()))
        }
    }

    private func makeTrackFile(runs: [(frames: Int, sample: Int16)]) throws -> URL {
        let url = try makeTemporaryDirectory().appendingPathComponent("track.caf")
        let format = AudioTrackWriter.fileFormat
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        for run in runs where run.frames > 0 {
            let frames = AVAudioFrameCount(run.frames)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            try XCTUnwrap(buffer.int16ChannelData?[0]).initialize(repeating: run.sample, count: run.frames)
            try file.write(from: buffer)
        }
        file.close()
        return url
    }

    /// Never started: tests call the recording's sample callback on its queue themselves.
    private lazy var stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)

    @MainActor
    private func makeRecording(into meeting: MeetingFolder, clock: RecordingClock, log: Log = .meeting,
                               hostNow: @escaping () -> HostTime = HostTime.now) throws -> ScreenCaptureRecording {
        try ScreenCaptureRecording(meeting: meeting, clock: clock, log: log, hostNow: hostNow) { reason in
            XCTFail("Synthetic audio interrupted the recording: \(reason)")
        }
    }

    /// Fake of `SCStream.updateConfiguration`. That it can fail and that it answers late is from the Apple
    /// documentation. Not verified in a real recording.
    @MainActor
    private final class FakeMicrophoneUpdates {
        private(set) var ids: [String?] = []
        private var answer: CheckedContinuation<Void, any Error>?

        func update(_ id: String?) async throws {
            ids.append(id)
            try await withCheckedThrowingContinuation { answer = $0 }
        }

        /// Waits for the update that runs, and ends it.
        func finish(throwing error: (any Error)? = nil) async {
            await waitUntil { answer != nil }
            guard let answer else { return XCTFail("No update runs") }
            self.answer = nil
            if let error { answer.resume(throwing: error) } else { answer.resume() }
        }
    }

    private func log(into lines: OSAllocatedUnfairLock<[LogLine]>) -> Log {
        Log(category: "meeting", output: LogOutput(unified: { line in lines.withLock { $0.append(line) } }))
    }

    /// The whole input through a new converter, ended with `.endOfStream`.
    private func converted(_ samples: [Int16], sampleRate: Double) throws -> [Int16] {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                                                 channels: 1, interleaved: true))
        let converter = try XCTUnwrap(AVAudioConverter(from: format, to: AudioTrackWriter.fileFormat))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioTrackWriter.fileFormat,
                                                    frameCapacity: AVAudioFrameCount(samples.count)))
        var given = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if given {
                inputStatus.pointee = .endOfStream
                return nil
            }
            given = true
            inputStatus.pointee = .haveData
            return input
        }
        XCTAssertNotEqual(status, .error, "\(String(describing: error))")
        return Array(UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength)))
    }

    private func firstDifference(_ actual: [Int16], _ expected: [Int16]) -> String? {
        guard actual != expected else { return nil }
        let index = zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
            ?? min(actual.count, expected.count)
        return "frame \(index) of \(expected.count): \(actual.count > index ? "\(actual[index])" : "none")"
            + " instead of \(expected.count > index ? "\(expected[index])" : "none")"
    }

    private struct SampleRun: Equatable, CustomStringConvertible {
        let value: Int16
        let count: Int
        init(_ value: Int16, _ count: Int) { self.value = value; self.count = count }
        var description: String { "\(value) × \(count)" }
    }

    private func runLengths(in url: URL) throws -> [SampleRun] {
        try samples(in: url).reduce(into: []) { runs, sample in
            if let last = runs.last, last.value == sample {
                runs[runs.count - 1] = SampleRun(sample, last.count + 1)
            } else {
                runs.append(SampleRun(sample, 1))
            }
        }
    }

    private func frameCount(in url: URL) throws -> AVAudioFramePosition {
        try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true).length
    }

    /// Reads in a loop: one `read(into:)` of a 48 320-frame file returned only 47 104 frames.
    private func samples(in url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        var samples: [Int16] = []
        while file.framePosition < file.length {
            try file.read(into: chunk)
            guard chunk.frameLength > 0 else { break }
            samples += UnsafeBufferPointer(start: try XCTUnwrap(chunk.int16ChannelData)[0], count: Int(chunk.frameLength))
        }
        XCTAssertEqual(samples.count, Int(file.length), "frames read")
        return samples
    }

    private func buffer(_ samples: [Int16], at seconds: Double, sampleRate: Double = 16_000) throws -> CMSampleBuffer {
        try Self.sampleBuffer(channels: [samples], at: seconds, sampleRate: sampleRate,
                              commonFormat: .pcmFormatInt16, interleaved: true)
    }

    /// Every channel must have the same number of samples.
    private func buffer(channels: [[Int16]], at seconds: Double, isFloat: Bool = true,
                        interleaved: Bool = true) throws -> CMSampleBuffer {
        try Self.sampleBuffer(channels: channels, at: seconds, sampleRate: 16_000,
                              commonFormat: isFloat ? .pcmFormatFloat32 : .pcmFormatInt16, interleaved: interleaved)
    }

    static func audioFormat(channels: Int, sampleRate: Double, commonFormat: AVAudioCommonFormat,
                            interleaved: Bool) throws -> AVAudioFormat {
        if channels > 2 {
            let layout = try XCTUnwrap(AVAudioChannelLayout(
                layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)))
            return AVAudioFormat(commonFormat: commonFormat, sampleRate: sampleRate,
                                 interleaved: interleaved, channelLayout: layout)
        }
        return try XCTUnwrap(AVAudioFormat(commonFormat: commonFormat, sampleRate: sampleRate,
                                           channels: AVAudioChannelCount(channels), interleaved: interleaved))
    }

    static func pcmBuffer(channels: [[Int16]], sampleRate: Double = 16_000,
                          commonFormat: AVAudioCommonFormat = .pcmFormatFloat32,
                          interleaved: Bool = true) throws -> AVAudioPCMBuffer {
        let format = try audioFormat(channels: channels.count, sampleRate: sampleRate,
                                     commonFormat: commonFormat, interleaved: interleaved)
        let frameCount = channels[0].count
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)

        func fill<Sample>(_ convert: (Int16) -> Sample) throws {
            if interleaved {
                let packed = (0..<frameCount).flatMap { frame in channels.map { convert($0[frame]) } }
                let dest = try XCTUnwrap(list[0].mData)
                packed.withUnsafeBytes { bytes in
                    if let base = bytes.baseAddress { memcpy(dest, base, bytes.count) }
                }
            } else {
                for (index, channel) in channels.enumerated() {
                    let converted = channel.map(convert)
                    let dest = try XCTUnwrap(list[index].mData)
                    converted.withUnsafeBytes { bytes in
                        if let base = bytes.baseAddress { memcpy(dest, base, bytes.count) }
                    }
                }
            }
        }

        switch commonFormat {
        case .pcmFormatFloat32: try fill { Float($0) / 32_768 }
        case .pcmFormatInt16: try fill { $0 }
        case .pcmFormatInt32: try fill { Int32($0) << 16 }
        default: XCTFail("Unsupported test commonFormat: \(commonFormat)")
        }
        return buffer
    }

    /// Every channel must have the same number of samples.
    static func sampleBuffer(channels: [[Int16]], at seconds: Double, sampleRate: Double = 16_000,
                             commonFormat: AVAudioCommonFormat = .pcmFormatFloat32,
                             interleaved: Bool = true) throws -> CMSampleBuffer {
        let format = try audioFormat(channels: channels.count, sampleRate: sampleRate,
                                     commonFormat: commonFormat, interleaved: interleaved)
        let frameCount = channels[0].count
        let samples = interleaved
            ? (0..<frameCount).flatMap { frame in channels.map { $0[frame] } }
            : channels.flatMap { $0 }
        switch commonFormat {
        case .pcmFormatFloat32:
            return try sampleBuffer(samples.map { Float($0) / 32_768 }, frameCount: frameCount, format: format, at: seconds)
        case .pcmFormatInt16:
            return try sampleBuffer(samples, frameCount: frameCount, format: format, at: seconds)
        case .pcmFormatInt32:
            return try sampleBuffer(samples.map { Int32($0) << 16 }, frameCount: frameCount, format: format, at: seconds)
        default:
            XCTFail("Unsupported test commonFormat: \(commonFormat)")
            return try sampleBuffer(samples, frameCount: frameCount, format: format, at: seconds)
        }
    }

    private static func sampleBuffer<Sample>(_ samples: [Sample], frameCount: Int, format: AVAudioFormat,
                                             at seconds: Double) throws -> CMSampleBuffer {
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            asbd: format.streamDescription, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description), noErr)
        var block: CMBlockBuffer?
        let byteCount = samples.count * MemoryLayout<Sample>.size
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: byteCount, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &block), kCMBlockBufferNoErr)
        let data = try XCTUnwrap(block)
        try samples.withUnsafeBytes {
            XCTAssertEqual(CMBlockBufferReplaceDataBytes(with: try XCTUnwrap($0.baseAddress),
                blockBuffer: data, offsetIntoDestination: 0, dataLength: byteCount), kCMBlockBufferNoErr)
        }
        let timescale = CMTimeScale(format.sampleRate)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: timescale),
            presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: timescale), decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
            formatDescription: try XCTUnwrap(description), sampleCount: frameCount, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result), noErr)
        return try XCTUnwrap(result)
    }
}
