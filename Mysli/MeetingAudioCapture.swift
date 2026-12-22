import AVFoundation
import CoreMedia
import ScreenCaptureKit
import os

protocol MeetingAudioCapturing {
    /// The caller reads the host clock just before this call to set the recording's origin.
    /// A buffer can start before the origin; `RecordingClock` clips those frames.
    /// `microphoneID` is the CoreAudio UID of a connected microphone. Nil is the system default.
    @MainActor
    func start(into meeting: MeetingFolder, clock: RecordingClock, microphoneID: String?,
               onInterrupted: @escaping @MainActor (RecordingInterruption) -> Void) async throws -> ActiveRecording
}

protocol ActiveRecording: AnyObject {
    /// Set on the main actor just before `onInterrupted` runs. The capture can
    /// end before `start` returns, while the caller cannot yet match the
    /// callback to this recording, so the caller checks this afterwards.
    var endInterruption: RecordingInterruption? { get }
    /// Converted buffers with file positions, for the live view. Omits inserted silence and
    /// converter drain output. Bounded and lossy (see `LiveAudioFeed`), with one reader per
    /// stream. Finishes when the recording stops or is interrupted.
    var writtenAudio: [MeetingTrack: AsyncStream<WrittenAudio>] { get }
    @MainActor func audioLevels() -> RecordingAudioLevels
    @MainActor func microphoneActivity() -> MicrophoneActivity
    /// Every buffer the sample queue takes after this call is cut by `clock`. The caller reads
    /// the click time and calls this in one main-actor step. A buffer reaches the queue only
    /// after its audio was captured, so no buffer already written holds audio from after it.
    @MainActor func apply(_ clock: RecordingClock)
    /// Records from this microphone from now on, also while paused. Nil is the system default. When
    /// macOS refuses the change, the recording goes on as it was, and the next call tries again.
    @MainActor func useMicrophone(_ id: String?)
    @MainActor func stop()
}

/// When the microphone last sent something, before echo cancellation. Echo cancellation can make
/// real sound quiet, so its output says nothing about the microphone.
struct MicrophoneActivity: Equatable, Sendable {
    var lastBuffer: HostTime?
    var lastSound: HostTime?
}

/// What one track received, for the log at the end.
private struct TrackTotals {
    /// At most one step of 16-bit audio, about -90 dBFS. The noise of a quiet room through a working
    /// microphone is about 30 dB louder, so only a muted, blocked, or dead input stays below this.
    static let digitalSilencePeak: Int32 = 1

    var buffers = 0
    private var frames = 0
    private var peak: Int32 = 0
    private var squares = 0.0

    /// Returns true when `samples` hold more than digital silence.
    mutating func add(_ samples: UnsafeBufferPointer<Int16>) -> Bool {
        var loudest: Int32 = 0
        for sample in samples {
            loudest = max(loudest, abs(Int32(sample)))
            squares += Double(sample) * Double(sample)
        }
        frames += samples.count
        peak = max(peak, loudest)
        return loudest > Self.digitalSilencePeak
    }

    var logText: String {
        let seconds = Double(frames) / AudioTrackWriter.fileFormat.sampleRate
        let rms = frames > 0 ? (squares / Double(frames)).squareRoot() : 0
        return "buffers=\(buffers), seconds=\(Int(seconds.rounded())), peak=\(Self.dBFS(Double(peak))), rms=\(Self.dBFS(rms))"
    }

    private static func dBFS(_ level: Double) -> String {
        level > 0 ? String(format: "%.1f dBFS", 20 * log10(level / 32_768)) : "digital silence"
    }
}

final class ScreenCaptureMeetingAudio: MeetingAudioCapturing {
    @MainActor
    func start(into meeting: MeetingFolder, clock: RecordingClock, microphoneID: String?,
               onInterrupted: @escaping @MainActor (RecordingInterruption) -> Void) async throws -> ActiveRecording {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch SCStreamError.userDeclined {
            throw MeetingCaptureError.screenRecordingDeclined
        }
        // The stream is bound to a display. The built-in one is the least
        // likely to be unplugged in the middle of a call.
        guard let display = content.displays.first(where: { CGDisplayIsBuiltin($0.displayID) != 0 })
                ?? content.displays.first else { throw MeetingCaptureError.noDisplay }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let captureID = microphoneID.flatMap(Self.captureID)

        let recording = try ScreenCaptureRecording(meeting: meeting, clock: clock, onInterrupted: onInterrupted)
        let stream = SCStream(filter: filter, configuration: Self.configuration(microphoneID: captureID), delegate: recording)
        do {
            for type in [SCStreamOutputType.audio, .microphone] {
                try stream.addStreamOutput(recording, type: type, sampleHandlerQueue: recording.queue)
            }
            recording.stream = stream
            recording.acceptMicrophoneChanges(from: captureID, captureID: Self.captureID) {
                try await stream.updateConfiguration(Self.configuration(microphoneID: $0))
            }
            try await stream.startCapture()
        } catch {
            recording.stop()
            throw error
        }
        return recording
    }

    /// A change of the microphone sends a complete new configuration, so only the microphone may differ.
    private static func configuration(microphoneID: String?) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 1
        config.captureMicrophone = true
        config.microphoneCaptureDeviceID = microphoneID
        // No .screen output is added (audio arrives without one, measured),
        // but the stream still captures the display, so keep that tiny.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        return config
    }

    /// ScreenCaptureKit takes the `uniqueID` of an `AVCaptureDevice`. It was equal to the CoreAudio UID for
    /// all three inputs of one Mac (measured). A UID without such a device gives nil, the system default.
    /// Nobody has seen what ScreenCaptureKit does with an unknown ID.
    private static func captureID(_ uid: String) -> String? {
        guard AVCaptureDevice(uniqueID: uid) != nil else {
            Log.meeting.error("The capture does not know the chosen microphone, so it uses the system default")
            return nil
        }
        return uid
    }
}

/// `rawValue` is for the log and for a problem report.
enum MeetingCaptureError: String, LocalizedError {
    case noDisplay
    case screenRecordingDeclined
    case unsupportedAudioFormat
    case startTimedOut

    var errorDescription: String? {
        let app = Bundle.main.appName
        switch self {
        case .noDisplay: return "No display is available to capture audio from."
        case .screenRecordingDeclined: return "\(app) needs Screen Recording permission to record a meeting."
        case .unsupportedAudioFormat: return "\(app) cannot convert the audio format of this device."
        case .startTimedOut: return "macOS did not start the audio capture in time. Try again. If this happens again, restart your Mac."
        }
    }
}

extension MeetingTrack {
    init?(_ type: SCStreamOutputType) {
        switch type {
        case .audio: self = .system
        case .microphone: self = .microphone
        default: return nil
        }
    }
}

final class ScreenCaptureRecording:NSObject, ActiveRecording, SCStreamOutput, SCStreamDelegate {
    /// Where the recording's first buffer, of either track, may start, in seconds after the
    /// clock's origin. The origin is read just before the capture starts, so a first buffer
    /// outside this range means the presentation times are not on the host clock, and padding
    /// to them would write the wrong amount of silence. The other track's first buffer is not
    /// checked: ScreenCaptureKit can send no system audio while the Mac is silent, as in a
    /// waiting room, so it can come much later.
    private static let firstBufferOffsets: ClosedRange<TimeInterval> = -1...60

    let queue = DispatchQueue(label: "mysli.meeting-audio")
    @MainActor var stream: SCStream?
    private(set) var endInterruption: RecordingInterruption?
    private let onInterrupted: @MainActor (RecordingInterruption) -> Void
    private let writers: [MeetingTrack: AudioTrackWriter]
    private let feeds: [MeetingTrack: LiveAudioFeed]
    private let echoCanceller = MeetingEchoCanceller()
    private let log: Log
    private let hostNow: () -> HostTime

    typealias MicrophoneUpdate = @MainActor (String?) async throws -> Void
    /// How long after a change of the microphone its buffers can still overlap what is written.
    private static let realignTime: TimeInterval = 5
    /// Capture IDs. Nil is the system default.
    @MainActor private var requestedMicrophone: String?
    @MainActor private var appliedMicrophone: String?
    @MainActor private var isUpdatingMicrophone = false
    @MainActor private var microphoneCaptureID: (String) -> String? = { $0 }
    /// Nil before the capture starts and after it stops.
    @MainActor private var updateMicrophone: MicrophoneUpdate?

    /// The latest clock from the controller. Both outputs stamp buffers on the host clock
    /// (measured), so one clock cuts both tracks on one timeline. The queue copies it once
    /// per buffer and never changes it.
    private let clock: OSAllocatedUnfairLock<RecordingClock>
    private var startedTracks: Set<MeetingTrack> = []
    private var loggedFormats: [MeetingTrack: AudioSourceFormat] = [:]
    private var isClosed = false
    private var totals: [MeetingTrack: TrackTotals] = [:]
    private let meter = OSAllocatedUnfairLock(initialState: RecordingAudioMeter())
    private let microphone = OSAllocatedUnfairLock(initialState: MicrophoneActivity())

    var writtenAudio: [MeetingTrack: AsyncStream<WrittenAudio>] { feeds.mapValues(\.audio) }

    @MainActor
    func audioLevels() -> RecordingAudioLevels {
        let snapshot = meter.withLock { $0 }
        return snapshot.levels(at: ProcessInfo.processInfo.systemUptime)
    }

    @MainActor
    func microphoneActivity() -> MicrophoneActivity { microphone.withLock { $0 } }

    @MainActor
    func apply(_ clock: RecordingClock) {
        self.clock.withLock {
            assert($0.origin == clock.origin, "A clock only gains boundaries; its origin never changes.")
            $0 = clock
        }
    }

    /// `applied` is the microphone that the capture starts with. `captureID` gives the ID that macOS
    /// takes for a CoreAudio UID, or nil when it has none. `update` changes the running stream.
    @MainActor
    func acceptMicrophoneChanges(from applied: String?, captureID: @escaping (String) -> String?,
                                 update: @escaping MicrophoneUpdate) {
        requestedMicrophone = applied
        appliedMicrophone = applied
        microphoneCaptureID = captureID
        updateMicrophone = update
    }

    @MainActor
    func useMicrophone(_ id: String?) {
        requestedMicrophone = id.flatMap(microphoneCaptureID)
        guard !isUpdatingMicrophone, updateMicrophone != nil, requestedMicrophone != appliedMicrophone else { return }
        isUpdatingMicrophone = true
        Task { await applyRequestedMicrophone() }
    }

    /// One update at a time, so that the last request wins. After a failure it stops, unless the user
    /// chose another microphone in the meantime.
    @MainActor
    private func applyRequestedMicrophone() async {
        defer { isUpdatingMicrophone = false }
        while let updateMicrophone, requestedMicrophone != appliedMicrophone {
            let id = requestedMicrophone
            // Never the ID: it can hold the name of the device.
            let name = id == nil ? "system default" : "chosen microphone"
            do {
                try await updateMicrophone(id)
            } catch {
                log.error("The recording could not change to the \(name, privacy: .public): \(ErrorTag(error))")
                guard requestedMicrophone != id else { return }
                continue
            }
            guard self.updateMicrophone != nil else { return }
            appliedMicrophone = id
            microphoneChanged(at: hostNow())
            log.notice("The recording changed to the \(name, privacy: .public)")
        }
    }

    /// Buffers of the new device can come before this runs, and buffers of the old one a little after it.
    private func microphoneChanged(at time: HostTime) {
        queue.async { [self] in
            guard !isClosed else { return }
            writers[.microphone]?.realign(until: time + Self.realignTime)
            do {
                try publishCleanedMicrophone(echoCanceller.flush())
            } catch {
                // Not the end of the recording: when the file really fails, the next buffer ends it.
                log.error("Could not write the last audio of the old microphone: \(ErrorTag(error))")
            }
            echoCanceller.reset()
        }
    }

    init(meeting: MeetingFolder, clock: RecordingClock,
         log: Log = .meeting,
         hostNow: @escaping () -> HostTime = HostTime.now,
         onInterrupted: @escaping @MainActor (RecordingInterruption) -> Void) throws {
        self.log = log
        self.hostNow = hostNow
        self.onInterrupted = onInterrupted
        var writers: [MeetingTrack: AudioTrackWriter] = [:]
        for track in MeetingTrack.allCases {
            writers[track] = try AudioTrackWriter(url: meeting.audioURL(track))
        }
        self.writers = writers
        feeds = Dictionary(uniqueKeysWithValues: MeetingTrack.allCases.map { ($0, LiveAudioFeed()) })
        self.clock = OSAllocatedUnfairLock(initialState: clock)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isClosed, let track = MeetingTrack(type), sampleBuffer.isValid else { return }
        let clock = self.clock.withLock { $0 }
        let isRecordingStart = startedTracks.isEmpty
        let format = AudioSourceFormat(sampleBuffer)
        if startedTracks.insert(track).inserted {
            loggedFormats[track] = format
            let offset = HostTime(sampleBuffer.presentationTimeStamp) - clock.origin
            let offsetText = String(format: "%.3f", offset)
            log.notice("First \(String(describing: track), privacy: .public) buffer starts \(offsetText, privacy: .public) s after the clock origin (\(format))")
            guard !isRecordingStart || Self.firstBufferOffsets.contains(offset) else {
                interrupt(reason: "\(Bundle.main.appName) could not match the audio clock (offset \(Int(offset.rounded())) s).",
                          safeCode: .audioClockOffset,
                          cause: "the first buffer is \(offsetText, privacy: .public) s from the clock origin")
                return
            }
        } else if loggedFormats[track] != format, sampleBuffer.numSamples > 0 {
            loggedFormats[track] = format
            log.notice("The \(String(describing: track), privacy: .public) format changed to \(format)")
        }
        do {
            try process(sampleBuffer, track: track, clock: clock)
        } catch {
            interrupt(reason: "\(Bundle.main.appName) could not write the audio file (\(error.localizedDescription)).",
                      safeCode: SafeProblemCode(error: error),
                      cause: "could not process a \(String(describing: track), privacy: .public) buffer, \(ErrorTag(error))")
        }
    }

    private func process(_ sampleBuffer: CMSampleBuffer, track: MeetingTrack, clock: RecordingClock) throws {
        guard let writer = writers[track] else { return }
        let converted = try writer.convert(sampleBuffer, clock: clock)
        let hasSound = measure(converted.pieces, of: track)
        if track == .microphone, sampleBuffer.numSamples > 0 {
            let time = HostTime(sampleBuffer.presentationTimeStamp)
            microphone.withLock {
                $0.lastBuffer = time
                if hasSound { $0.lastSound = time }
            }
        }
        switch track {
        case .system:
            for piece in converted.pieces {
                if piece.isDrained {
                    try writer.write(piece.buffer, at: piece.startSample)
                } else {
                    let audio = try writer.writeAndPublish(piece.buffer, at: piece.startSample)
                    publish(audio, for: .system)
                }
                let samples = UnsafeBufferPointer(start: piece.buffer.int16ChannelData![0],
                                                  count: Int(piece.buffer.frameLength))
                let cleaned = echoCanceller.feedSystem(samples, at: piece.startSample, run: piece.run)
                try publishCleanedMicrophone(cleaned)
            }
        case .microphone:
            if converted.formatChanged {
                try publishCleanedMicrophone(echoCanceller.flush())
                echoCanceller.reset()
            }
            for piece in converted.pieces {
                if piece.isDrained {
                    // Flush live audio of `piece.run` before writing its trailing converter drain
                    // frames, without disturbing a newer run if `.system` already advanced.
                    try publishCleanedMicrophone(echoCanceller.finishRun(piece.run))
                    try writer.write(piece.buffer, at: piece.startSample)
                } else {
                    let samples = UnsafeBufferPointer(start: piece.buffer.int16ChannelData![0],
                                                      count: Int(piece.buffer.frameLength))
                    let cleaned = echoCanceller.feedMicrophone(samples, at: piece.startSample, run: piece.run)
                    try publishCleanedMicrophone(cleaned)
                }
            }
            if let closedRun = converted.closedRun {
                try publishCleanedMicrophone(echoCanceller.finishRun(closedRun))
            }
        }
    }

    private func measure(_ pieces: [AudioTrackWriter.ConvertedAudio.Piece], of track: MeetingTrack) -> Bool {
        var total = totals[track] ?? TrackTotals()
        total.buffers += 1
        var hasSound = false
        for piece in pieces {
            let samples = UnsafeBufferPointer(start: piece.buffer.int16ChannelData![0], count: Int(piece.buffer.frameLength))
            if total.add(samples) { hasSound = true }
        }
        totals[track] = total
        return hasSound
    }

    private func publish(_ audio: WrittenAudio, for track: MeetingTrack) {
        let receivedAt = ProcessInfo.processInfo.systemUptime
        meter.withLock { $0.record(rms: audio.rms, for: track, at: receivedAt) }
        feeds[track]?.offer(audio)
    }

    private func publishCleanedMicrophone(_ chunks: [CleanedAudioChunk], updateMeter: Bool = true) throws {
        guard let writer = writers[.microphone] else { return }
        for chunk in chunks {
            guard let audio = try writer.writeCleaned(chunk) else { continue }
            if updateMeter {
                publish(audio, for: .microphone)
            } else {
                feeds[.microphone]?.offer(audio)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Async: the SDK does not say which thread calls this, and a sync
        // hop from `queue` onto itself would deadlock.
        queue.async {
            self.interrupt(reason: error.localizedDescription,
                           safeCode: SafeProblemCode(error: error),
                           cause: "the stream stopped with \(ErrorTag(error))")
        }
    }

    @MainActor
    func stop() {
        stopStream()
        queue.sync { closeFiles() }
    }

    /// `reason` is for the screen and can hold an error description. `cause` is for the log. `safeCode` is
    /// for a problem report.
    private func interrupt(reason: String, safeCode: SafeProblemCode, cause: LogMessage) {
        guard !isClosed else { return }
        log.error("The recording was interrupted: \(cause)")
        closeFiles()
        let interruption = RecordingInterruption(reason: reason, safeCode: safeCode)
        Task { @MainActor in
            stopStream()
            endInterruption = interruption
            onInterrupted(interruption)
        }
    }

    private func closeFiles() {
        guard !isClosed else { return }
        isClosed = true
        do {
            try publishCleanedMicrophone(echoCanceller.flush(), updateMeter: false)
        } catch {
            log.error("Failed to flush microphone echo canceller on close: \(ErrorTag(error), privacy: .public)")
        }
        if !startedTracks.isEmpty || echoCanceller.stats.processedFrames > 0 {
            log.notice(echoCanceller.stats.logLine)
        }
        echoCanceller.reset()
        for writer in writers.values { writer.close() }
        for feed in feeds.values { feed.finish() }
        meter.withLock { $0 = RecordingAudioMeter() }
        for track in MeetingTrack.allCases {
            let text = (totals[track] ?? TrackTotals()).logText
            log.notice("The \(String(describing: track), privacy: .public) track received \(text, privacy: .public)")
        }
    }

    @MainActor
    private func stopStream() {
        updateMicrophone = nil
        stream?.stopCapture { [log] error in
            if let error { log.error("Could not stop the capture stream: \(ErrorTag(error))") }
        }
        stream = nil
    }
}

/// The format that a device sends, for the log. It never holds the device name, because that
/// can contain a person's name.
enum AudioSourceFormat: Equatable, PublicLogValue {
    case unreadable
    case linearPCM(sampleRate: Double, channels: UInt32, bits: UInt32, isFloat: Bool, isInterleaved: Bool)
    case other(formatID: AudioFormatID)

    init(_ sampleBuffer: CMSampleBuffer) {
        guard let stream = sampleBuffer.formatDescription?.audioStreamBasicDescription else {
            self = .unreadable
            return
        }
        guard stream.mFormatID == kAudioFormatLinearPCM else {
            self = .other(formatID: stream.mFormatID)
            return
        }
        self = .linearPCM(sampleRate: stream.mSampleRate, channels: stream.mChannelsPerFrame,
                          bits: stream.mBitsPerChannel,
                          isFloat: stream.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                          isInterleaved: stream.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0)
    }

    var description: String {
        switch self {
        case .unreadable:
            return "no readable format description"
        case let .linearPCM(sampleRate, channels, bits, isFloat, isInterleaved):
            return "\(sampleRate) Hz, \(channels) ch, \(isFloat ? "Float" : "Int")\(bits), "
                + (isInterleaved ? "interleaved" : "non-interleaved")
        case let .other(formatID):
            return "not linear PCM, format ID \(formatID)"
        }
    }
}

/// One converted buffer, exactly as it went into a track's file: 16 kHz mono Int16.
/// `@unchecked Sendable`: the writer makes a new output buffer for each conversion and never
/// touches it after returning it.
struct WrittenAudio: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    /// File position, in seconds, of the first frame.
    let filePosition: TimeInterval
    let rms: Double
}

/// The hand-off from the sample queue to one live analyzer. When `capacity` buffers wait, the
/// oldest is dropped, so `offer` never waits and a slow analyzer cannot slow the recording.
/// The analyzer sees the hole through the next buffer's file position.
final class LiveAudioFeed: Sendable {
    /// About 5 s of ScreenCaptureKit's roughly 20 ms buffers.
    static let capacity = 256

    let audio: AsyncStream<WrittenAudio>
    private let continuation: AsyncStream<WrittenAudio>.Continuation

    init(capacity: Int = LiveAudioFeed.capacity) {
        (audio, continuation) = AsyncStream.makeStream(of: WrittenAudio.self,
                                                       bufferingPolicy: .bufferingNewest(capacity))
    }

    func offer(_ audio: WrittenAudio) {
        continuation.yield(audio)
    }

    func finish() {
        continuation.finish()
    }
}

/// Writes one track as 16 kHz, mono, 16-bit linear PCM in a CAF file, the
/// format SpeechAnalyzer works in, about 115 MB per hour. LPCM in CAF has no
/// index to finalize, so the file stays readable up to the last write after
/// a crash (measured with `kill -9`).
final class AudioTrackWriter {
    static let fileFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                          channels: 1, interleaved: true)!
    private let file: AVAudioFile
    struct ConvertedAudio {
        struct Piece {
            let run: Int
            let startSample: Int64
            let buffer: AVAudioPCMBuffer
            /// Converter drain output at a pause or run boundary: written to the file only,
            /// never emitted as `WrittenAudio`.
            let isDrained: Bool
        }

        let pieces: [Piece]
        /// Set on the single transition where a run closes into a pause (even if the converter
        /// drained 0 frames, as at 16 kHz). Nil on subsequent buffers inside the same pause.
        let closedRun: Int?
        /// True when the device's format changed in mid-call, also when both formats mix to the
        /// same mono format and the converter stays.
        let formatChanged: Bool
    }

    /// The device format of the last converted piece, before any mix to mono.
    private var sourceFormat: AVAudioFormat?
    private var mixer = MultichannelMixer()

    /// Built from each buffer's own format and rebuilt when it changes: the
    /// microphone's format depends on the device (24 kHz for AirPods, 48 kHz
    /// built in), and the device can change in the middle of a call.
    private var converter: AVAudioConverter?
    /// The run the converter last took input for. Nil after a drain.
    private var openRun: Int?
    /// Expected 16 kHz file sample position after all converted pieces emitted so far.
    private var convertedFramePosition: AVAudioFramePosition = 0
    private var realignEnd: HostTime?
    /// One buffer can be shorter than the overlap. The next one then has no tolerance, or the rest of the
    /// overlap would stay.
    private var droppedLastPiece = false

    init(url: URL) throws {
        file = try AVAudioFile(forWriting: url, settings: Self.fileFormat.settings,
                               commonFormat: .pcmFormatInt16, interleaved: true)
    }

    /// Also while a writer has the file open. Measured: until `close()`, the writer leaves the CAF
    /// data chunk size at -1 and never rewrites the header, so a new reader takes its length from
    /// the file size, and it reads every frame written so far with the exact sample values. A
    /// reader that stays open does not see later frames, so read with a new `AVAudioFile` each time.
    static func frameCount(at url: URL) throws -> Int64 {
        try AVAudioFile(forReading: url).length
    }

    /// Reads exact 16 kHz mono PCM float frames from a recording track file, validating format and bounds.
    nonisolated static func readSamples(from url: URL, frames: Range<Int64>) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.fileFormat.sampleRate == fileFormat.sampleRate, file.fileFormat.channelCount == 1,
              frames.lowerBound >= 0, frames.upperBound <= file.length else {
            throw MeetingStepError("The audio file does not hold frames \(frames) at 16 kHz.")
        }
        let wanted = Int(frames.upperBound - frames.lowerBound)
        guard wanted > 0 else { return [] }
        let chunk = AVAudioFrameCount(Int(fileFormat.sampleRate) * 60)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else {
            throw MeetingStepError("Could not make an audio buffer.")
        }
        file.framePosition = frames.lowerBound
        var samples: [Float] = []
        samples.reserveCapacity(wanted)
        while samples.count < wanted {
            try file.read(into: buffer, frameCount: min(chunk, AVAudioFrameCount(wanted - samples.count)))
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        guard samples.count == wanted else {
            throw MeetingStepError("The audio file ended after \(samples.count) of \(wanted) frames.")
        }
        return samples
    }

    /// Scans a 16 kHz mono track once for `windowFrames`-sized windows that contain speech
    /// (at least one sample with `abs(sample) >= speechPeak`). Drops a trailing window shorter
    /// than `minimumTailFrames` when there is already a full window before it, while keeping a
    /// short file whose only window starts at frame 0.
    nonisolated static func speechWindows(in url: URL, windowFrames: Int64, minimumTailFrames: Int64,
                                          speechPeak: Float = LanguageSampleWindows.speechPeak) throws -> [Range<Int64>] {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.fileFormat.sampleRate == fileFormat.sampleRate, file.fileFormat.channelCount == 1 else {
            throw MeetingStepError("The audio file is not 16 kHz mono.")
        }
        let length = file.length
        guard windowFrames > 0, length > 0 else { return [] }
        let chunk = AVAudioFrameCount(min(min(windowFrames, length), Int64(fileFormat.sampleRate) * 30))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else {
            throw MeetingStepError("Could not make an audio buffer.")
        }
        var windows: [Range<Int64>] = []
        var start: Int64 = 0
        while start < length {
            try Task.checkCancellation()
            let end = min(start + windowFrames, length)
            let count = end - start
            if start > 0 && count < minimumTailFrames { break }
            var remaining = count
            var foundSpeech = false
            while remaining > 0 {
                let toRead = AVAudioFrameCount(min(Int64(chunk), remaining))
                try file.read(into: buffer, frameCount: toRead)
                guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else {
                    throw MeetingStepError("The audio file ended after \(end - remaining) of \(length) frames.")
                }
                let readFrames = Int64(buffer.frameLength)
                remaining -= min(remaining, readFrames)
                if !foundSpeech {
                    let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
                    if samples.contains(where: { abs($0) >= speechPeak }) {
                        foundSpeech = true
                    }
                }
            }
            if foundSpeech {
                windows.append(start..<end)
            }
            start = end
        }
        return windows
    }

    /// Writes the frames of `sampleBuffer` that `clock` keeps, each at its file position, and
    /// pads gaps with silence, so each resume leaves the clock's gap. Returns each converted
    /// buffer it wrote; a buffer inside a pause returns none.
    func append(_ sampleBuffer: CMSampleBuffer, clock: RecordingClock) throws -> [WrittenAudio] {
        let converted = try convert(sampleBuffer, clock: clock)
        var written: [WrittenAudio] = []
        for piece in converted.pieces {
            if piece.isDrained {
                try write(piece.buffer, at: piece.startSample)
            } else {
                written.append(try writeAndPublish(piece.buffer, at: piece.startSample))
            }
        }
        return written
    }

    /// Call after a change of the device. Its first buffer can start before the end of what the old
    /// device wrote. Written after that end, it and all later audio of the device would stay late. So for
    /// buffers that start by `end`, `convert` drops the frames whose time is written already.
    func realign(until end: HostTime) {
        realignEnd = end
    }

    /// Cuts and converts `sampleBuffer` to 16 kHz mono Int16 pieces tagged with their target
    /// file sample positions without writing to disk yet.
    func convert(_ sampleBuffer: CMSampleBuffer, clock: RecordingClock) throws -> ConvertedAudio {
        let frameCount = sampleBuffer.numSamples
        guard frameCount > 0 else { return ConvertedAudio(pieces: [], closedRun: nil, formatChanged: false) }
        guard let description = sampleBuffer.formatDescription?.audioStreamBasicDescription,
              let inputFormat = Self.inputFormat(description) else {
            throw MeetingCaptureError.unsupportedAudioFormat
        }
        let start = HostTime(sampleBuffer.presentationTimeStamp)
        let cut = clock.cut(start: start, frameCount: frameCount, sampleRate: inputFormat.sampleRate)
        let realigns = realignEnd.map { start <= $0 } ?? false
        var pieces: [ConvertedAudio.Piece] = []
        var formatChanged = false
        for piece in cut.pieces {
            let overlap = realigns ? AudioTimeline.overlapFrames(
                written: convertedFramePosition, bufferStart: piece.filePosition,
                sampleRate: Self.fileFormat.sampleRate, sourceRate: inputFormat.sampleRate,
                tolerance: droppedLastPiece ? 0 : AudioTimeline.tolerance) : 0
            droppedLastPiece = overlap >= piece.frames.count
            // Before the format and the run: a late buffer of the old device must not change them.
            if droppedLastPiece { continue }
            let frames = piece.frames.dropFirst(overlap)
            let filePosition = piece.filePosition + Double(overlap) / inputFormat.sampleRate
            if let openRun, openRun != piece.run {
                pieces.append(contentsOf: try drainConverted(forRun: openRun))
            }
            if let sourceFormat, sourceFormat != inputFormat { formatChanged = true }
            sourceFormat = inputFormat
            let input = try mixedToMono(copy(frames, of: sampleBuffer, format: inputFormat))
            let silence = AudioTimeline.silenceFrames(
                written: convertedFramePosition, bufferStart: filePosition, sampleRate: Self.fileFormat.sampleRate)
            convertedFramePosition += Int64(silence)
            if let output = try convertBuffer(input) {
                pieces.append(ConvertedAudio.Piece(run: piece.run, startSample: convertedFramePosition,
                                                   buffer: output, isDrained: false))
                convertedFramePosition += Int64(output.frameLength)
            }
            openRun = piece.run
        }
        var closedRun: Int?
        if cut.endsInPause, let run = openRun {
            closedRun = run
            pieces.append(contentsOf: try drainConverted(forRun: run))
        }
        return ConvertedAudio(pieces: pieces, closedRun: closedRun, formatChanged: formatChanged)
    }

    func write(_ buffer: AVAudioPCMBuffer, at startSample: Int64) throws {
        guard buffer.frameLength > 0 else { return }
        assert(startSample >= file.framePosition, "Track writes must never move backward in the CAF file.")
        if startSample > file.framePosition {
            try writeSilence(frames: AVAudioFrameCount(clamping: startSample - file.framePosition))
        }
        try file.write(from: buffer)
    }

    func writeAndPublish(_ buffer: AVAudioPCMBuffer, at startSample: Int64) throws -> WrittenAudio {
        assert(startSample >= file.framePosition, "Track writes must never move backward in the CAF file.")
        if startSample > file.framePosition {
            try writeSilence(frames: AVAudioFrameCount(clamping: startSample - file.framePosition))
        }
        let writtenStart = file.framePosition
        try file.write(from: buffer)
        let position = Double(writtenStart) / Self.fileFormat.sampleRate
        return WrittenAudio(buffer: buffer, filePosition: position, rms: Self.rms(of: buffer))
    }

    func writeCleaned(_ chunk: CleanedAudioChunk) throws -> WrittenAudio? {
        guard !chunk.samples.isEmpty else { return nil }
        let frameCount = AVAudioFrameCount(chunk.samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.fileFormat, frameCapacity: frameCount) else {
            throw MeetingCaptureError.unsupportedAudioFormat
        }
        buffer.frameLength = frameCount
        chunk.samples.withUnsafeBufferPointer { src in
            buffer.int16ChannelData![0].update(from: src.baseAddress!, count: chunk.samples.count)
        }
        return try writeAndPublish(buffer, at: chunk.startSample)
    }

    private static func inputFormat(_ description: AudioStreamBasicDescription) -> AVAudioFormat? {
        var description = description
        guard description.mChannelsPerFrame > 2 else { return AVAudioFormat(streamDescription: &description) }
        // Without a layout, AVAudioFormat is nil for more than 2 channels.
        guard description.mFormatID == kAudioFormatLinearPCM,
              let layout = MultichannelMixer.discreteLayout(channels: description.mChannelsPerFrame) else { return nil }
        return AVAudioFormat(streamDescription: &description, channelLayout: layout)
    }

    private func mixedToMono(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        do {
            return try mixer.mono(input)
        } catch is MultichannelMixer.Failure {
            throw MeetingCaptureError.unsupportedAudioFormat
        }
    }

    private func copy(_ frames: Range<Int>, of sampleBuffer: CMSampleBuffer,
                      format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames.count)) else {
            throw MeetingCaptureError.unsupportedAudioFormat
        }
        input.frameLength = AVAudioFrameCount(frames.count)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: Int32(frames.lowerBound), frameCount: Int32(frames.count), into: input.mutableAudioBufferList)
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return input
    }

    private func convertBuffer(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        if converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: Self.fileFormat)
            converter?.downmix = true
        }
        guard let converter else { throw MeetingCaptureError.unsupportedAudioFormat }

        let capacity = AVAudioFrameCount((Double(input.frameLength) * Self.fileFormat.sampleRate
                                          / input.format.sampleRate).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.fileFormat, frameCapacity: capacity) else {
            throw MeetingCaptureError.unsupportedAudioFormat
        }
        var consumed = false
        var conversionError: NSError?
        // .noDataNow instead of .endOfStream keeps the converter's state, so
        // the next buffer continues the same resampled stream.
        let result = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        if result == .error { throw conversionError ?? NSError(domain: NSOSStatusErrorDomain, code: -1) }
        guard output.frameLength > 0 else { return nil }
        return output
    }

    /// Collects the frames the converter still holds back (6 at 48 kHz, measured) and resets
    /// it, so no pre-pause frame comes out after the resume gap. The drained frames go to the
    /// file only, not into a `WrittenAudio`.
    private func drainConverted(forRun run: Int) throws -> [ConvertedAudio.Piece] {
        openRun = nil
        guard let converter else { return [] }
        defer { converter.reset() }
        var drained: [ConvertedAudio.Piece] = []
        // `convert` reports .endOfStream only on a call that returns no frames.
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData {
            guard let output = AVAudioPCMBuffer(pcmFormat: Self.fileFormat, frameCapacity: 1_024) else {
                throw MeetingCaptureError.unsupportedAudioFormat
            }
            var conversionError: NSError?
            status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if status == .error { throw conversionError ?? NSError(domain: NSOSStatusErrorDomain, code: -1) }
            guard output.frameLength > 0 else { break }
            drained.append(ConvertedAudio.Piece(run: run, startSample: convertedFramePosition,
                                                buffer: output, isDrained: true))
            convertedFramePosition += Int64(output.frameLength)
        }
        return drained
    }

    private static func rms(of buffer: AVAudioPCMBuffer) -> Double {
        let samples = UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength))
        let squares = samples.reduce(0.0) { sum, sample in
            let normalized = Double(sample) / 32_768
            return sum + normalized * normalized
        }
        return sqrt(squares / Double(samples.count))
    }

    func close() {
        file.close()
    }

    private func writeSilence(frames: AVAudioFrameCount) throws {
        var remaining = frames
        while remaining > 0 {
            let chunk = min(remaining, 16_000)
            guard let silence = AVAudioPCMBuffer(pcmFormat: Self.fileFormat, frameCapacity: chunk) else {
                throw MeetingCaptureError.unsupportedAudioFormat
            }
            silence.frameLength = chunk
            for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                memset(buffer.mData, 0, Int(buffer.mDataByteSize))
            }
            try file.write(from: silence)
            remaining -= chunk
        }
    }
}

enum AudioTimeline {
    static let tolerance: TimeInterval = 0.05

    static func silenceFrames(written: AVAudioFramePosition, bufferStart: TimeInterval,
                              sampleRate: Double, tolerance: TimeInterval = tolerance) -> AVAudioFrameCount {
        let expected = AVAudioFramePosition((bufferStart * sampleRate).rounded())
        let gap = expected - written
        return gap > AVAudioFramePosition(tolerance * sampleRate) ? AVAudioFrameCount(clamping: gap) : 0
    }

    /// How many frames at the start of a buffer have a time that is written already, at `sourceRate`.
    /// `written` counts frames at `sampleRate`. Zero for an overlap inside the tolerance.
    static func overlapFrames(written: AVAudioFramePosition, bufferStart: TimeInterval, sampleRate: Double,
                              sourceRate: Double, tolerance: TimeInterval) -> Int {
        let overlap = Double(written) / sampleRate - bufferStart
        return overlap > tolerance ? Int((overlap * sourceRate).rounded()) : 0
    }
}
