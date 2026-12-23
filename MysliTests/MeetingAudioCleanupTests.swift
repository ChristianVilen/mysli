import AppKit
import XCTest
@testable import Mysli

@MainActor
final class MeetingAudioCleanupTests: MeetingNotesTestCase {
    /// The names in the fake Trash.
    private var trashed: [String] = []
    private var beforeMove: (URL) throws -> Void = { _ in }

    override func setUpWithError() throws {
        try super.setUpWithError()
        let trash = try makeTemporaryDirectory()
        // A rename into another folder, as `trashItem` does on one volume. Not seen in a real run.
        trashItem = { [unowned self] in
            try beforeMove($0)
            try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent(UUID().uuidString))
            trashed.append($0.lastPathComponent)
        }
    }

    private nonisolated static let speech = "**[00:00:01] Them:** Hello"

    private func meeting(hour: Int = 9, transcript: String? = MeetingAudioCleanupTests.speech,
                         summary: String? = "# Sync\nDone.") throws -> MeetingFolder {
        let meeting = try MeetingFolder.create(in: root, startingAt: localDate(2026, 10, 22, hour, 0))
        try writeAudio(in: meeting)
        if let transcript { try meeting.write(transcript, to: .transcript) }
        if let summary { try meeting.write(summary, to: .summary) }
        return meeting
    }

    private func writeAudio(in meeting: MeetingFolder) throws {
        for track in MeetingTrack.allCases { try Data(count: 10_000).write(to: meeting.audioURL(track)) }
    }

    /// What Mysli writes for a meeting without speech.
    private var silentTranscript: String {
        Transcript.markdown([], title: "Sync", duration: 60, by: "Whisper", after: [], rooms: .notDiarized, teams: .empty)
    }

    /// The cleanable meetings that the files alone give, before the controller leaves any out.
    private func filesOnlyUsage() throws -> MeetingAudioUsage {
        try XCTUnwrap(MeetingAudioUsage.count(in: root))
    }

    private func usage() async throws -> MeetingAudioUsage {
        let usage = await sut.audioUsage()
        return try XCTUnwrap(usage)
    }

    private func files(in folder: URL) throws -> Set<String> {
        Set(try FileManager.default.subpathsOfDirectory(atPath: folder.path))
    }

    private func sizeOnDisk(_ meeting: MeetingFolder) throws -> Int64 {
        try MeetingTrack.allCases.reduce(0) {
            let values = try meeting.audioURL($1).resourceValues(forKeys: [.totalFileAllocatedSizeKey])
            return $0 + Int64(try XCTUnwrap(values.totalFileAllocatedSize))
        }
    }

    // MARK: The count

    func testTheCountGivesTheSpaceOfAllAudioAndWritesNothing() async throws {
        let done = try meeting(hour: 9)
        let waiting = try meeting(hour: 10, summary: nil)
        try Data(count: 50_000).write(to: done.url.appendingPathComponent("audio/other.wav"))
        let before = try files(in: root)

        let usage = try await usage()

        XCTAssertEqual(usage.cleanable, [.init(folder: done, bytes: try sizeOnDisk(done))])
        XCTAssertEqual(usage.totalBytes, try sizeOnDisk(done) + sizeOnDisk(waiting))
        XCTAssertGreaterThan(usage.totalBytes, 0)
        XCTAssertEqual(try files(in: root), before)
    }

    func testOnlyADoneMeetingCanGiveUpItsAudio() throws {
        let done = try meeting(hour: 9)
        _ = try meeting(hour: 10, transcript: nil, summary: nil)
        _ = try meeting(hour: 11, summary: nil)
        let failed = try meeting(hour: 12, summary: nil)
        try failed.write("No network", to: .failure)

        XCTAssertEqual(try filesOnlyUsage().cleanable.map(\.folder), [done])
    }

    func testOnlyATranscriptWithSpeechGivesUpTheAudio() throws {
        let silent = silentTranscript
        let paragraphs = silent.trimmingCharacters(in: .newlines).components(separatedBy: "\n\n")
        let noSpeech = try XCTUnwrap(paragraphs.last)
        let legend = paragraphs[paragraphs.count - 2]
        let withSpeech = silent.replacingOccurrences(of: noSpeech, with: Self.speech)
        let meeting = try meeting()

        for (name, transcript, givesUp) in [
            ("speech", withSpeech, true),
            ("speech, CRLF", withSpeech.replacingOccurrences(of: "\n", with: "\r\n"), true),
            ("no speech", silent, false),
            ("no speech, CRLF", silent.replacingOccurrences(of: "\n", with: "\r\n"), false),
            ("no speech, changed legend", silent.replacingOccurrences(of: legend, with: "My own words."), false),
            ("only the header", silent.replacingOccurrences(of: noSpeech, with: ""), false),
            ("blank speech", "**[00:00:01] Them:**  \t\n", false),
            ("unknown format", "Them: Hello", false),
            ("empty", "", false)
        ] {
            try meeting.write(transcript, to: .transcript)
            XCTAssertEqual(MeetingAudioCleanup.canGiveUpAudio(meeting), givesUp, name)
        }
        try Data([0xff, 0xfe, 0xff]).write(to: meeting.url(for: .transcript))
        XCTAssertFalse(MeetingAudioCleanup.canGiveUpAudio(meeting), "not UTF-8")
        try FileManager.default.removeItem(at: meeting.url(for: .transcript))
        XCTAssertFalse(MeetingAudioCleanup.canGiveUpAudio(meeting), "no transcript")
    }

    func testATrackThatIsOnlyInTheCloudIsNotCountedAndDoesNotMove() async throws {
        let meeting = try meeting()
        let cloudOnly = meeting.audioURL(.system)
        // A file with only a hole has a size and no blocks, as a file has after macOS removed its download.
        // The state of a real iCloud file was not seen.
        XCTAssertEqual(truncate(cloudOnly.path, 0), 0)
        XCTAssertEqual(truncate(cloudOnly.path, 1_000_000), 0)
        var info = stat()
        XCTAssertEqual(stat(cloudOnly.path, &info), 0)
        XCTAssertEqual(info.st_blocks, 0)

        let usage = try await usage()
        let result = await sut.cleanUpAudio(usage)

        let local = usage.totalBytes
        XCTAssertGreaterThan(local, 0)
        XCTAssertLessThan(local, 1_000_000)
        XCTAssertEqual(result, .init(moved: 1, movedBytes: local))
        XCTAssertEqual(trashed, ["\(meeting.name) me.caf"])
    }

    func testACancelledCountStops() async throws {
        _ = try meeting()
        let root = try XCTUnwrap(root)

        let count = Task { MeetingAudioUsage.count(in: root) }
        count.cancel()

        let usage = await count.value
        XCTAssertNil(usage)
    }

    func testTheCountIgnoresLinks() throws {
        let elsewhere = try makeTemporaryDirectory()
        let fileManager = FileManager.default
        let outside = try MeetingFolder.create(in: elsewhere, startingAt: clock)
        try writeAudio(in: outside)
        let linkedAudio = try meeting(hour: 9)
        let audio = linkedAudio.audioURL(.system).deletingLastPathComponent()
        try fileManager.moveItem(at: audio, to: elsewhere.appendingPathComponent("audio"))
        try fileManager.createSymbolicLink(at: audio, withDestinationURL: elsewhere.appendingPathComponent("audio"))
        let linkedTracks = try meeting(hour: 10)
        for track in MeetingTrack.allCases {
            try fileManager.removeItem(at: linkedTracks.audioURL(track))
            try fileManager.createSymbolicLink(at: linkedTracks.audioURL(track), withDestinationURL: outside.audioURL(track))
        }
        try outside.write(Self.speech, to: .transcript)
        try outside.write("Done.", to: .summary)
        try fileManager.createSymbolicLink(at: root.appendingPathComponent("Linked"), withDestinationURL: outside.url)

        let usage = try filesOnlyUsage()

        XCTAssertEqual(usage.totalBytes, 0)
        XCTAssertEqual(usage.cleanable, [])
    }

    func testAMeetingsFolderThatCannotBeReadHasNoCount() async throws {
        try Data().write(to: root)

        let usage = await sut.audioUsage()

        XCTAssertNil(usage)
    }

    // MARK: The move

    func testOnlyTheTwoTracksMoveAndTheMeetingStaysDone() async throws {
        let meeting = try meeting()
        try meeting.write("- Note", to: .notes)
        try meeting.write("Heard", to: .heardTranscript)
        try meeting.saveDisplayTitle("Sync")
        try Data(count: 10).write(to: meeting.url.appendingPathComponent("audio/other.wav"))
        let before = try files(in: meeting.url)
        let usage = try await usage()

        let result = await sut.cleanUpAudio(usage)

        XCTAssertEqual(result, .init(moved: 1, movedBytes: usage.cleanableBytes))
        XCTAssertEqual(trashed, ["\(meeting.name) me.caf", "\(meeting.name) them.caf"])
        XCTAssertEqual(try files(in: meeting.url), before.subtracting(["audio/me.caf", "audio/them.caf"]).union([".lock"]))
        XCTAssertEqual(meeting.stage(), .done)
        XCTAssertNoThrow(try meeting.lock().release())
    }

    func testAMeetingThatRecordsOrIsPausedKeepsItsAudio() async throws {
        await recorder.toggleRecording()
        let meeting = try XCTUnwrap(recorder.activeMeeting)
        try writeAudio(in: meeting)
        try meeting.write(Self.speech, to: .transcript)
        try meeting.write("Done.", to: .summary)
        XCTAssertEqual(try filesOnlyUsage().cleanable.map(\.folder), [meeting], "the files alone do not tell")

        for phase in [RecorderPhase.recording, .paused] {
            XCTAssertEqual(recorder.phase, phase)
            let usage = try await usage()
            XCTAssertEqual(usage.cleanable, [])
            let result = await sut.cleanUpAudio(try filesOnlyUsage())
            XCTAssertEqual(result, .init(skipped: 1))
            hostTime = HostTime(seconds: 1_010)
            recorder.pause()
        }
        XCTAssertEqual(trashed, [])
    }

    func testAMeetingWithAJobKeepsItsAudio() async throws {
        transcriber = SuspendedTranscriber()
        sut = makeController()
        let running = try meeting(hour: 9, transcript: nil, summary: nil)
        let waiting = try meeting(hour: 10, transcript: nil, summary: nil)
        sut.resumeUnfinished()
        await waitUntil { sut.jobStatus(for: running) == .running("Transcribing") }
        XCTAssertEqual(sut.jobStatus(for: waiting), .waiting)
        for meeting in [running, waiting] {
            try meeting.write(Self.speech, to: .transcript)
            try meeting.write("Done.", to: .summary)
        }
        XCTAssertEqual(try filesOnlyUsage().cleanable.count, 2, "the files alone do not tell")

        let usage = try await usage()
        let result = await sut.cleanUpAudio(try filesOnlyUsage())

        XCTAssertEqual(usage.cleanable, [])
        XCTAssertEqual(result, .init(skipped: 2))
        XCTAssertEqual(trashed, [])
    }

    func testAJobThatStartsDuringTheCleanupKeepsTheAudio() async throws {
        // This transcriber never answers, so the job of `running` never ends. The new job then only waits, and
        // does not hold the folder lock.
        transcriber = SuspendedTranscriber()
        sut = makeController()
        let running = try meeting(hour: 8, transcript: nil, summary: nil)
        sut.resumeUnfinished()
        await waitUntil { sut.jobStatus(for: running) == .running("Transcribing") }
        let first = try meeting(hour: 9)
        let second = try meeting(hour: 10)
        let usage = try await usage()
        beforeMove = { [unowned self] _ in sut.updateSummary(second) }

        let result = await sut.cleanUpAudio(usage)

        XCTAssertEqual(sut.jobStatus(for: second), .waiting)
        XCTAssertEqual(result?.moved, 1)
        XCTAssertEqual(result?.skipped, 1)
        XCTAssertEqual(trashed, ["\(first.name) me.caf", "\(first.name) them.caf"])
    }

    func testALockedMeetingKeepsItsAudio() async throws {
        let meeting = try meeting()
        let usage = try await usage()

        let lock = try meeting.lock()
        let whileLocked = await sut.cleanUpAudio(usage)
        XCTAssertEqual(whileLocked, .init(skipped: 1))
        XCTAssertEqual(trashed, [])
        lock.release()

        let afterwards = await sut.cleanUpAudio(usage)
        XCTAssertEqual(afterwards?.moved, 1)
    }

    func testTheFolderIsLockedAndTheControllerIsCleaningDuringEachMove() async throws {
        let meeting = try meeting()
        let usage = try await usage()
        var moves = 0
        beforeMove = { [unowned self] _ in
            moves += 1
            XCTAssertThrowsError(try meeting.lock().release())
            XCTAssertTrue(sut.isCleaningUpAudio)
        }

        _ = await sut.cleanUpAudio(usage)

        XCTAssertEqual(moves, 2)
        XCTAssertFalse(sut.isCleaningUpAudio)
    }

    func testAMeetingThatNeedsItsAudioAfterTheCountKeepsIt() async throws {
        let silent = try meeting(hour: 9)
        let withoutTranscript = try meeting(hour: 10)
        let notDone = try meeting(hour: 11)
        let usage = try await usage()
        XCTAssertEqual(usage.cleanable.count, 3)
        try silent.write(silentTranscript, to: .transcript)
        try FileManager.default.removeItem(at: withoutTranscript.url(for: .transcript))
        try FileManager.default.removeItem(at: notDone.url(for: .summary))

        let result = await sut.cleanUpAudio(usage)

        XCTAssertEqual(result, .init(skipped: 3))
        XCTAssertEqual(trashed, [])
    }

    func testAMeetingFolderThatIsALinkOrOutsideTheCountedFolderKeepsItsAudio() async throws {
        let linked = try meeting()
        let usage = try await usage()
        let elsewhere = try makeTemporaryDirectory()
        try FileManager.default.moveItem(at: linked.url, to: elsewhere.appendingPathComponent(linked.name))
        try FileManager.default.createSymbolicLink(at: linked.url, withDestinationURL: elsewhere.appendingPathComponent(linked.name))
        let outside = MeetingFolder(url: elsewhere.appendingPathComponent(linked.name))
        XCTAssertTrue(MeetingAudioCleanup.canGiveUpAudio(outside))

        let result = await sut.cleanUpAudio(MeetingAudioUsage(
            root: usage.root, totalBytes: usage.totalBytes, cleanable: usage.cleanable + [.init(folder: outside, bytes: 1)]))

        XCTAssertEqual(result, .init(skipped: 2))
        XCTAssertEqual(trashed, [])
    }

    func testNothingMovesAfterTheMeetingsFolderChanges() async throws {
        _ = try meeting(hour: 9)
        _ = try meeting(hour: 10)
        let usage = try await usage()
        let counted = try XCTUnwrap(root)
        let other = try makeTemporaryDirectory()

        root = other
        let changedBefore = await sut.cleanUpAudio(usage)
        XCTAssertEqual(changedBefore, .init(skipped: 2))
        XCTAssertEqual(trashed, [])

        root = counted
        beforeMove = { [unowned self] _ in root = other }
        let changedDuring = await sut.cleanUpAudio(usage)
        XCTAssertEqual(changedDuring?.moved, 1)
        XCTAssertEqual(changedDuring?.skipped, 1)
    }

    func testTheTracksOfTwoMeetingsHaveDifferentNamesInTheTrash() async throws {
        _ = try meeting(hour: 9)
        _ = try meeting(hour: 10)

        _ = await sut.cleanUpAudio(try await usage())

        XCTAssertEqual(trashed.sorted(), ["2026-10-22_09-00 me.caf", "2026-10-22_09-00 them.caf",
                                          "2026-10-22_10-00 me.caf", "2026-10-22_10-00 them.caf"])
    }

    func testATrackThatDidNotMoveGetsItsNameBackAndGoesNextTime() async throws {
        let meeting = try meeting()
        let content = Data("them".utf8)
        try content.write(to: meeting.audioURL(.system))
        beforeMove = { if $0.lastPathComponent.hasSuffix("them.caf") { throw CocoaError(.featureUnsupported) } }
        let first = await sut.cleanUpAudio(try await usage())
        XCTAssertEqual(first, .init(failed: 1))
        XCTAssertEqual(trashed, ["\(meeting.name) me.caf"])
        XCTAssertEqual(try audio(of: meeting), ["them.caf": content])

        beforeMove = { _ in }
        let second = await sut.cleanUpAudio(try await usage())
        XCTAssertEqual(second?.moved, 1)
        XCTAssertEqual(trashed, ["\(meeting.name) me.caf", "\(meeting.name) them.caf"])
    }

    func testAFileWithTheNameForTheTrashGoesBeforeTheOriginal() async throws {
        let meeting = try meeting()
        let mine = Data("mine".utf8), other = Data("other".utf8)
        try mine.write(to: meeting.audioURL(.microphone))
        try other.write(to: urlForTrash(.microphone, of: meeting))
        var moved: [Data] = []
        beforeMove = { moved.append(try Data(contentsOf: $0)) }
        let usage = try await usage()

        let result = await sut.cleanUpAudio(usage)

        XCTAssertEqual(result, .init(moved: 1, movedBytes: usage.totalBytes))
        XCTAssertEqual(trashed, ["\(meeting.name) me.caf", "\(meeting.name) me.caf", "\(meeting.name) them.caf"])
        XCTAssertEqual(Array(moved.prefix(2)), [other, mine])
        XCTAssertEqual(try audio(of: meeting), [:])
    }

    func testAnItemWithTheNameForTheTrashIsNotOverwritten() async throws {
        let fileManager = FileManager.default
        let withFolder = try meeting(hour: 10)
        try fileManager.createDirectory(at: urlForTrash(.microphone, of: withFolder), withIntermediateDirectories: false)
        let withLink = try meeting(hour: 11)
        try fileManager.createSymbolicLink(atPath: urlForTrash(.microphone, of: withLink).path, withDestinationPath: "/nowhere")
        let before = try files(in: root)

        let result = await sut.cleanUpAudio(try await usage())

        XCTAssertEqual(result, .init(failed: 2))
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(try files(in: root).filter { !$0.hasSuffix(".lock") }, before)
    }

    func testATrackThatACrashLeftWithItsNameForTheTrashIsCountedAndMoves() async throws {
        let meeting = try meeting()
        let complete = try await usage()
        try FileManager.default.moveItem(at: meeting.audioURL(.microphone), to: urlForTrash(.microphone, of: meeting))

        let usage = try await usage()
        XCTAssertEqual(usage, complete)
        let result = await sut.cleanUpAudio(usage)

        XCTAssertEqual(result, .init(moved: 1, movedBytes: complete.totalBytes))
        XCTAssertEqual(trashed, ["\(meeting.name) me.caf", "\(meeting.name) them.caf"])
        XCTAssertEqual(try audio(of: meeting), [:])
    }

    func testATrackThatCannotGetItsNameBackStaysInTheMeeting() async throws {
        let meeting = try meeting()
        let mine = Data("mine".utf8), new = Data("new".utf8)
        try mine.write(to: meeting.audioURL(.microphone))
        beforeMove = { _ in
            try new.write(to: meeting.audioURL(.microphone))
            throw CocoaError(.featureUnsupported)
        }

        let result = await sut.cleanUpAudio(try await usage())

        XCTAssertEqual(result, .init(failed: 1))
        XCTAssertEqual(try Data(contentsOf: urlForTrash(.microphone, of: meeting)), mine)
        XCTAssertEqual(try Data(contentsOf: meeting.audioURL(.microphone)), new)
    }

    private func urlForTrash(_ track: MeetingTrack, of meeting: MeetingFolder) -> URL {
        meeting.audioURL(track).deletingLastPathComponent().appendingPathComponent("\(meeting.name) \(track.fileName)")
    }

    /// The files in the audio folder, by name.
    private func audio(of meeting: MeetingFolder) throws -> [String: Data] {
        let folder = meeting.audioURL(.microphone).deletingLastPathComponent()
        return try files(in: folder).reduce(into: [:]) { $0[$1] = try Data(contentsOf: folder.appendingPathComponent($1)) }
    }

    func testASecondCleanupDoesNothingWhileOneRuns() async throws {
        _ = try meeting(hour: 9)
        _ = try meeting(hour: 10)
        let usage = try await usage()

        let first = Task { await sut.cleanUpAudio(usage) }
        let second = Task { await sut.cleanUpAudio(usage) }

        let results = await [first.value, second.value]
        XCTAssertEqual(results, [.init(moved: 2, movedBytes: usage.cleanableBytes), nil])
    }
}
