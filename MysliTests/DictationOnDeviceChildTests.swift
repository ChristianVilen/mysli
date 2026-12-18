import os
import XCTest
@testable import Mysli

private final class FakeOnDevicePolisher: OnDevicePolishing, @unchecked Sendable {
    private struct State {
        var isAvailable: Bool
        var contextSize: Int
        var results: [Result<String, Error>]
        var calls: [(instructions: String, prompt: String)] = []
        var hanging = false
        var cancelled = false
        var entered = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(isAvailable: Bool = true, contextSize: Int = 4096, results: [Result<String, Error>] = [.success("Polished.")]) {
        state = OSAllocatedUnfairLock(initialState: State(isAvailable: isAvailable, contextSize: contextSize, results: results))
    }

    var isAvailable: Bool { state.withLock(\.isAvailable) }
    var contextSize: Int { state.withLock(\.contextSize) }
    var calls: [(instructions: String, prompt: String)] { state.withLock(\.calls) }
    var isCancelled: Bool { state.withLock(\.cancelled) }

    func setAvailable(_ available: Bool) { state.withLock { $0.isAvailable = available } }
    func hang() { state.withLock { $0.hanging = true } }

    func waitForCall() async {
        await withCheckedContinuation { continuation in
            let alreadyEntered = state.withLock { state -> Bool in
                if state.entered { return true }
                state.waiters.append(continuation)
                return false
            }
            if alreadyEntered { continuation.resume() }
        }
    }

    func polish(instructions: String, prompt: String) async throws -> String {
        let (shouldHang, next, waiters) = state.withLock { state -> (Bool, Result<String, Error>, [CheckedContinuation<Void, Never>]) in
            state.calls.append((instructions, prompt))
            state.entered = true
            let waiters = state.waiters
            state.waiters.removeAll()
            if state.hanging { return (true, .failure(CancellationError()), waiters) }
            let result = state.results.isEmpty ? .success("Polished.") : state.results.removeFirst()
            return (false, result, waiters)
        }
        for waiter in waiters { waiter.resume() }
        if shouldHang {
            return try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(60))
                return "Unreachable."
            } onCancel: {
                state.withLock { $0.cancelled = true }
            }
        }
        return try next.get()
    }
}

@MainActor
private func send(_ child: any DictationClaudeChild, _ content: String) async -> Result<String, Error> {
    await withCheckedContinuation { continuation in
        child.send(content) { continuation.resume(returning: $0) }
    }
}

@MainActor
private func retire(_ child: any DictationClaudeChild) async {
    await withCheckedContinuation { continuation in
        child.retire { continuation.resume() }
    }
}

private func decodeFields(_ json: String) throws -> DictationClaudeWire.Fields {
    try JSONDecoder().decode(DictationClaudeWire.Fields.self, from: Data(json.utf8))
}

@MainActor
final class DictationOnDeviceChildTests: XCTestCase {
    func testTrimmingKeepsEverythingWhenItFitsInsideContextWindow() throws {
        let fields = DictationClaudeWire.Fields(
            dictated_text_data: "Hello Anna,\n\nAre you free tomorrow?",
            correct_spellings_data: ["Anna", "Konvio", "Mysli"],
            front_app_context_data: "Mail",
            cursor_prefix_context_data: "Subject: Catch up"
        )
        let fitted = try XCTUnwrap(try DictationOnDeviceInput.fit(fields, instructions: DictationClaudeWire.instructions, contextSize: 4096))
        XCTAssertEqual(fitted.fields, fields)
    }

    func testTrimmingDropsCursorPrefixBeforeCuttingSpellings() throws {
        let prefix = String(repeating: "context ", count: 60) // ~480 chars
        let spellings = ["Konvio", "Brightlane", "Mysli", "WhisperKit", "Aino", "Jyri"]
        let fields = DictationClaudeWire.Fields(
            dictated_text_data: "Hi Anna,\n\nPlease check Konvio today.",
            correct_spellings_data: spellings,
            front_app_context_data: "Slack",
            cursor_prefix_context_data: prefix
        )
        let withoutPrefix = DictationClaudeWire.Fields(
            dictated_text_data: fields.dictated_text_data,
            correct_spellings_data: spellings,
            front_app_context_data: fields.front_app_context_data,
            cursor_prefix_context_data: nil
        )
        // Pick a budget large enough for `withoutPrefix` but too small for `fields` with the cursor prefix.
        let fullCost = try DictationOnDeviceInput.estimatedTotalTokens(for: fields, instructions: DictationClaudeWire.instructions)
        let trimmedCost = try DictationOnDeviceInput.estimatedTotalTokens(for: withoutPrefix, instructions: DictationClaudeWire.instructions)
        XCTAssertLessThan(trimmedCost, fullCost)

        let fitted = try XCTUnwrap(try DictationOnDeviceInput.fit(fields, instructions: DictationClaudeWire.instructions, contextSize: trimmedCost))
        XCTAssertNil(fitted.fields.cursor_prefix_context_data)
        XCTAssertEqual(fitted.fields.correct_spellings_data, spellings, "Dropping cursor prefix alone makes it fit, so all spellings stay.")
        XCTAssertEqual(fitted.fields.dictated_text_data, fields.dictated_text_data)
    }

    func testTrimmingCutsSpellingsListAfterDroppingCursorPrefix() throws {
        let spellings = (1...200).map { "TermNumber\($0)" }
        let fields = DictationClaudeWire.Fields(
            dictated_text_data: "Line one.\n\nLine two.",
            correct_spellings_data: spellings,
            front_app_context_data: "Notes",
            cursor_prefix_context_data: "Some preceding text before the cursor."
        )
        let tenSpellings = DictationClaudeWire.Fields(
            dictated_text_data: fields.dictated_text_data,
            correct_spellings_data: Array(spellings.prefix(10)),
            front_app_context_data: fields.front_app_context_data,
            cursor_prefix_context_data: nil
        )
        let budget = try DictationOnDeviceInput.estimatedTotalTokens(for: tenSpellings, instructions: DictationClaudeWire.instructions)

        let fitted = try XCTUnwrap(try DictationOnDeviceInput.fit(fields, instructions: DictationClaudeWire.instructions, contextSize: budget))
        XCTAssertNil(fitted.fields.cursor_prefix_context_data)
        XCTAssertEqual(fitted.fields.correct_spellings_data, Array(spellings.prefix(10)))
        XCTAssertEqual(fitted.fields.dictated_text_data, "Line one.\n\nLine two.")
    }

    func testTrimmingReturnsNilWhenEvenMinimalInputExceedsContextWindow() throws {
        let fields = DictationClaudeWire.Fields(
            dictated_text_data: String(repeating: "word ", count: 2000),
            correct_spellings_data: ["Konvio"],
            front_app_context_data: "Mail",
            cursor_prefix_context_data: "prefix"
        )
        XCTAssertNil(try DictationOnDeviceInput.fit(fields, instructions: DictationClaudeWire.instructions, contextSize: 4096))
    }

    func testChildSendsInstructionsAndPayloadAndReturnsCheckedReply() async throws {
        let model = FakeOnDevicePolisher(results: [.success("Please send the Konvio draft.")])
        let child = DictationOnDeviceChild(model: model)
        let request = DictationPolishRequest(
            localText: PasteText("Please send the Convio draft.")!,
            correctSpellings: ["Konvio"],
            appName: "Slack",
            precedingText: "Hi team"
        )
        let content = try DictationClaudeWire.content(request)

        let result = await send(child, content)

        XCTAssertEqual(try result.get(), "Please send the Konvio draft.")
        XCTAssertEqual(model.calls.count, 1)
        XCTAssertEqual(model.calls.first?.instructions, DictationClaudeWire.instructions)
        let sent = try decodeFields(try XCTUnwrap(model.calls.first?.prompt))
        XCTAssertEqual(sent.dictated_text_data, "Please send the Convio draft.")
        XCTAssertEqual(sent.correct_spellings_data, ["Konvio"])
        XCTAssertEqual(sent.front_app_context_data, "Slack")
        XCTAssertEqual(sent.cursor_prefix_context_data, "Hi team")
    }

    func testUnavailableModelFailsWithNotReadyWithoutCallingPolish() async throws {
        let model = FakeOnDevicePolisher(isAvailable: false)
        let child = DictationOnDeviceChild(model: model)
        let content = try DictationClaudeWire.content(.init(
            localText: PasteText("Hello world.")!, correctSpellings: [], appName: "Notes", precedingText: nil
        ))

        let result = await send(child, content)

        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(DictationPolishFailure($0), .notReady) }
        XCTAssertTrue(model.calls.isEmpty)
    }

    func testRuntimeContextWindowErrorDropsPrefixThenSpellingsBeforeFailingTooLong() async throws {
        let model = FakeOnDevicePolisher(results: [
            .failure(OnDevicePolishError.contextWindowExceeded),
            .failure(OnDevicePolishError.contextWindowExceeded),
            .success("Hello Konvio.")
        ])
        let child = DictationOnDeviceChild(model: model)
        let content = try DictationClaudeWire.content(.init(
            localText: PasteText("Hello Convio.")!,
            correctSpellings: ["Konvio", "Mysli"],
            appName: "Slack",
            precedingText: "Previous line"
        ))

        let result = await send(child, content)

        XCTAssertEqual(try result.get(), "Hello Konvio.")
        XCTAssertEqual(model.calls.count, 3)
        let first = try decodeFields(model.calls[0].prompt)
        let second = try decodeFields(model.calls[1].prompt)
        let third = try decodeFields(model.calls[2].prompt)
        XCTAssertEqual(first.cursor_prefix_context_data, "Previous line")
        XCTAssertEqual(first.correct_spellings_data, ["Konvio", "Mysli"])
        XCTAssertNil(second.cursor_prefix_context_data)
        XCTAssertEqual(second.correct_spellings_data, ["Konvio", "Mysli"])
        XCTAssertNil(third.cursor_prefix_context_data)
        XCTAssertEqual(third.correct_spellings_data, [])

        let alwaysTooLong = FakeOnDevicePolisher(results: [
            .failure(OnDevicePolishError.contextWindowExceeded)
        ])
        let minimalContent = try DictationClaudeWire.content(.init(
            localText: PasteText("Hello.")!, correctSpellings: [], appName: "Slack", precedingText: nil
        ))
        let failed = await send(DictationOnDeviceChild(model: alwaysTooLong), minimalContent)
        XCTAssertThrowsError(try failed.get()) { XCTAssertEqual(DictationPolishFailure($0), .tooLong) }
        XCTAssertEqual(alwaysTooLong.calls.count, 1)
    }

    func testBlankOrOversizedReplyIsMalformedAndErrorsMapToPolishFailure() async throws {
        let content = try DictationClaudeWire.content(.init(
            localText: PasteText("Hello.")!, correctSpellings: [], appName: "Notes", precedingText: nil
        ))
        for badReply in [" \n", String(repeating: "a", count: 65_537)] {
            let result = await send(DictationOnDeviceChild(model: FakeOnDevicePolisher(results: [.success(badReply)])), content)
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? DictationClaudeFailure, .malformed) }
        }
        for (error, expected): (OnDevicePolishError, DictationPolishFailure) in [
            (.unavailable, .notReady),
            (.contextWindowExceeded, .tooLong),
            (.refused, .onDeviceRefused),
            (.unsupportedLanguage, .onDeviceUnsupportedLanguage),
            (.failed, .onDeviceFailed)
        ] {
            let result = await send(DictationOnDeviceChild(model: FakeOnDevicePolisher(results: [.failure(error)])), content)
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual(DictationPolishFailure($0), expected) }
        }
    }

    func testRetireCancelsInFlightRequestAndDeliversNothing() async throws {
        let model = FakeOnDevicePolisher()
        model.hang()
        let child = DictationOnDeviceChild(model: model)
        let content = try DictationClaudeWire.content(.init(
            localText: PasteText("Hello.")!, correctSpellings: [], appName: "Notes", precedingText: nil
        ))
        var received = false
        child.send(content) { _ in received = true }
        await model.waitForCall()

        await retire(child)

        XCTAssertTrue(model.isCancelled)
        XCTAssertFalse(received)
    }

    func testPolisherFallsBackToUnpolishedWhenOnDeviceModelBecomesUnavailableOrChangesLineBreaks() async {
        let model = FakeOnDevicePolisher(isAvailable: true, results: [.success("First line. Second line.")])
        let polisher = DictationPolisher(launch: { DictationOnDeviceChild(model: model) },
                                         schedule: { _, _ in {} },
                                         tool: { .appleOnDevice })
        await polisher.prepare()

        // Changing line breaks is rejected by DictationText.accept.
        let multiline = DictationPolishRequest(
            localText: PasteText("First line.\nSecond line.")!,
            correctSpellings: [], appName: "Notes", precedingText: nil
        )
        let rejected = await polisher.polish(multiline)
        if case .unavailable(.rejected) = rejected {} else { XCTFail("Expected .unavailable(.rejected), got \(rejected)") }

        // Model turns unavailable before the next dictation.
        model.setAvailable(false)
        await polisher.prepare()
        let unavailable = await polisher.polish(DictationPolishRequest(
            localText: PasteText("Hello.")!, correctSpellings: [], appName: "Notes", precedingText: nil
        ))
        if case .unavailable(.notReady) = unavailable {} else { XCTFail("Expected .unavailable(.notReady), got \(unavailable)") }
    }

    func testPolisherTrimsOversizedKnownWordsListBeforeWireLimit() async throws {
        // Exceeds DictationClaudeWire's 131 KiB limit if untrimmed, so prepareContent must trim first.
        let hugeSpellings = (1...8_000).map { "CustomProductName\($0)" }
        let model = FakeOnDevicePolisher(isAvailable: true, contextSize: 4096, results: [.success("Hello Konvio.")])
        let polisher = DictationPolisher(launch: { DictationOnDeviceChild(model: model) },
                                         schedule: { _, _ in {} },
                                         tool: { .appleOnDevice })
        await polisher.prepare()

        let result = await polisher.polish(DictationPolishRequest(
            localText: PasteText("Hello Konvio.")!,
            correctSpellings: hugeSpellings,
            appName: "Slack",
            precedingText: "Previous message"
        ))
        guard case .polished(let text) = result else {
            return XCTFail("Expected polished result after trimming huge spellings list, got \(result)")
        }
        XCTAssertEqual(text.value, "Hello Konvio.")
        let sent = try decodeFields(try XCTUnwrap(model.calls.first?.prompt))
        XCTAssertNil(sent.cursor_prefix_context_data)
        XCTAssertLessThan(sent.correct_spellings_data.count, hugeSpellings.count)
        XCTAssertGreaterThan(sent.correct_spellings_data.count, 0)
    }
}
