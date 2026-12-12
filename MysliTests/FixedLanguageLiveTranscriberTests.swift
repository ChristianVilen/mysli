import os
import XCTest
@testable import Mysli

final class FixedLanguageLiveTranscriberTests: XCTestCase {
    private let finnish = Locale(identifier: "fi")
    private let systemAudio: [MeetingTrack: AsyncStream<WrittenAudio>] = [.system: AsyncStream { $0.finish() }]

    func testAppleRunsWhenItsModelIsInstalledAndWhisperIsNeverAsked() async {
        let apple = ScriptedApple(updates: [.started, said("Hei", by: "Apple")])
        let whisper = ScriptedWhisper(updates: [.started])
        let sut = FixedLanguageLiveTranscriber(apple: apple, whisper: whisper, appleHasModel: { _ in true })

        let updates = await collect(sut.updates(locale: finnish, audio: systemAudio))

        XCTAssertEqual(updates, [.started, said("Hei", by: "Apple")])
        XCTAssertEqual(apple.starts, [[.system]])
        XCTAssertEqual(whisper.starts, [])
    }

    func testWhisperRunsWithTheLanguagePinnedWhenAppleHasNoModelAndNoPhraseKeepsALanguageCode() async {
        let apple = ScriptedApple(updates: [.unavailable("No Apple model")])
        let whisper = ScriptedWhisper(updates: [.started, said("Hei", by: "Whisper", languageCode: "fi")])
        let sut = FixedLanguageLiveTranscriber(apple: apple, whisper: whisper, appleHasModel: { _ in false })

        let updates = await collect(sut.updates(locale: finnish, audio: systemAudio))

        XCTAssertEqual(updates, [.started, said("Hei", by: "Whisper")])
        XCTAssertEqual(whisper.starts, [[.system]])
        XCTAssertEqual(whisper.overrides, ["fi"])
        XCTAssertEqual(apple.starts, [])
    }

    func testAppleGivesItsOwnReasonWhenItHasNoModelAndWhisperDoesNotKnowTheLanguage() async {
        let apple = ScriptedApple(updates: [.unavailable("No Apple model")])
        let whisper = ScriptedWhisper(updates: [.started])
        let sut = FixedLanguageLiveTranscriber(apple: apple, whisper: whisper, appleHasModel: { _ in false })

        let updates = await collect(sut.updates(locale: Locale(identifier: "eo"), audio: systemAudio))

        XCTAssertEqual(updates, [.unavailable("No Apple model")])
        XCTAssertEqual(apple.starts, [[.system]])
        XCTAssertEqual(whisper.starts, [])
    }

    func testReportsWhetherAppleOrWhisperRuns() async {
        func engineFor(locale: Locale, appleHasModel: Bool) async -> [LiveEngine] {
            let reported = OSAllocatedUnfairLock(initialState: [LiveEngine]())
            let sut = FixedLanguageLiveTranscriber(apple: ScriptedApple(updates: [.started]),
                                                   whisper: ScriptedWhisper(updates: [.started]),
                                                   appleHasModel: { _ in appleHasModel })
            _ = await collect(sut.updates(locale: locale, audio: systemAudio) { engine in
                reported.withLock { $0.append(engine) }
            })
            return reported.withLock { $0 }
        }

        let appleInstalled = await engineFor(locale: finnish, appleHasModel: true)
        let whisperFallback = await engineFor(locale: finnish, appleHasModel: false)
        let unknownToWhisper = await engineFor(locale: Locale(identifier: "eo"), appleHasModel: false)

        XCTAssertEqual(appleInstalled, [.apple])
        XCTAssertEqual(whisperFallback, [.whisper])
        XCTAssertEqual(unknownToWhisper, [.apple])
    }

    func testWhenTheReaderStopsTheInnerStreamIsCancelled() async {
        let innerCancelled = expectation(description: "the Whisper stream lost its reader")
        let whisper = ScriptedWhisper(updates: [.started], staysOpen: true, onCancel: { innerCancelled.fulfill() })
        let sut = FixedLanguageLiveTranscriber(apple: ScriptedApple(updates: []), whisper: whisper,
                                               appleHasModel: { _ in false })
        let started = expectation(description: "the first update arrived")
        let updates = sut.updates(locale: finnish, audio: systemAudio)
        let reader = Task {
            for await _ in updates { started.fulfill() }
        }

        await fulfillment(of: [started], timeout: 1)
        reader.cancel()
        await fulfillment(of: [innerCancelled], timeout: 1)
    }
}

private func said(_ text: String, by engine: String, languageCode: String? = nil) -> LiveUpdate {
    .result(LiveResult(track: .system, start: 0, end: 1,
                       phrases: [TranscriptSegment(start: 0, end: 1, text: "\(engine): \(text)",
                                                   languageCode: languageCode)],
                       isFinal: true, finalizedThrough: 1))
}

private func collect(_ stream: AsyncStream<LiveUpdate>) async -> [LiveUpdate] {
    var all: [LiveUpdate] = []
    for await update in stream { all.append(update) }
    return all
}

/// A stream that already holds `updates` and calls `onCancel` when its reader goes away.
private func scripted(_ updates: [LiveUpdate], onCancel: @escaping @Sendable () -> Void = {})
    -> (AsyncStream<LiveUpdate>, AsyncStream<LiveUpdate>.Continuation) {
    let (stream, continuation) = AsyncStream.makeStream(of: LiveUpdate.self)
    continuation.onTermination = { if case .cancelled = $0 { onCancel() } }
    for update in updates { continuation.yield(update) }
    return (stream, continuation)
}

private final class ScriptedApple: LiveTranscribing, @unchecked Sendable {
    private let script: [LiveUpdate]
    private let started = OSAllocatedUnfairLock(initialState: [Set<MeetingTrack>]())

    /// The tracks of each start.
    var starts: [Set<MeetingTrack>] { started.withLock { $0 } }

    init(updates: [LiveUpdate]) { script = updates }

    func updates(locale: Locale, audio: [MeetingTrack: AsyncStream<WrittenAudio>]) -> AsyncStream<LiveUpdate> {
        started.withLock { $0.append(Set(audio.keys)) }
        let (stream, continuation) = scripted(script)
        continuation.finish()
        return stream
    }
}

private final class ScriptedWhisper: AutomaticLiveTranscribing, @unchecked Sendable {
    private struct Start {
        let tracks: Set<MeetingTrack>
        let languageOverride: @Sendable () -> String?
    }

    private let script: [LiveUpdate]
    private let staysOpen: Bool
    private let onCancel: @Sendable () -> Void
    private let started = OSAllocatedUnfairLock(initialState: [Start]())
    /// Keeps a stream that stays open from ending when `updates` returns.
    private let open = OSAllocatedUnfairLock(initialState: [AsyncStream<LiveUpdate>.Continuation]())

    /// The tracks of each start.
    var starts: [Set<MeetingTrack>] { started.withLock { $0.map(\.tracks) } }
    /// What the language override of each start returns now.
    var overrides: [String?] { started.withLock { $0.map { $0.languageOverride() } } }

    init(updates: [LiveUpdate], staysOpen: Bool = false, onCancel: @escaping @Sendable () -> Void = {}) {
        script = updates
        self.staysOpen = staysOpen
        self.onCancel = onCancel
    }

    func updates(audio: [MeetingTrack: AsyncStream<WrittenAudio>],
                 languageOverride: @escaping @Sendable () -> String?) -> AsyncStream<LiveUpdate> {
        started.withLock { $0.append(Start(tracks: Set(audio.keys), languageOverride: languageOverride)) }
        let (stream, continuation) = scripted(script, onCancel: onCancel)
        if staysOpen {
            open.withLock { $0.append(continuation) }
        } else {
            continuation.finish()
        }
        return stream
    }
}
