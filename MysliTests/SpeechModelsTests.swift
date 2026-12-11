import XCTest
@testable import Mysli

@MainActor
final class SpeechModelsTests: XCTestCase {
    private var log: ModelTestLog!
    private var whisper: ModelTestTranscriber!
    private var labeller: ModelTestLabeller!
    private var models: SpeechModels!
    private var needs = SpeechModelNeeds(meetingLanguage: nil, dictation: false)
    private var mayDownload = true
    private var busy = false

    override func setUpWithError() throws {
        needs = SpeechModelNeeds(meetingLanguage: nil, dictation: false)
        mayDownload = true
        busy = false
        try makeModels()
    }

    /// Whisper supports English and Finnish, and the stand-in for Apple, whose model macOS owns, English and German.
    private func makeModels() throws {
        let root = try makeTemporaryDirectory()
        log = ModelTestLog()
        whisper = ModelTestTranscriber(name: "whisper", languages: ["en", "fi"], supportsAutomatic: true, log: log,
                                       install: ModelInstall(root: root.appendingPathComponent("whisper"), name: "model",
                                                             label: "Whisper", downloadBytes: 1_500_000_000))
        let apple = ModelTestTranscriber(name: "apple", languages: ["en", "de"], supportsAutomatic: false, log: log, install: nil)
        labeller = ModelTestLabeller(log: log, install: ModelInstall(root: root.appendingPathComponent("speaker"), name: "model",
                                                                    label: "SpeakerKit", downloadBytes: 11_000_000))
        models = SpeechModels(meetingTranscribers: [whisper, apple], dictationTranscriber: whisper, roomLabeller: labeller,
                              needs: { [unowned self] in needs }, mayDownload: { [unowned self] in mayDownload },
                              isBusy: { [unowned self] in busy })
    }

    private func settle() async {
        while let work = models.work { await work.value }
    }

    private func update() async {
        models.update()
        await settle()
    }

    func testTheToolsThatAreOnDecideWhatDownloads() async throws {
        let rows: [(needs: SpeechModelNeeds, downloads: [String], state: SpeechModelState)] = [
            (.init(meetingLanguage: nil, dictation: false), [], .notNeeded),
            (.init(meetingLanguage: nil, dictation: true), ["whisper"], .ready),
            (.init(meetingLanguage: .automatic, dictation: false), ["whisper", "speaker"], .ready),
            (.init(meetingLanguage: .locale(Locale(identifier: "fi-FI")), dictation: false), ["whisper", "speaker"], .ready),
            (.init(meetingLanguage: .locale(Locale(identifier: "de-DE")), dictation: false), ["apple", "speaker"], .ready),
            (.init(meetingLanguage: .locale(Locale(identifier: "de-DE")), dictation: true), ["apple", "speaker", "whisper"], .ready),
            (.init(meetingLanguage: .locale(Locale(identifier: "eo")), dictation: false), [],
             .unsupported("Speech recognition does not support Esperanto on this Mac.")),
        ]
        for row in rows {
            try makeModels()
            needs = row.needs
            await update()
            XCTAssertEqual(log.downloads, row.downloads, "\(row.needs)")
            XCTAssertEqual(models.state, row.state, "\(row.needs)")
        }
    }

    func testNothingDownloadsInAFirstRunBeforeTheToolsAreChosen() async {
        needs = .init(meetingLanguage: .default, dictation: false)
        mayDownload = false
        await update()
        XCTAssertEqual(models.state, .missing)
        XCTAssertEqual(log.downloads, [])
        XCTAssertEqual(models.sizeOnDisk, 0)

        mayDownload = true
        await update()
        XCTAssertEqual(log.downloads, ["whisper", "speaker"])
        XCTAssertEqual(models.state, .ready)
    }

    func testTurningTheToolOffStopsItsDownload() async {
        let gate = DictationTestGate<Void>()
        log.gates["whisper"] = gate
        needs = .init(meetingLanguage: nil, dictation: true)
        models.update()
        guard let download = models.work else { return XCTFail("No download started") }
        await gate.waitUntilEntered()
        XCTAssertEqual(models.state, .downloading(bytes: 1_500_000_000))

        needs.dictation = false
        await update()
        gate.resume(())
        await download.value

        XCTAssertEqual(models.state, .notNeeded)
        XCTAssertFalse(whisper.install!.isInstalled)
    }

    func testAFailedDownloadReportsTheFailureUntilTryAgainStartsAgain() async {
        needs = .init(meetingLanguage: nil, dictation: true)
        log.failures["whisper"] = MeetingStepError("The network connection was lost.")
        await update()
        XCTAssertEqual(models.state, .failed("The network connection was lost."))

        models.check()
        await settle()
        XCTAssertEqual(log.downloads, ["whisper"], "a look at the page does not try again")

        log.failures = [:]
        models.retry()
        await settle()
        XCTAssertEqual(log.downloads, ["whisper", "whisper"])
        XCTAssertEqual(models.state, .ready)
    }

    func testRemoveDeletesOnlyTheModelsThatNoToolThatIsOnNeeds() async throws {
        needs = .init(meetingLanguage: .default, dictation: true)
        await update()
        XCTAssertFalse(models.canRemove, "every model is in use")

        needs.meetingLanguage = nil
        await update()
        busy = true
        XCTAssertFalse(models.canRemove)
        models.remove()
        await settle()
        XCTAssertTrue(labeller.install.isInstalled, "nothing is deleted while a recording, a meeting job, or dictation runs")

        busy = false
        XCTAssertTrue(models.canRemove)
        let before = try XCTUnwrap(models.sizeOnDisk)
        models.remove()
        await settle()
        XCTAssertFalse(labeller.install.isInstalled)
        XCTAssertTrue(whisper.install!.isInstalled)
        XCTAssertFalse(models.canRemove)
        XCTAssertLessThan(try XCTUnwrap(models.sizeOnDisk), before)
        XCTAssertEqual(models.state, .ready)

        needs.dictation = false
        await update()
        models.remove()
        await settle()
        XCTAssertFalse(whisper.install!.isInstalled)
        XCTAssertEqual(models.sizeOnDisk, 0)
        XCTAssertEqual(models.state, .notNeeded)
        XCTAssertEqual(log.downloads, ["whisper", "speaker"])
    }
}

/// What the stand-in models downloaded, and what the next download does.
@MainActor
private final class ModelTestLog {
    var downloads: [String] = []
    var failures: [String: any Error] = [:]
    var gates: [String: DictationTestGate<Void>] = [:]
    var appleInstalled = false

    /// Writes into `partial`, or marks the model of macOS installed when there is none.
    func download(_ name: String, into partial: URL?) async throws {
        downloads.append(name)
        if let gate = gates[name] { await gate.value() }
        try Task.checkCancellation()
        if let failure = failures[name] { throw failure }
        guard let partial else { return appleInstalled = true }
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: partial.appendingPathComponent("model.bin"))
    }
}

/// A transcriber whose model is a real `ModelInstall` in a temporary folder, or, without one, a model that macOS owns.
private struct ModelTestTranscriber: Transcribing {
    let name: String
    let languages: Set<String>
    let supportsAutomatic: Bool
    let log: ModelTestLog
    let install: ModelInstall?

    var modelFiles: ModelInstall? { install }

    func needsDownload(for language: MeetingLanguage) async throws -> Bool {
        switch language {
        case .automatic:
            guard supportsAutomatic else { throw MeetingStepError("\(name) does not support automatic.") }
        case .locale(let locale):
            guard let code = locale.language.languageCode?.identifier, languages.contains(code) else {
                throw MeetingStepError("\(name) does not support \(locale.identifier(.bcp47)).")
            }
        }
        if let install { return !install.isInstalled }
        return await !log.appleInstalled
    }

    func download(for language: MeetingLanguage, onStart: @MainActor () -> Void) async throws {
        guard let install else { return try await log.download(name, into: nil) }
        try await install.install(onStart: onStart) { [log, name] partial in try await log.download(name, into: partial) }
    }

    func load(for language: MeetingLanguage) async throws -> any TranscriptionSession {
        throw MeetingStepError("Not used.")
    }
}

private struct ModelTestLabeller: RoomLabelling {
    let log: ModelTestLog
    let install: ModelInstall

    var modelFiles: ModelInstall? { install }
    var needsDownload: Bool { !install.isInstalled }

    func download(onStart: @MainActor () -> Void) async throws {
        try await install.install(onStart: onStart) { [log] partial in try await log.download("speaker", into: partial) }
    }

    func label(_ microphone: URL) async -> RoomLabels { .notDiarized }
}
