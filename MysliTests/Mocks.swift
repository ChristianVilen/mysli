import XCTest
import os
@testable import Mysli

class MockFileManager: FileManaging {
    var homeDirectoryForCurrentUser: URL = URL(fileURLWithPath: "/tmp/mysli-test")
    var createdDirectories: [URL] = []
    var writtenFiles: [(data: Data, url: URL)] = []
    var trashedItems: [URL] = []
    var trashError: Error?
    var writeError: Error?
    /// The next new-file writes find their name taken, as when another
    /// capture in the same second wrote that name first.
    var newFileWritesThatFindAFile = 0

    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]?) throws {
        createdDirectories.append(url)
    }

    func writeImageData(_ data: Data, to url: URL) throws {
        if let writeError { throw writeError }
        writtenFiles.append((data, url))
    }

    func createImageFile(_ data: Data, at url: URL) throws {
        if newFileWritesThatFindAFile > 0 || fileExists(at: url) {
            newFileWritesThatFindAFile = max(newFileWritesThatFindAFile - 1, 0)
            throw CocoaError(.fileWriteFileExists)
        }
        try writeImageData(data, to: url)
    }

    func moveToTrash(_ url: URL) throws {
        if let trashError { throw trashError }
        trashedItems.append(url)
    }

    private func fileExists(at url: URL) -> Bool {
        writtenFiles.contains { $0.url == url } && !trashedItems.contains(url)
    }
}

class MockClipboard: ClipboardManaging {
    /// Grows with each write, like the real pasteboard. A test raises it, and
    /// sets `pngData`, to act as another app that copies something.
    var changeCount = 0
    var pngData: Data?
    var copiedCount = 0
    var clearedCount = 0
    var lastTiffData: Data?
    var lastPngData: Data?

    func copyImage(tiffData: Data?, pngData: Data) -> Int {
        changeCount += 1
        copiedCount += 1
        lastTiffData = tiffData
        lastPngData = pngData
        self.pngData = pngData
        return changeCount
    }

    func clearClipboard() {
        changeCount += 1
        clearedCount += 1
        pngData = nil
    }
}

class MockScreenCapture: ScreenCapturing {
    var imageToReturn: CGImage?
    var windowImageToReturn: CGImage?

    func captureScreenImages(rects: [CGRect], excludingWindowIDs: Set<CGWindowID>) async -> [CapturedImage?] {
        rects.map { _ in imageToReturn.map { CapturedImage(cgImage: $0) } }
    }

    func captureWindowImage(windowID: CGWindowID) async -> CapturedImage? {
        (windowImageToReturn ?? imageToReturn).map { CapturedImage(cgImage: $0) }
    }

    /// Creates a 1x1 red CGImage for testing
    static func make1x1Image() -> CGImage {
        makeImage(width: 1, height: 1)
    }

    /// Creates a solid-color CGImage of the given pixel size (red by default)
    static func makeImage(width: Int, height: Int, red: CGFloat = 1, green: CGFloat = 0, blue: CGFloat = 0) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// Creates a 4-quadrant CGImage (bottom-left blue, bottom-right yellow,
    /// top-left red, top-right green in CGContext bottom-left coordinates).
    static func makeQuadrantImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let halfW = width / 2
        let halfH = height / 2
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: halfW, height: halfH))
        context.setFillColor(red: 1, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: halfW, y: 0, width: width - halfW, height: halfH))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: halfH, width: halfW, height: height - halfH))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: halfW, y: halfH, width: width - halfW, height: height - halfH))
        return context.makeImage()!
    }
}

class MockWindowListProvider: WindowListProvider {
    var windows: [WindowInfo] = []
    private(set) var callCount = 0

    func windowsOnScreen() -> [WindowInfo] {
        callCount += 1
        return windows
    }
}

extension OrdinaryWindowActivation {
    /// Never changes the test host's activation policy or brings it to the front.
    static func fake(setPolicy: @escaping (NSApplication.ActivationPolicy) -> Void = { _ in },
                     activateApp: @escaping () -> Void = {}) -> OrdinaryWindowActivation {
        OrdinaryWindowActivation(setPolicy: setPolicy, activateApp: activateApp, nextTurn: { $0() })
    }
}

@MainActor
class MockWindowControlling: WindowControlling {
    var focusedWindowToReturn: FocusedWindow?
    /// What `setFrame` returns on every call — set to `nil` to simulate a
    /// failed move (e.g. the AX re-read failing).
    var achievedFrameToReturn: CGRect?
    /// Optional per-handle live frames for `frame(of:)`; when a handle is
    /// present here, `setFrame` also updates it to the achieved frame.
    var framesByHandle: [WindowHandle: CGRect] = [:]
    var onSetFrame: (() -> Void)?
    private(set) var setFrameCalls: [(frame: CGRect, handle: WindowHandle, currentFrame: CGRect)] = []

    func focusedWindow() -> FocusedWindow? {
        focusedWindowToReturn
    }

    func frame(of handle: WindowHandle) -> CGRect? {
        if let stored = framesByHandle[handle] { return stored }
        if let focused = focusedWindowToReturn, focused.handle == handle { return focused.frame }
        return nil
    }

    @discardableResult
    func setFrame(_ frame: CGRect, of handle: WindowHandle, from currentFrame: CGRect) -> CGRect? {
        setFrameCalls.append((frame, handle, currentFrame))
        onSetFrame?()
        if let achieved = achievedFrameToReturn {
            if framesByHandle[handle] != nil {
                framesByHandle[handle] = achieved
            }
            return achieved
        }
        return nil
    }
}

@MainActor
final class FakeWindowFrameObserver: WindowFrameObserving {
    private(set) var handlers: [WindowHandle: (onFrameChanged: @MainActor () -> Void, onDestroyed: @MainActor () -> Void)] = [:]

    func observe(
        _ handle: WindowHandle,
        onFrameChanged: @escaping @MainActor () -> Void,
        onDestroyed: @escaping @MainActor () -> Void
    ) {
        handlers[handle] = (onFrameChanged, onDestroyed)
    }

    func stopObserving(_ handle: WindowHandle) {
        handlers.removeValue(forKey: handle)
    }

    func stopAll() {
        handlers.removeAll()
    }

    func fireFrameChanged(for handle: WindowHandle) {
        handlers[handle]?.onFrameChanged()
    }

    func fireDestroyed(for handle: WindowHandle) {
        handlers[handle]?.onDestroyed()
    }
}

class MockStageManagerDetecting: StageManagerDetecting {
    var isStageManagerEnabled: Bool = false
}

/// Fake of `IOKitSleepPreventer` (`SleepPreventing`).
/// Contract checked against real `IOKitSleepPreventer` in `SleepPreventingContractTests` (real run).
class FakeSleepPreventer: SleepPreventing {
    private(set) var beginCount = 0
    private(set) var endCount = 0
    private(set) var lastReason: String?
    private(set) var lastKeepDisplayAwake: Bool?
    private(set) var isPreventing = false
    /// One-shot failure switch for exercising assertion-creation failure.
    var failNextBegin = false

    func begin(reason: String, keepDisplayAwake: Bool) -> Bool {
        guard !isPreventing else { return true }
        if failNextBegin {
            failNextBegin = false
            return false
        }
        isPreventing = true
        beginCount += 1
        lastReason = reason
        lastKeepDisplayAwake = keepDisplayAwake
        return true
    }

    func end() {
        guard isPreventing else { return }
        isPreventing = false
        endCount += 1
    }
}

class FakeImageStore: ImageStoring {
    private(set) var storedImages: [CGImage] = []
    private(set) var storedPointScales: [CGFloat] = []
    private(set) var combinedCalls: [(top: NSImage, bottom: NSImage)] = []
    private(set) var annotatedCalls: [(image: NSImage, url: URL)] = []
    private(set) var deletedURLs: [URL] = []
    var combinedResultToReturn: CaptureResult?
    var annotatedSaveError: Error?
    var deleteError: Error?

    func store(cgImage: CGImage) -> CaptureResult {
        store(cgImage: cgImage, pointScale: 1)
    }

    func store(cgImage: CGImage, pointScale: CGFloat) -> CaptureResult {
        storedImages.append(cgImage)
        storedPointScales.append(pointScale)
        let scale = pointScale > 0 ? pointScale : 1
        let image = NSImage(cgImage: cgImage,
                            size: NSSize(width: CGFloat(cgImage.width) / scale,
                                         height: CGFloat(cgImage.height) / scale))
        return CaptureResult(image: image, fileURL: URL(fileURLWithPath: "/tmp/mysli-test/stored-\(storedImages.count).png"))
    }

    func storeCombined(top: NSImage, bottom: NSImage) -> CaptureResult? {
        combinedCalls.append((top, bottom))
        return combinedResultToReturn
    }

    func saveAnnotated(image: NSImage, to url: URL) throws {
        annotatedCalls.append((image, url))
        if let annotatedSaveError { throw annotatedSaveError }
    }

    func delete(at url: URL) throws {
        if let deleteError { throw deleteError }
        deletedURLs.append(url)
    }
}

class FakeLoginItem: LoginItemManaging {
    var isEnabled = false
    var errorToThrow: Error?
    private(set) var setCalls: [Bool] = []

    func setEnabled(_ enabled: Bool) throws {
        if let errorToThrow { throw errorToThrow }
        setCalls.append(enabled)
        isEnabled = enabled
    }
}

struct FakeScreens: Screens {
    var all: [ScreenGeometry] = []
    var mainIndex: Int?
}

class FakePasteboard: PasteboardReading, PasteboardWriting {
    var changeCount = 0
    /// Scripted result for the next `readCurrentItem` call.
    var currentItem: ClipboardItem?
    var hasOptOutMarker = false
    private(set) var readCount = 0
    private(set) var lastNow: Date?
    private(set) var writes: [(item: ClipboardItem, withFormatting: Bool)] = []
    /// Fires synchronously from `write`, before it returns — lets a test
    /// observe exactly when a write happened relative to other calls.
    var onWrite: (() -> Void)?
    /// Fires inside `readCurrentItem`, after the marker check and before the
    /// content is read: where another app's write can slip in.
    var duringRead: (() -> Void)?

    func readCurrentItem(now: Date) -> ClipboardItem? {
        readCount += 1
        lastNow = now
        guard !hasOptOutMarker else { return nil }
        duringRead?()
        return currentItem
    }

    func write(_ item: ClipboardItem, withFormatting: Bool) -> Int {
        writes.append((item, withFormatting))
        // Mimics the real pasteboard: a write becomes what's "currently"
        // there and bumps changeCount, so a subsequent poll reads it back
        // as new content.
        currentItem = item
        changeCount += 1
        // Captured immediately, before onWrite fires — mirrors
        // SystemPasteboard, where clearContents() hands back the change
        // count before any later step (or, here, a test's onWrite hook
        // simulating a racing third-party copy) can bump it further.
        let newChangeCount = changeCount
        onWrite?()
        return newChangeCount
    }
}

/// Holds each thumbnail decode until the test finishes it.
@MainActor
final class HeldThumbnailDecodes {
    private var jobs: [(decode: @Sendable () -> CGImage?, finish: @MainActor (CGImage?) -> Void)] = []

    var startedCount: Int { jobs.count }

    func run(_ decode: @escaping @Sendable () -> CGImage?, _ finish: @escaping @MainActor (CGImage?) -> Void) {
        jobs.append((decode, finish))
    }

    func finish(_ index: Int) {
        jobs[index].finish(jobs[index].decode())
    }
}

extension ClipboardItem {
    /// A small screenshot. Each width gives different bytes, so a different content hash.
    static func testImage(width: Int) -> ClipboardItem {
        let context = CGContext(data: nil, width: width, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        return .image(png: png, pixelSize: CGSize(width: width, height: 4), copiedAt: Date(timeIntervalSince1970: 0))
    }
}

class FakeKeystrokeSender: KeystrokeSending {
    private(set) var sendCount = 0
    var failure: Error?

    func sendPasteKeystroke() throws {
        if let failure { throw failure }
        sendCount += 1
    }
}

class FakeNotifier: Notifying {
    struct Posted {
        let title: String
        let body: String
        let click: NotificationClick?
    }

    private(set) var permissionRequests = 0
    private(set) var posted: [Posted] = []

    func requestPermission() {
        permissionRequests += 1
    }

    func post(title: String, body: String, onClick click: NotificationClick?) {
        posted.append(Posted(title: title, body: body, click: click))
    }
}

class FakeActiveRecording: ActiveRecording {
    var endInterruption: RecordingInterruption?
    var levels = RecordingAudioLevels.silent
    /// By default a microphone that always sends sound, so only a test about it sees the warning.
    var activity = MicrophoneActivity(lastBuffer: HostTime(seconds: .infinity), lastSound: HostTime(seconds: .infinity))
    private(set) var stopCount = 0
    private(set) var appliedClocks: [RecordingClock] = []
    private(set) var requestedMicrophones: [String?] = []
    /// Real feeds: a test offers audio to them, and `stop()` finishes them.
    let feeds = Dictionary(uniqueKeysWithValues: MeetingTrack.allCases.map { ($0, LiveAudioFeed()) })

    var writtenAudio: [MeetingTrack: AsyncStream<WrittenAudio>] { feeds.mapValues(\.audio) }

    @MainActor
    func audioLevels() -> RecordingAudioLevels { levels }

    @MainActor
    func microphoneActivity() -> MicrophoneActivity { activity }

    @MainActor
    func apply(_ clock: RecordingClock) {
        appliedClocks.append(clock)
    }

    @MainActor
    func useMicrophone(_ id: String?) {
        requestedMicrophones.append(id)
    }

    @MainActor
    func stop() {
        stopCount += 1
        for feed in feeds.values { feed.finish() }
    }
}

class FakeMeetingAudioCapture: MeetingAudioCapturing {
    var startError: Error?
    /// Throws `startError` only after the track files exist, as when the stream does not start.
    var startErrorAfterFiles = false
    /// Ends the capture with this reason before `start` returns.
    var endsWhileStarting: String?
    /// Awaited after the track files exist, so a test can hold the recorder in Starting.
    var holdAfterFiles: (@MainActor () async -> Void)?
    private(set) var recordings: [FakeActiveRecording] = []
    private(set) var clocks: [RecordingClock] = []
    private(set) var startMicrophones: [String?] = []
    private var interruptHandler: (@MainActor (RecordingInterruption) -> Void)?

    @MainActor
    func start(into meeting: MeetingFolder, clock: RecordingClock, microphoneID: String?,
               onInterrupted: @escaping @MainActor (RecordingInterruption) -> Void) async throws -> ActiveRecording {
        clocks.append(clock)
        startMicrophones.append(microphoneID)
        if let startError, !startErrorAfterFiles { throw startError }
        for track in MeetingTrack.allCases {
            FileManager.default.createFile(atPath: meeting.audioURL(track).path, contents: Data())
        }
        if let startError { throw startError }
        await holdAfterFiles?()
        interruptHandler = onInterrupted
        let recording = FakeActiveRecording()
        recordings.append(recording)
        if let reason = endsWhileStarting {
            let interruption = RecordingInterruption(reason: reason, safeCode: .audioClockOffset)
            recording.endInterruption = interruption
            onInterrupted(interruption)
        }
        return recording
    }

    @MainActor
    func interrupt(reason: String, safeCode: SafeProblemCode = .audioClockOffset) {
        interruptHandler?(RecordingInterruption(reason: reason, safeCode: safeCode))
    }
}

extension LiveResult {
    init(track: MeetingTrack, start: TimeInterval, end: TimeInterval, text: String, isFinal: Bool,
         finalizedThrough: TimeInterval) {
        self.init(track: track, start: start, end: end, phrases: [TranscriptSegment(start: start, end: end, text: text)],
                  isFinal: isFinal, finalizedThrough: finalizedThrough)
    }
}

extension TeamsSpeakerObservation {
    /// A scan that read 5 nodes; nil is a scan where no tile had a speaking border.
    init(began: HostTime, ended: HostTime, sequence: Int, sourceID: String?, speaker: TeamsSpeakerName?) {
        self.init(began: began, ended: ended, sequence: sequence, sourceID: sourceID,
                  result: speaker.map(TeamsScanResult.named) ?? .unnamed(.noHighlightedTile), nodes: 5)
    }
}

class FakeLiveTranscriber: LiveTranscribing {
    private(set) var starts: [(locale: String, audio: [MeetingTrack: AsyncStream<WrittenAudio>])] = []
    private var continuation: AsyncStream<LiveUpdate>.Continuation?
    private let terminated = OSAllocatedUnfairLock(initialState: 0)

    /// Update streams that ended because their reader went away.
    var terminations: Int { terminated.withLock { $0 } }

    func updates(locale: Locale, audio: [MeetingTrack: AsyncStream<WrittenAudio>]) -> AsyncStream<LiveUpdate> {
        starts.append((locale.identifier(.bcp47), audio))
        let (updates, continuation) = AsyncStream.makeStream(of: LiveUpdate.self)
        continuation.onTermination = { [terminated] _ in terminated.withLock { $0 += 1 } }
        self.continuation = continuation
        return updates
    }

    func send(_ update: LiveUpdate) {
        continuation?.yield(update)
    }
}

extension TranscriptionSession {
    func transcribe(_ audio: URL) async throws -> TrackTranscript {
        try await transcribe(audio, after: nil)
    }
}

class FakeTranscriber: Transcribing {
    let name: String
    var byFileName: [String: Result<TrackTranscript, Error>] = [:]
    var modelIsMissing = false
    /// False: `download` never calls `onStart`, as when another Mysli holds the download lock.
    var downloadStarts = true
    /// A `.download` failure is thrown after `onStart`.
    var failure: (stage: TranscriberFailure.Stage, error: Error)?
    private(set) var downloads: [String] = []
    private(set) var loads: [String] = []
    private(set) var transcribed: [String] = []
    /// The early transcript that each track came with, by file name.
    private(set) var earlyTranscripts: [String: EarlyTranscript] = [:]
    /// The language that `fixingLanguage` chooses, as Automatic does. Nil: the session keeps its
    /// language, as a session of a fixed language does.
    var automaticChoice: String?
    /// The file names of each `fixingLanguage` call.
    private(set) var languageChoices: [[String]] = []
    /// The language that `fixingLanguage` chose for each transcribed track, nil without a choice.
    private(set) var transcribedIn: [String?] = []

    init(name: String = "Fake") {
        self.name = name
    }

    func needsDownload(for language: MeetingLanguage) async throws -> Bool {
        if let failure, failure.stage == .unavailable { throw failure.error }
        return modelIsMissing
    }

    func download(for language: MeetingLanguage, onStart: @MainActor () -> Void) async throws {
        downloads.append(language.rawValue)
        if downloadStarts { await onStart() }
        if let failure, failure.stage == .download { throw failure.error }
        modelIsMissing = false
    }

    func load(for language: MeetingLanguage) async throws -> any TranscriptionSession {
        loads.append(language.rawValue)
        if let failure, failure.stage == .load { throw failure.error }
        return Session(transcriber: self)
    }

    func transcribe(_ audio: URL) async throws -> TrackTranscript {
        transcribed.append(audio.lastPathComponent)
        return try byFileName[audio.lastPathComponent, default: .success(TrackTranscript(segments: [], duration: 0))].get()
    }

    private struct Session: TranscriptionSession {
        let transcriber: FakeTranscriber
        var chosen: String?

        func fixingLanguage(from tracks: [URL]) async throws -> (session: any TranscriptionSession, automatic: String?) {
            transcriber.languageChoices.append(tracks.map(\.lastPathComponent))
            guard let choice = transcriber.automaticChoice else { return (self, nil) }
            return (Session(transcriber: transcriber, chosen: choice), choice)
        }

        func transcribe(_ audio: URL, after early: EarlyTranscript?) async throws -> TrackTranscript {
            if let early { transcriber.earlyTranscripts[audio.lastPathComponent] = early }
            transcriber.transcribedIn.append(chosen)
            return try await transcriber.transcribe(audio)
        }
    }
}

class FakeRoomLabeller: RoomLabelling {
    var result: RoomLabels = .notDiarized
    var modelIsMissing = false
    var downloadError: Error?
    /// `label` cancels the calling task before it returns, as a quit during labelling does.
    var cancelsItsTask = false
    var onDownloadEnd: (() -> Void)?
    var onLabel: (() -> Void)?
    private let callsLock = OSAllocatedUnfairLock(initialState: [String]())
    var calls: [String] { callsLock.withLock { $0 } }

    var needsDownload: Bool { modelIsMissing }

    func download(onStart: @MainActor () -> Void) async throws {
        callsLock.withLock { $0.append("download") }
        await onStart()
        defer { onDownloadEnd?() }
        if let downloadError { throw downloadError }
        modelIsMissing = false
    }

    func label(_ microphone: URL) async -> RoomLabels {
        onLabel?()
        callsLock.withLock { $0.append("label \(microphone.lastPathComponent)") }
        if cancelsItsTask { withUnsafeCurrentTask { $0?.cancel() } }
        return result
    }
}

class FakeCommandRunner: CommandRunning {
    var results: [String: Result<CommandResult, Error>] = [:]
    private(set) var calls: [(executable: URL, arguments: [String], input: String?, searchPath: [String], timeout: Duration)] = []

    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult {
        calls.append((executable, arguments, input, searchPath, timeout))
        return try results[executable.lastPathComponent,
                           default: .success(CommandResult(termination: .exited(127), stdout: "", stderr: "not faked"))].get()
    }
}

extension XCTestCase {
    func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MysliTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

@MainActor
func waitUntil(_ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline {
        await Task.yield()
    }
}

func localDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    Calendar.current.date(from: DateComponents(year: year, month: month, day: day,
                                               hour: hour, minute: minute, second: second))!
}
