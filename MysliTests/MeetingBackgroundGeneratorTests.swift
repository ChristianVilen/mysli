import Cocoa
import os
import XCTest
@testable import Mysli

private final class QueuedCommandRunner: CommandRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executableName: String
        let arguments: [String]
        let input: String?
    }

    private struct State {
        var calls: [Call] = []
        var queued: [String: [Result<CommandResult, any Error>]] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var calls: [Call] { state.withLock { $0.calls } }

    func enqueue(_ executableName: String, _ results: [Result<CommandResult, any Error>]) {
        state.withLock { $0.queued[executableName, default: []].append(contentsOf: results) }
    }

    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult {
        let name = executable.lastPathComponent
        let next = state.withLock { state -> Result<CommandResult, any Error> in
            state.calls.append(Call(executableName: name, arguments: arguments, input: input))
            guard var list = state.queued[name], !list.isEmpty else {
                return .success(CommandResult(termination: .exited(127), stdout: "", stderr: "not queued"))
            }
            let first = list.removeFirst()
            state.queued[name] = list
            return first
        }
        return try next.get()
    }
}

private final class SpyAPIKeyStore: APIKeyStoring, @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<(keys: [LLMProvider: String], reads: [LLMProvider])>

    init(_ keys: [LLMProvider: String] = [:]) {
        lock = OSAllocatedUnfairLock(initialState: (keys: keys, reads: []))
    }

    var reads: [LLMProvider] { lock.withLock { $0.reads } }

    func key(for provider: LLMProvider) throws -> String? {
        lock.withLock {
            $0.reads.append(provider)
            return $0.keys[provider]
        }
    }

    func save(_ key: String, for provider: LLMProvider) throws {
        lock.withLock { $0.keys[provider] = trimmedKey(key) }
    }

    func remove(for provider: LLMProvider) throws {
        lock.withLock { $0.keys[provider] = nil }
    }
}

private final class BlockingBackgroundGenerator: MeetingBackgroundGenerating, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (started: false, engines: [] as [SummaryEngine]))
    var started: Bool { lock.withLock { $0.started } }
    var lastEngines: [SummaryEngine] { lock.withLock { $0.engines } }
    let replyMarkdown: String
    let blocksUntilCancelled: Bool

    init(replyMarkdown: String = "## Projects\n- Konvio passenger portal", blocksUntilCancelled: Bool = false) {
        self.replyMarkdown = replyMarkdown
        self.blocksUntilCancelled = blocksUntilCancelled
    }

    func summaryCount(in meetingsFolder: URL) async -> Int { 3 }

    func generate(meetingsFolder: URL,
                  knownWordsURL: URL,
                  existingDraft: String?,
                  userInstructions: String,
                  engines: [SummaryEngine]) async -> MeetingBackgroundOutcome {
        lock.withLock {
            $0.started = true
            $0.engines = engines
        }
        if blocksUntilCancelled {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return .failed([])
        }
        return .generated(markdown: replyMarkdown)
    }
}

@MainActor
final class MeetingBackgroundGeneratorTests: XCTestCase {
    private static let suite = "MeetingBackgroundGeneratorTests"
    private var tempDir: URL!
    private var meetingsFolder: URL!
    private var knownWordsURL: URL!
    private var defaults: UserDefaults!
    private var settings: Settings!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTemporaryDirectory()
        meetingsFolder = tempDir.appendingPathComponent("meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: meetingsFolder, withIntermediateDirectories: true)
        knownWordsURL = meetingsFolder.appendingPathComponent("known-words.md")
        defaults = UserDefaults(suiteName: Self.suite)!
        defaults.removePersistentDomain(forName: Self.suite)
        settings = Settings(defaults: defaults, loginItem: FakeLoginItem())
        settings.meetingsFolder = meetingsFolder
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: Self.suite)
        settings = nil
        defaults = nil
        super.tearDown()
    }

    func testCollectorCapsAtThirtyNewestFinishedSummariesAnd128KiBWithoutReadingTranscripts() throws {
        // Create 34 finished meetings + 1 pending meeting + 1 no-speech meeting
        for day in 1...34 {
            let date = localDate(2026, 11, min(day, 28), 9 + (day / 29), day % 60)
            let meeting = try MeetingFolder.create(in: meetingsFolder, startingAt: date)
            if day == 34 {
                try meeting.saveDisplayTitle("Q4 Architecture Review")
            }
            try meeting.write("## Summary\nMeeting number \(day) notes.", to: .summary)
            // Make transcript.md an unreadable directory sentinel: proves collector never reads transcript.md!
            try FileManager.default.createDirectory(at: meeting.url(for: .transcript), withIntermediateDirectories: true)
        }

        let pending = try MeetingFolder.create(in: meetingsFolder, startingAt: localDate(2026, 12, 1, 10, 0))
        try pending.write("**[00:00:01] Me:** Unfinished", to: .transcript)

        let noSpeech = try MeetingFolder.create(in: meetingsFolder, startingAt: localDate(2026, 12, 2, 10, 0))
        try noSpeech.write(SummaryDocument.noSpeech(title: noSpeech.title), to: .summary)

        let input = MeetingBackgroundCollector.collect(
            meetingsFolder: meetingsFolder,
            knownWordsURL: knownWordsURL
        )
        XCTAssertEqual(MeetingBackgroundCollector.finishedSummaryCount(in: meetingsFolder), 35)
        XCTAssertEqual(input.summaries.count, 30)
        XCTAssertTrue(input.summaries.first?.heading.contains("Q4 Architecture Review") == true)
        XCTAssertTrue(input.summaries.first?.markdown.contains("Meeting number 34") == true)
        XCTAssertFalse(input.summaries.contains { $0.markdown.contains("Meeting number 1 ") })

        // Verify 128 KiB byte cap
        let byteCapDir = tempDir.appendingPathComponent("byte-cap", isDirectory: true)
        for index in 1...5 {
            let meeting = try MeetingFolder.create(in: byteCapDir, startingAt: localDate(2026, 12, index, 12, 0))
            let chunk = "## Summary \(index)\n" + String(repeating: "A", count: 40 * 1024)
            try meeting.write(chunk, to: .summary)
        }
        let capped = MeetingBackgroundCollector.collect(
            meetingsFolder: byteCapDir,
            knownWordsURL: knownWordsURL
        )
        // 3 * 40 KiB = 120 KiB <= 128 KiB; 4th would be 160 KiB > 128 KiB
        XCTAssertEqual(capped.summaries.count, 3)
        let combinedBytes = capped.summaries.reduce(0) { $0 + $1.markdown.utf8.count }
        XCTAssertLessThanOrEqual(combinedBytes, 128 * 1024)
    }

    func testKnownWordsPassOnlyConfirmedFormsWithoutNotesDatesProvisionalLinesOrCheckMarks() throws {
        let markdown = """
            # Known words

            - Convio / Konvioo -> **Konvio** ✓ (passenger portal note; confirmed 2026-10-29)
            - my key -> **Maikki** (provisional: ordinary words; added 2026-10-30)
            - kornetic -> **Conetic** (kornetic✓; vendor platform 2026-11-02)

            ## Correct as heard

            - **Starlink** (satellite vendor; added 2026-11-05)
            """
        try Data(markdown.utf8).write(to: knownWordsURL)

        let meeting = try MeetingFolder.create(in: meetingsFolder, startingAt: localDate(2026, 12, 10, 14, 0))
        try meeting.write("## Summary\nDiscussed Konvio rollout.", to: .summary)

        let input = MeetingBackgroundCollector.collect(
            meetingsFolder: meetingsFolder,
            knownWordsURL: knownWordsURL,
            existingDraft: "## Existing\n- Legacy portal info"
        )
        let prompt = MeetingBackgroundPrompt.make(input: input, userInstructions: "Group vendors under their own heading.")

        XCTAssertTrue(prompt.contains("<existing-meeting-background>\n## Existing\n- Legacy portal info\n</existing-meeting-background>"))
        XCTAssertTrue(prompt.contains("<known-word-spellings>"))
        XCTAssertTrue(prompt.contains("- Convio / Konvioo -> Konvio"))
        XCTAssertTrue(prompt.contains("- kornetic -> Conetic"))
        XCTAssertTrue(prompt.contains("Confirmed spellings: Starlink"))
        XCTAssertTrue(prompt.contains("<past-meeting-summaries>"))
        XCTAssertTrue(prompt.contains("<user-focus-instructions>\nGroup vendors under their own heading.\n</user-focus-instructions>"))

        // Never leak provisional words, notes, dates, or check marks
        XCTAssertFalse(prompt.contains("Maikki"))
        XCTAssertFalse(prompt.contains("my key"))
        XCTAssertFalse(prompt.contains("passenger portal note"))
        XCTAssertFalse(prompt.contains("2026-10-29"))
        XCTAssertFalse(prompt.contains("2026-11-05"))
        XCTAssertFalse(prompt.contains("satellite vendor"))
        XCTAssertFalse(prompt.contains("✓"))
    }

    func testUpgradedCLIInvocationsAgyCarbonRetryAndAutomaticKeyIsolation() async throws {
        let meeting = try MeetingFolder.create(in: meetingsFolder, startingAt: localDate(2026, 12, 10, 14, 0))
        try meeting.write("## Summary\nKonvio architecture sync.", to: .summary)

        // 1. agy Carbon fails with exit 1 -> retries once with plain agy flags and succeeds
        let agyRetryRunner = QueuedCommandRunner()
        agyRetryRunner.enqueue("agy", [
            .success(CommandResult(termination: .exited(1), stdout: "", stderr: "unknown model gemini-4-carbon")),
            .reply("```markdown\n# Background\n\n- Konvio portal\n```"),
        ])
        let spyKeys = SpyAPIKeyStore([.anthropic: "sk-ant-secret", .google: "AIza-secret"])
        let transport = FakeHTTPTransport()
        let agyGenerator = MeetingBackgroundGenerator(
            runner: agyRetryRunner,
            keys: spyKeys,
            transport: transport,
            shellPaths: .inert,
            home: URL(fileURLWithPath: "/Users/test"),
            isExecutable: { $0.hasSuffix("/agy") || $0.hasSuffix("/claude") }
        )

        let agyOutcome = await agyGenerator.generate(
            meetingsFolder: meetingsFolder,
            knownWordsURL: knownWordsURL,
            existingDraft: nil,
            userInstructions: "",
            engines: SummaryTool.antigravity.backgroundEngines(model: LLMModel.backgroundDefault, ollama: .noModel)
        )
        XCTAssertEqual(agyOutcome, .generated(markdown: "# Background\n\n- Konvio portal"))
        XCTAssertEqual(agyRetryRunner.calls.count, 2)
        XCTAssertEqual(Array(agyRetryRunner.calls[0].arguments.dropLast()),
                       ["--sandbox", "--disable-slash-commands", "--model", "gemini-4-carbon", "--effort", "high", "-p"])
        XCTAssertEqual(Array(agyRetryRunner.calls[1].arguments.dropLast()),
                       ["--sandbox", "--disable-slash-commands", "-p"])
        XCTAssertTrue(spyKeys.reads.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty)

        // 1b. agy Carbon times out -> plain agy fails -> both failures are recorded in order
        let agyTimeoutRunner = QueuedCommandRunner()
        agyTimeoutRunner.enqueue("agy", [
            .success(CommandResult(termination: .timedOut, stdout: "", stderr: "")),
            .success(CommandResult(termination: .exited(1), stdout: "", stderr: "plain failed")),
        ])
        let agyTimeoutGen = MeetingBackgroundGenerator(
            runner: agyTimeoutRunner,
            keys: spyKeys,
            transport: transport,
            shellPaths: .inert,
            home: URL(fileURLWithPath: "/Users/test"),
            isExecutable: { $0.hasSuffix("/agy") }
        )
        let agyFailedOutcome = await agyTimeoutGen.generate(
            meetingsFolder: meetingsFolder,
            knownWordsURL: knownWordsURL,
            existingDraft: nil,
            userInstructions: "",
            engines: SummaryTool.antigravity.backgroundEngines(model: LLMModel.backgroundDefault, ollama: .noModel)
        )
        XCTAssertEqual(agyFailedOutcome, .failed([
            SummaryFailure(engine: .cli(.antigravity, tier: .background), reason: .timedOut),
            SummaryFailure(engine: .cli(.antigravity, tier: .meeting), reason: .exited(status: 1, stderrTail: "plain failed")),
        ]))

        // 2. Automatic: both agy attempts fail -> falls back to claude with --model opus --effort high, never reading API keys
        let autoRunner = QueuedCommandRunner()
        autoRunner.enqueue("agy", [
            .success(CommandResult(termination: .exited(1), stdout: "", stderr: "no carbon")),
            .success(CommandResult(termination: .exited(1), stdout: "", stderr: "agy failed")),
        ])
        autoRunner.enqueue("claude", [
            .reply("## Systems\n- Konvio"),
        ])
        let autoGenerator = MeetingBackgroundGenerator(
            runner: autoRunner,
            keys: spyKeys,
            transport: transport,
            shellPaths: .inert,
            home: URL(fileURLWithPath: "/Users/test"),
            isExecutable: { $0.hasSuffix("/agy") || $0.hasSuffix("/claude") }
        )
        let autoOutcome = await autoGenerator.generate(
            meetingsFolder: meetingsFolder,
            knownWordsURL: knownWordsURL,
            existingDraft: nil,
            userInstructions: "",
            engines: SummaryTool.automatic.backgroundEngines(model: LLMModel.backgroundDefault, ollama: .noModel)
        )
        XCTAssertEqual(autoOutcome, .generated(markdown: "## Systems\n- Konvio"))
        XCTAssertEqual(autoRunner.calls.map(\.executableName), ["agy", "agy", "claude"])
        XCTAssertEqual(autoRunner.calls[2].arguments,
                       ["-p", "--model", "opus", "--effort", "high", "--tools", "", "--no-session-persistence", "--strict-mcp-config",
                        "--setting-sources", "", "--disable-slash-commands"])
        XCTAssertNotNil(autoRunner.calls[2].input)
        XCTAssertTrue(spyKeys.reads.isEmpty, "Automatic must never read API keys")
        XCTAssertTrue(transport.requests.isEmpty, "Automatic must never make HTTP calls")
    }

    func testUpgradedAPIDefaultsSendOpusHighEffortAndGeminiCarbonWithoutRunningCLIs() async throws {
        let meeting = try MeetingFolder.create(in: meetingsFolder, startingAt: localDate(2026, 12, 10, 14, 0))
        try meeting.write("## Summary\nAPI background test.", to: .summary)
        let keys = SpyAPIKeyStore([.anthropic: "sk-ant-test", .google: "AIza-test"])

        // Claude API -> claude-opus-5-5 + effort: high
        let claudeRunner = QueuedCommandRunner()
        let claudeTransport = FakeHTTPTransport()
        claudeTransport.reply(status: 200, json: ###"{"content":[{"type":"text","text":"## Context\n- Claude Opus"}],"stop_reason":"end_turn"}"###)
        let claudeGen = MeetingBackgroundGenerator(
            runner: claudeRunner, keys: keys, transport: claudeTransport, shellPaths: .inert,
            isExecutable: { _ in true }
        )
        let claudeResult = await claudeGen.generate(
            meetingsFolder: meetingsFolder, knownWordsURL: knownWordsURL,
            existingDraft: nil, userInstructions: "",
            engines: SummaryTool.claudeAPI.backgroundEngines(model: LLMModel.backgroundDefault, ollama: .noModel)
        )
        XCTAssertEqual(claudeResult, .generated(markdown: "## Context\n- Claude Opus"))
        XCTAssertTrue(claudeRunner.calls.isEmpty)
        let claudeReq = try XCTUnwrap(claudeTransport.requests.first)
        let claudeBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(claudeReq.httpBody)) as? [String: Any])
        XCTAssertEqual(claudeBody["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual((claudeBody["output_config"] as? [String: Any])?["effort"] as? String, "high")

        // Gemini API -> gemini-4-carbon
        let geminiRunner = QueuedCommandRunner()
        let geminiTransport = FakeHTTPTransport()
        geminiTransport.reply(status: 200, json: ###"{"candidates":[{"content":{"parts":[{"text":"## Context\n- Gemini Carbon"}]},"finishReason":"STOP"}]}"###)
        let geminiGen = MeetingBackgroundGenerator(
            runner: geminiRunner, keys: keys, transport: geminiTransport, shellPaths: .inert,
            isExecutable: { _ in true }
        )
        let geminiResult = await geminiGen.generate(
            meetingsFolder: meetingsFolder, knownWordsURL: knownWordsURL,
            existingDraft: nil, userInstructions: "",
            engines: SummaryTool.geminiAPI.backgroundEngines(model: LLMModel.backgroundDefault, ollama: .noModel)
        )
        XCTAssertEqual(geminiResult, .generated(markdown: "## Context\n- Gemini Carbon"))
        XCTAssertTrue(geminiRunner.calls.isEmpty)
        let geminiReq = try XCTUnwrap(geminiTransport.requests.first)
        XCTAssertEqual(geminiReq.url?.lastPathComponent, "gemini-4-carbon:generateContent")
    }

    func testValidation16KiBCapAtomicSaveAndSheetPerRunModelAndCancel() async throws {
        // Validation boundaries
        XCTAssertEqual(MeetingBackgroundDocument.validate("   \n  "), .empty)
        XCTAssertEqual(MeetingBackgroundDocument.validate("Hello\0World"), .containsNUL)
        let exact16KiB = String(repeating: "a", count: 16_384)
        let over16KiB = String(repeating: "a", count: 16_385)
        XCTAssertEqual(MeetingBackgroundDocument.validate(exact16KiB), .valid)
        XCTAssertEqual(MeetingBackgroundDocument.validate(over16KiB), .tooLarge(bytes: 16_385))

        // Atomic save writes exact bytes readable by MeetingContextFile
        let savedURL = meetingsFolder.appendingPathComponent("background.md")
        try MeetingBackgroundDocument.save(exact16KiB, to: savedURL)
        XCTAssertEqual(MeetingContextFile(url: { savedURL }).read(), exact16KiB)
        XCTAssertThrowsError(try MeetingBackgroundDocument.save(over16KiB, to: savedURL))

        // Sheet: per-run API model selection does not alter saved summaryModel preference, and Save & Use updates settings
        settings.summaryTool = .claudeAPI
        settings.setSummaryModel(.anthropic(.sonnet))
        let fakeGen = BlockingBackgroundGenerator(replyMarkdown: "## Team\n- Aino leads Konvio")
        let apiKeys = APIKeys(store: InMemoryAPIKeyStore([.anthropic: "sk-ant-1"]), check: { _, _ in })
        var dismissed = 0
        var savedCallbacks = 0
        let newTarget = meetingsFolder.appendingPathComponent("created-background.md")

        let createSheet = MeetingBackgroundSheetController(
            target: nil,
            focus: .instructions,
            settings: settings,
            apiKeys: apiKeys,
            generator: fakeGen,
            savePicker: { _, directory, defaultName, completion in
                XCTAssertEqual(directory, self.meetingsFolder)
                XCTAssertEqual(defaultName, "background.md")
                completion(newTarget)
            },
            onSaved: { savedCallbacks += 1 },
            onDismiss: { _ in dismissed += 1 }
        )
        XCTAssertFalse(createSheet.saveButton.isEnabled)
        XCTAssertEqual(createSheet.modelPopUp.titleOfSelectedItem, AnthropicModel.opus.title)

        // Whitespace-only draft still shows real UTF-8 byte count
        createSheet.setMarkdownText("   ")
        XCTAssertFalse(createSheet.saveButton.isEnabled)
        XCTAssertTrue(createSheet.byteCountLabel.stringValue.hasPrefix("3 /"))

        // Pick Fable 5.2 for this run only
        createSheet.modelPopUp.selectItem(withTitle: AnthropicModel.fable.title)
        createSheet.modelPopUp.sendAction(createSheet.modelPopUp.action, to: createSheet.modelPopUp.target)
        XCTAssertEqual(settings.summaryModel(for: .anthropic), .anthropic(.sonnet),
                       "Per-run model pop-up must not overwrite saved summary model")

        await createSheet.startGeneration().value
        XCTAssertEqual(fakeGen.lastEngines, [.api(.anthropic(.fable), tier: .background)])
        XCTAssertEqual(createSheet.markdownTextView.string, "## Team\n- Aino leads Konvio")
        XCTAssertEqual(createSheet.generateButton.title, "Regenerate")
        XCTAssertTrue(createSheet.saveButton.isEnabled)

        // Exceeding 16 KiB disables Save & Use; valid text re-enables it
        createSheet.setMarkdownText(over16KiB)
        XCTAssertFalse(createSheet.saveButton.isEnabled)
        createSheet.setMarkdownText("## Team\n- Aino leads Konvio")
        XCTAssertTrue(createSheet.saveButton.isEnabled)

        createSheet.saveButton.performClick(nil)
        XCTAssertEqual(settings.meetingContextFile, newTarget)
        XCTAssertEqual(try String(contentsOf: newTarget, encoding: .utf8), "## Team\n- Aino leads Konvio")
        XCTAssertEqual(savedCallbacks, 1)
        XCTAssertEqual(dismissed, 1)

        // Cancel during in-flight generation aborts cleanly with zero writes
        let blockingGen = BlockingBackgroundGenerator(blocksUntilCancelled: true)
        let originalContent = try String(contentsOf: newTarget, encoding: .utf8)
        var cancelDismissed = 0
        let updateSheet = MeetingBackgroundSheetController(
            target: settings.meetingContextFile,
            focus: .instructions,
            settings: settings,
            apiKeys: apiKeys,
            generator: blockingGen,
            savePicker: { _, _, _, completion in completion(nil) },
            onSaved: { XCTFail("Cancel must not save") },
            onDismiss: { _ in cancelDismissed += 1 }
        )
        XCTAssertEqual(updateSheet.markdownTextView.string, originalContent)
        let running = updateSheet.startGeneration()
        await waitUntil { blockingGen.started }
        XCTAssertTrue(updateSheet.isGenerating)
        updateSheet.cancelButton.performClick(nil)
        await running.value
        XCTAssertEqual(cancelDismissed, 1)
        XCTAssertEqual(try String(contentsOf: newTarget, encoding: .utf8), originalContent)
    }

    @MainActor
    private final class SheetEvents {
        var questions: [@MainActor (Bool) -> Void] = []
        var dismissed = 0
    }

    @MainActor
    func testTheSheetShowsTheOllamaModelOrThatNoneIsChosen() {
        settings.summaryTool = .ollama
        XCTAssertEqual(makeAskingSheet(SheetEvents()).toolLabel.stringValue, "Tool: Ollama, no model chosen")
        settings.ollamaModel = "llama3.1:8b"
        XCTAssertEqual(makeAskingSheet(SheetEvents()).toolLabel.stringValue, "Tool: Ollama with llama3.1:8b")
    }

    @MainActor
    private func makeAskingSheet(_ events: SheetEvents, target: URL? = nil,
                                 generator: BlockingBackgroundGenerator = BlockingBackgroundGenerator(replyMarkdown: "## Team"))
        -> MeetingBackgroundSheetController {
        MeetingBackgroundSheetController(
            target: target,
            focus: .instructions,
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            generator: generator,
            savePicker: { _, _, _, completion in completion(nil) },
            onSaved: { XCTFail("Must not save") },
            onDismiss: { _ in events.dismissed += 1 },
            askToDiscard: { _, _, answered in events.questions.append(answered) }
        )
    }

    @MainActor
    private func type(_ text: String, into textView: NSTextView, of sheet: MeetingBackgroundSheetController) {
        textView.string = text
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
    }

    @MainActor
    private func pressEscape(in sheet: MeetingBackgroundSheetController) {
        sheet.markdownTextView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    }

    @MainActor
    func testEscapeWithChangedTextAsksOnceAndKeepEditingKeepsTheText() {
        let events = SheetEvents()
        let sheet = makeAskingSheet(events)
        type("mine", into: sheet.markdownTextView, of: sheet)

        pressEscape(in: sheet)
        pressEscape(in: sheet)
        XCTAssertEqual(events.questions.count, 1)
        XCTAssertEqual(events.dismissed, 0)

        events.questions.first?(false)
        XCTAssertEqual(events.dismissed, 0)
        XCTAssertEqual(sheet.markdownTextView.string, "mine")

        pressEscape(in: sheet)
        XCTAssertEqual(events.questions.count, 2)
    }

    @MainActor
    func testCancelWithTypedInstructionsAsksAndDiscardCloses() {
        let events = SheetEvents()
        let sheet = makeAskingSheet(events)
        type("group by customer", into: sheet.promptTextView, of: sheet)

        sheet.cancelButton.performClick(nil)
        XCTAssertEqual(events.questions.count, 1)
        XCTAssertEqual(events.dismissed, 0)

        events.questions.first?(true)
        XCTAssertEqual(events.dismissed, 1)
    }

    @MainActor
    func testEscapeAsksNothingForTextThatMysliFilledOrTheUserTookBack() async throws {
        let target = meetingsFolder.appendingPathComponent("background.md")
        try MeetingBackgroundDocument.save("## Old", to: target)
        let events = SheetEvents()
        let sheet = makeAskingSheet(events, target: target)
        pressEscape(in: sheet)

        await sheet.startGeneration().value
        XCTAssertEqual(sheet.markdownTextView.string, "## Team")
        pressEscape(in: sheet)

        type("## Team, changed", into: sheet.markdownTextView, of: sheet)
        type("## Team", into: sheet.markdownTextView, of: sheet)
        pressEscape(in: sheet)

        XCTAssertEqual(events.questions.count, 0)
        XCTAssertEqual(events.dismissed, 3)
    }

    @MainActor
    func testKeepEditingLeavesTheGenerationRunning() async {
        let events = SheetEvents()
        let generator = BlockingBackgroundGenerator(blocksUntilCancelled: true)
        let sheet = makeAskingSheet(events, generator: generator)
        type("mine", into: sheet.markdownTextView, of: sheet)
        let running = sheet.startGeneration()
        await waitUntil { generator.started }

        pressEscape(in: sheet)
        events.questions.first?(false)
        XCTAssertEqual(events.questions.count, 1)
        XCTAssertTrue(sheet.isGenerating)

        sheet.dismiss()
        await running.value
        XCTAssertEqual(events.questions.count, 1, "A forced dismiss asks nothing")
        XCTAssertEqual(events.dismissed, 1)
    }

    @MainActor
    func testEscapeInPromptOrMarkdownEditorDismissesSheet() {
        let apiKeys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })

        for textViewKeyPath in [\MeetingBackgroundSheetController.promptTextView, \.markdownTextView] {
            var dismissed = 0
            let sheet = MeetingBackgroundSheetController(
                target: nil,
                focus: .instructions,
                settings: settings,
                apiKeys: apiKeys,
                generator: BlockingBackgroundGenerator(replyMarkdown: "## Team"),
                savePicker: { _, _, _, completion in completion(nil) },
                onSaved: { XCTFail("Escape must not save") },
                onDismiss: { _ in dismissed += 1 }
            )
            sheet[keyPath: textViewKeyPath].doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            XCTAssertEqual(dismissed, 1, "Escape in \(textViewKeyPath) must dismiss the sheet")
        }
    }
}
