import Foundation

/// Runs the work on the main actor after the delay in seconds. The returned closure cancels it.
typealias DictationSchedule = (Double, @escaping @MainActor () -> Void) -> () -> Void

enum DictationTimer {
    static func schedule(_ delay: Double, _ work: @escaping @MainActor () -> Void) -> () -> Void {
        let task = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            work()
        }
        return { task.cancel() }
    }
}

struct PasteText: Equatable, Sendable {
    let value: String

    init?(_ text: String) {
        guard !Self.containsUnsafeControls(text) else { return nil }
        let value = String(text.map { character in
            if character == "\n" { return character }
            let whitespaceControl = character.unicodeScalars.contains {
                $0.properties.generalCategory == .control && $0.properties.isWhitespace
            }
            return character.isNewline || whitespaceControl ? " " : character
        })
            .trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        self.value = value
    }

    static func containsUnsafeControls(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control && !$0.properties.isWhitespace }
    }
}

struct DictationAudio: Sendable {
    /// Mono samples at 16 kHz. The capture adapter owns conversion.
    let samples: [Float]
    let evidence: AcousticEvidence
    var seconds: Double { Double(samples.count) / 16_000 }

    struct AcousticEvidence: Sendable {
        let voicedSeconds: Double
        let peak: Float
    }
}

enum DictationSpeechResult: Sendable {
    case noSpeech
    case text(String)
}

enum DictationPreparation: Sendable {
    case final(PasteText)
    case polish(DictationPolishRequest)
}

struct DictationPolishRequest: Sendable {
    let localText: PasteText
    let correctSpellings: [String]
    let appName: String
    let precedingText: String?
}

enum DictationPolishResult: Sendable {
    case polished(PasteText)
    case unavailable(DictationPolishFailure)
}

/// A fixed text for each reason, never dictation or Claude output, so a log can show it.
enum DictationPolishFailure: String, Sendable, PublicLogValue {
    case notInstalled = "claude not installed"
    case notLoggedIn = "claude not logged in"
    case couldNotStart = "claude could not start"
    case notReady = "claude not ready"
    case ended = "claude ended"
    case unreadable = "claude reply unreadable"
    case rejected = "claude reply rejected"
    case tooLong = "text too long"
    case timedOut = "timed out"
    case cancelled = "cancelled"
    case keyRejected = "api key rejected"
    case apiLimited = "api rate or credit limit"
    case apiUnavailable = "api not available"
    case apiUnreachable = "api not reachable"
    case apiRequestRejected = "api request rejected"
    case apiRefused = "api declined"

    var description: String { rawValue }
}

enum DictationKeyEvent: Equatable { case pressed, released, cancelled, unavailable }

@MainActor
protocol DictationKeyInput: AnyObject {
    func start(_ receive: @escaping @MainActor (DictationKeyEvent) -> Void) throws
    func setCancellable(_ cancellable: Bool) throws
    /// Sends no event after it returns, not even a cancel for a held key. The caller cancels its own work.
    func stop()
}

@MainActor
protocol DictationCapturing: AnyObject {
    func begin(level: @escaping @MainActor (Float) -> Void,
               failed: @escaping @MainActor (DictationCaptureFailure) -> Void) throws -> any DictationCapture
}

enum DictationCaptureFailure: Error { case permission, device, conversion }

@MainActor
protocol DictationCapture: AnyObject {
    /// The name of the microphone that this capture opens. Nil when the Mac has no input device.
    var microphoneName: String? { get }
    /// Closes sample admission synchronously, including while startup is pending.
    func seal()
    /// Discards audio and prevents pending startup from reopening admission.
    func cancel()
    func audio() async throws -> DictationAudio
}

@MainActor
protocol DictationSpeechPreparing: AnyObject {
    /// `downloading` tells when the speech model download starts (true) and ends (false). Also a wait for
    /// a download that another part of Mysli started counts.
    func prepare(downloading: @escaping @MainActor (Bool) -> Void) async throws -> any DictationSpeechSession
}

@MainActor
protocol DictationSpeechSession: AnyObject {
    func transcribe(_ audio: DictationAudio) async throws -> DictationSpeechResult
    /// Idempotent. In-flight transcription retains its own resource until it ends.
    func release()
}

@MainActor
protocol DictationPolishing: AnyObject {
    func prepare() async
    func polish(_ request: DictationPolishRequest) async -> DictationPolishResult
    /// Invalidates pending preparation as well as the active request.
    func stop()
}

@MainActor
protocol DictationPasting: AnyObject {
    /// True while a paste runs or waits, until its clipboard cleanup ends.
    var isBusy: Bool { get }
    /// Returns only after clipboard cleanup, including when cancelled or failed.
    func paste(_ text: PasteText) async throws
    func whenIdle() async
}

struct LastDictation: Equatable {
    let heardText: String
    let selectedText: PasteText
}

enum DictationPresentation: Equatable {
    /// The speech model downloads or loads. The pill stays hidden until the key is held.
    case loading
    /// The key is held while the speech model downloads or loads. Nothing records.
    case downloadingModel, preparingModel
    case disabled, idle
    case listening(level: Float, warning: Bool, microphone: String?)
    case noSpeech(microphone: String?)
    case transcribing, polishing, unpolished, error
    case keyRejected
    /// The app or the field that had focus at key release lost it, so nothing was pasted.
    case focusChanged
}
