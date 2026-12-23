import AVFAudio
import AppKit
import XCTest
import os
@testable import Mysli

struct TestError: LocalizedError {
    let errorDescription: String?
}

extension Log {
    static func meeting(into lines: OSAllocatedUnfairLock<[LogLine]>) -> Log {
        Log(category: "meeting", output: LogOutput(unified: { line in lines.withLock { $0.append(line) } }))
    }
}

/// Equal samples in a row in a track file.
struct SampleRun: Equatable, CustomStringConvertible {
    let value: Int16
    let count: Int
    init(_ value: Int16, _ count: Int) { self.value = value; self.count = count }
    var description: String { "\(value) × \(count)" }
}

extension XCTestCase {
    /// A recording without a capture: the test calls its sample callback. An interruption fails the test.
    @MainActor
    func makeRecording(into meeting: MeetingFolder, clock: RecordingClock, log: Log = .meeting,
                       hostNow: @escaping () -> HostTime = HostTime.now) throws -> ScreenCaptureRecording {
        try ScreenCaptureRecording(meeting: meeting, clock: clock, log: log, hostNow: hostNow) { reason in
            XCTFail("Synthetic audio interrupted the recording: \(reason)")
        }
    }

    func runLengths(in url: URL) throws -> [SampleRun] {
        try samples(in: url).reduce(into: []) { runs, sample in
            if let last = runs.last, last.value == sample {
                runs[runs.count - 1] = SampleRun(sample, last.count + 1)
            } else {
                runs.append(SampleRun(sample, 1))
            }
        }
    }

    /// Reads in a loop: one `read(into:)` of a 48 320-frame file returned only 47 104 frames.
    func samples(in url: URL) throws -> [Int16] {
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
}

let defaultNotes = "## Summary\nShip Friday."

extension MeetingTypedNotesSession {
    /// Gives the first row `text`, as typing into a new editor does.
    func setFirstRow(_ text: String) {
        updateEntry(id: entries[0].id, text: text)
    }

    var firstRowText: String? { entries.first?.text }
}

/// A plain window that holds `view` and is never on screen. A notes view needs a window for
/// its first responder and its alerts.
@MainActor
func notesTestWindow(_ view: NSView, size: NSSize = NSSize(width: 600, height: 500)) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    return window
}

/// The text of each row that notes.md holds.
func savedNoteTexts(in meeting: MeetingFolder) throws -> [String] {
    MeetingNoteDocument.parse(try meeting.read(.notes)).map(\.text)
}

extension Result where Success == CommandResult, Failure == any Error {
    static func reply(_ stdout: String) -> Self {
        .success(CommandResult(termination: .exited(0), stdout: stdout, stderr: ""))
    }
}

extension SummaryTool {
    /// The engines with the default model of each provider.
    var defaultEngines: [SummaryEngine] { engines(model: LLMModel.summaryDefault, ollama: .noModel) }
}

extension OllamaChoice {
    static let noModel = OllamaChoice(port: defaultPort, model: nil)
}

extension [SummaryEngine] {
    /// The engines of Automatic, the tool of most meeting tests.
    static var automatic: [SummaryEngine] { SummaryTool.automatic.defaultEngines }
}

extension MeetingListing {
    /// Lists on the main actor and delivers before the request returns, so a test reads the menu at once.
    static func atOnce(knownWords: @escaping () -> KnownWordsList = { .empty }) -> MeetingListingRunner {
        { root, deliver in deliver(MeetingListing(in: root, knownWords: knownWords())) }
    }
}

extension WordReview {
    /// Reads the meetings folder on the main actor and delivers before the request returns, so a test
    /// reads the window at once.
    static let atOnce: WordReviewScanRunner = { root, knownWords, meeting, deliver in
        deliver(WordReview.scan(in: root, knownWords: knownWords, checking: meeting))
    }
}

/// The processor of the meeting tests: fake engines, a fake CLI runner that finds every CLI unless
/// `isExecutable` says otherwise, no API key, and a fixed clock. By default it
/// has no ordinary-words check.
@MainActor
func makeMeetingProcessor(transcribers: [Transcribing] = [FakeTranscriber()],
                          roomLabeller: RoomLabelling = FakeRoomLabeller(),
                          runner: CommandRunning = FakeCommandRunner(),
                          isExecutable: @escaping (String) -> Bool = { _ in true },
                          keys: APIKeyStoring = InMemoryAPIKeyStore(),
                          transport: HTTPTransport = FakeHTTPTransport(),
                          knownWords: @escaping () throws -> KnownWordsList = { .empty },
                          knowledgeBases: @escaping @MainActor () -> [KnowledgeBaseProfile] = { [] },
                          knowledgeBaseContextProvider: KnowledgeBaseContextProvider = KnowledgeBaseContextProvider(),
                          isOrdinary: @escaping @MainActor (String) -> Bool? = { _ in nil },
                          language: MeetingLanguage = .default)
    -> MeetingProcessor {
    MeetingProcessor(
        transcribers: transcribers,
        roomLabeller: roomLabeller,
        summarizer: Summarizer(runner: runner, keys: keys, transport: transport, shellPaths: .inert,
                               home: URL(fileURLWithPath: "/Users/test"), isExecutable: isExecutable,
                               waitToRetry: {}),
        knownWords: knownWords,
        knowledgeBases: knowledgeBases,
        knowledgeBaseContextProvider: knowledgeBaseContextProvider,
        isOrdinary: isOrdinary,
        language: { language },
        now: { localDate(2026, 10, 23, 15, 0) })
}

/// `transcribe` waits until its task is cancelled. With `downloadWaits`, `download` also waits, after `onStart`.
final class SuspendedTranscriber: FakeTranscriber {
    var downloadWaits = false

    override func download(for language: MeetingLanguage, onStart: @MainActor () -> Void) async throws {
        guard downloadWaits else { return try await super.download(for: language, onStart: onStart) }
        await onStart()
        try await Task.sleep(for: .seconds(60))
    }

    override func transcribe(_ audio: URL) async throws -> TrackTranscript {
        try await Task.sleep(for: .seconds(60))
        return TrackTranscript(segments: [], duration: 0)
    }
}

@MainActor
class MeetingProcessorTestCase: XCTestCase {
    var whisper: FakeTranscriber!
    var apple: FakeTranscriber!
    var labeller: FakeRoomLabeller!
    var runner: FakeCommandRunner!
    var progress: [MeetingProgress] = []
    /// Read by the processor at each use, so a test can change the list between two runs.
    var knownWords = KnownWordsList.empty

    override func setUp() {
        super.setUp()
        whisper = makeTranscriber(named: "Whisper")
        apple = makeTranscriber(named: "Apple")
        labeller = FakeRoomLabeller()
        runner = FakeCommandRunner()
        runner.results["agy"] = .reply(defaultNotes)
        progress = []
        knownWords = .empty
    }

    func makeTranscriber(named name: String) -> FakeTranscriber {
        let transcriber = FakeTranscriber(name: name)
        transcriber.byFileName["them.caf"] = .success(TrackTranscript(
            segments: [TranscriptSegment(start: 1, end: 3, text: "Let's ship on Friday")], duration: 60))
        transcriber.byFileName["me.caf"] = .success(TrackTranscript(
            segments: [TranscriptSegment(start: 4, end: 5, text: "Sounds good")], duration: 59))
        return transcriber
    }

    func makeProcessor(transcribers: [Transcribing]? = nil, runner: CommandRunning? = nil) -> MeetingProcessor {
        makeMeetingProcessor(
            transcribers: transcribers ?? [whisper, apple],
            roomLabeller: labeller,
            runner: runner ?? self.runner,
            knownWords: { [unowned self] in knownWords })
    }

    func makeMeeting() throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: try makeTemporaryDirectory(), startingAt: localDate(2026, 10, 23, 14, 2))
        for track in MeetingTrack.allCases {
            FileManager.default.createFile(atPath: meeting.audioURL(track).path, contents: Data())
        }
        return meeting
    }

    func process(_ meeting: MeetingFolder, with processor: MeetingProcessor? = nil) async -> MeetingOutcome {
        // Measured in this test host: an async test on the main actor that never suspends takes about
        // 0.1 s longer, and a busy, gone, or failed meeting returns before the processor suspends.
        await Task.yield()
        return await (processor ?? makeProcessor()).process(meeting, engines: .automatic) { [unowned self] in progress.append($0) }
    }

    func audioExists(_ meeting: MeetingFolder) -> Bool {
        FileManager.default.fileExists(atPath: meeting.audioURL(.system).path)
    }
}

/// Call from the class `setUp`. Measured in this test host: the first panel view and the first notes view of a process
/// take 30 to 50 ms more than the next ones, and the first test that needs them would get that time.
@MainActor
func loadMeetingPanelViews() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MysliTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let meeting = try MeetingFolder.create(in: folder, startingAt: localDate(2026, 10, 23, 14, 2))
    let session = try MeetingTypedNotesSession(meeting: meeting)
    _ = MeetingTypedNotesView(session: session, requestUpdate: {})
    let drawer = MeetingTranscriptDrawer(mouseLocation: { .zero }, reduceMotion: { true })
    _ = MeetingPanelView(pill: MeetingPillView(), body: MeetingPanelBody(drawer: drawer))
    XCTAssertTrue(session.close())
}

@MainActor
class MeetingNotesTestCase: XCTestCase {
    var root: URL!
    var screenRecording = true
    var microphone = MicrophoneAccess.granted
    var answerMicrophonePrompt: () async -> Bool = { false }
    var capture: FakeMeetingAudioCapture!
    var liveTranscriber: FakeLiveTranscriber!
    var transcriber: Transcribing!
    var roomLabeller: FakeRoomLabeller!
    var runner: FakeCommandRunner!
    /// Replaces `runner` in the next `makeController()` when set.
    var gate: CommandRunning?
    /// Read by the next `makeController()`. When false, the summarizer finds no CLI.
    var summaryToolInstalled = true
    /// Read by the next `makeController()`. When set, Teams names are on and come from this source.
    var speakerSource: RecordingSpeakerSource?
    /// Read by the next `makeController()`. When nil, the menu gets each listing before the request returns.
    var listMeetings: MeetingListingRunner?
    var clock = localDate(2026, 10, 23, 14, 2)
    var hostTime = HostTime(seconds: 1_000)
    var meterInterval: TimeInterval = 0.1
    /// Read by the menu at each opening and each tick.
    var upcoming: [CalendarOccurrence] = []
    /// Read by the menu at each opening.
    var screenShared = false
    private(set) var screenShareQuestions = 0
    private(set) var recordedOccurrences: [CalendarOccurrence] = []
    private(set) var viewedMeetings: [MeetingFolder] = []
    var notifier: FakeNotifier!
    var notifications: [String] { notifier.posted.map { "\($0.title): \($0.body)" } }
    /// Read by the processor and the controller at each use.
    var knownWords = KnownWordsList.empty
    var alerts: [String] = []
    var opened: [URL] = []
    var permissionWindows = 0
    var stateChanges = 0
    var controlsRequests: [MeetingControlsRequest] = []
    /// Never the real Trash. The default refuses, as macOS does on a volume without a Trash
    /// (Apple documentation of `trashItem(at:resultingItemURL:)`, not seen in a real run).
    var trashItem: MeetingTrash.Mover = { _ in throw CocoaError(.featureUnsupported) }
    /// The one of the jobs, not of the recorder.
    let jobSleepPreventer = FakeSleepPreventer()
    var recorder: MeetingRecorder!
    var sut: MeetingNotesController!
    var menu: NSMenu!

    override func setUpWithError() throws {
        root = try makeTemporaryDirectory().appendingPathComponent("Meetings", isDirectory: true)
        capture = FakeMeetingAudioCapture()
        liveTranscriber = FakeLiveTranscriber()
        let fakeTranscriber = FakeTranscriber()
        fakeTranscriber.byFileName["them.caf"] = .success(TrackTranscript(
            segments: [TranscriptSegment(start: 1, end: 3, text: "Let's ship on Friday")], duration: 60))
        transcriber = fakeTranscriber
        roomLabeller = FakeRoomLabeller()
        runner = FakeCommandRunner()
        runner.results["agy"] = .reply(defaultNotes)
        notifier = FakeNotifier()
        sut = makeController()
    }

    /// Runs the main run loop until the cancelled jobs end. An async tearDown that awaits
    /// `waitUntilIdle()` costs this test host about 0.1 s per test, also when nothing runs.
    override func tearDown() {
        sut.shutDown()
        var idle = false
        Task { [sut] in
            await sut?.waitUntilIdle()
            idle = true
        }
        let deadline = Date().addingTimeInterval(5)
        while !idle, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        XCTAssertTrue(idle, "The jobs did not end within 5 s of shutDown().")
    }

    func makeController() -> MeetingNotesController {
        let permissions = PermissionsManager(
            accessibilityTrust: { .wholeMac },
            hasScreenCaptureAccess: { [unowned self] in screenRecording },
            microphoneAccess: { [unowned self] in microphone },
            requestMicrophoneAccess: { [unowned self] in await answerMicrophonePrompt() })
        recorder = MeetingRecorder(
            permissions: permissions,
            root: { [unowned self] in root },
            capture: capture,
            liveTranscriber: liveTranscriber,
            teamsSpeakerNamesEnabled: { [speakerSource] in speakerSource != nil },
            teamsSpeakerObserver: speakerSource ?? RecordingSpeakerSource(),
            notifier: notifier,
            sleepPreventer: FakeSleepPreventer(),
            alertStartFailure: { [unowned self] reason, offersPermissions in
                alerts.append(reason)
                return offersPermissions ? .openPermissions : .dismiss
            },
            now: { [unowned self] in clock },
            hostNow: { [unowned self] in hostTime },
            closeSavedNoticeLater: { _ in })
        recorder.onShowPermissions = { [unowned self] in permissionWindows += 1 }
        recorder.onControlsRequest = { [unowned self] in controlsRequests.append($0) }
        let controller = MeetingNotesController(
            recorder: recorder,
            root: { [unowned self] in root },
            processor: makeMeetingProcessor(
                transcribers: [transcriber],
                roomLabeller: roomLabeller,
                runner: gate ?? runner,
                isExecutable: { [summaryToolInstalled] _ in summaryToolInstalled },
                knownWords: { [unowned self] in knownWords }),
            wordsToCheck: { [unowned self] in WordReview.openQuestionCount(of: $0, knownWords: knownWords) },
            listMeetings: listMeetings ?? MeetingListing.atOnce(knownWords: { [unowned self] in knownWords }),
            summaryEngines: { .automatic },
            isScreenShared: { [unowned self] in
                screenShareQuestions += 1
                return screenShared
            },
            upcomingOccurrences: { [unowned self] in upcoming },
            notifier: notifier,
            sleepPreventer: jobSleepPreventer,
            openURL: { [unowned self] in opened.append($0) },
            trashItem: { [unowned self] in try trashItem($0) },
            meterInterval: meterInterval,
            now: { [unowned self] in clock },
            calendar: .current,
            locale: Locale(identifier: "en_GB"))
        controller.onRecordOccurrence = { [unowned self] in recordedOccurrences.append($0) }
        controller.onViewMeeting = { [unowned self] in viewedMeetings.append($0) }
        controller.onStateChange = { [unowned self] in stateChanges += 1 }
        menu = NSMenu()
        controller.buildMenuSection(into: menu)
        return controller
    }

    var visibleTitles: [String] {
        menu.items.filter { !$0.isHidden && $0.view == nil }.map(wholeTitle)
    }

    /// Also looks in the submenus.
    func item(titled title: String) -> NSMenuItem? {
        (menu.items + menu.items.flatMap { $0.submenu?.items ?? [] }).first { wholeTitle(of: $0) == title }
    }

    /// A row that names a meeting can cut its title, by a width that depends on the font. `StatusMenuRowsTests`
    /// has the rule for that.
    private func wholeTitle(of item: NSMenuItem) -> String {
        item.toolTip == nil ? item.title : item.accessibilityLabel() ?? item.title
    }

    @discardableResult
    func leftoverMeeting(at date: Date, failure: String? = nil, transcript: Bool = false) throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: root, startingAt: date)
        FileManager.default.createFile(atPath: meeting.audioURL(.system).path, contents: Data())
        if transcript { try meeting.write("**[00:00:01] Them:** Hello", to: .transcript) }
        if let failure { try meeting.write(failure, to: .failure) }
        return meeting
    }
}
