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

enum DictationLanguage: Equatable, Hashable, Sendable {
    case automatic
    case language(String)

    /// Stored in UserDefaults under `"dictationLanguage"`.
    var rawValue: String {
        switch self {
        case .automatic: "auto"
        case .language(let code): code
        }
    }

    init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "auto" {
            self = .automatic
        } else {
            self = .language(trimmed)
        }
    }

    /// Nil tells Whisper to auto-detect the language.
    var whisperCode: String? {
        switch self {
        case .automatic: nil
        case .language(let code): code
        }
    }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .language(let code): Self.displayName(for: code)
        }
    }

    static func displayName(for code: String) -> String {
        WhisperLanguages.displayName(for: code)
    }
}

/// The raw value is stored in Settings under `"dictationPolishTool"`.
enum DictationPolishTool: String, CaseIterable, Sendable {
    case claudeAPI = "claude-api"
    case geminiAPI = "gemini-api"
    case claudeCode = "claude"
    case appleOnDevice = "apple-on-device"
    case localOnly = "local"

    var title: String {
        switch self {
        case .claudeAPI: LLMProvider.anthropic.title
        case .geminiAPI: LLMProvider.google.title
        case .claudeCode: SummaryCLI.claude.title
        case .appleOnDevice: "Apple on-device"
        case .localOnly: "Local only"
        }
    }

    var provider: LLMProvider? {
        switch self {
        case .claudeAPI: .anthropic
        case .geminiAPI: .google
        case .claudeCode, .appleOnDevice, .localOnly: nil
        }
    }

    var cli: SummaryCLI? {
        switch self {
        case .claudeCode: .claude
        case .claudeAPI, .geminiAPI, .appleOnDevice, .localOnly: nil
        }
    }

    /// A stored choice always wins, also when a key is saved or removed. Without one: the Claude API when
    /// an Anthropic key is saved, else Claude Code (decided by the user, 2026-12-11).
    static func inEffect(chosen: DictationPolishTool?, hasAnthropicKey: Bool) -> DictationPolishTool {
        chosen ?? (hasAnthropicKey ? .claudeAPI : .claudeCode)
    }

    func isOffered(onDeviceAvailable: Bool) -> Bool {
        switch self {
        case .claudeAPI, .geminiAPI, .claudeCode, .localOnly: true
        case .appleOnDevice: onDeviceAvailable
        }
    }
}

extension Settings {
    /// Reads the key state that `APIKeys` holds in memory, never the Keychain.
    @MainActor
    func dictationPolishToolInEffect(keys: APIKeys) -> DictationPolishTool {
        .inEffect(chosen: dictationPolishTool, hasAnthropicKey: keys.saved.contains(.anthropic))
    }
}

enum DictationSpeechResult: Sendable {
    case noSpeech
    case text(String, languageCode: String? = "en")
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
    let isEnglish: Bool

    init(localText: PasteText, correctSpellings: [String], appName: String, precedingText: String?, isEnglish: Bool = true) {
        self.localText = localText
        self.correctSpellings = correctSpellings
        self.appName = appName
        self.precedingText = precedingText
        self.isEnglish = isEnglish
    }
}

enum DictationPolishResult: Sendable {
    case polished(PasteText)
    case unavailable(DictationPolishFailure)
}

/// A fixed text for each reason, never dictation or provider output, so a log can show it.
enum DictationPolishFailure: Equatable, Sendable, PublicLogValue {
    case notInstalled
    case notLoggedIn
    case couldNotStart
    case notReady
    case ended
    case unreadable
    case rejected
    case tooLong
    case timedOut
    case cancelled
    case keyRejected(LLMProvider)
    case apiLimited
    case apiUnavailable
    case apiUnreachable
    case apiRequestRejected
    case apiRefused
    case onDeviceUnsupportedLanguage
    case onDeviceRefused
    case onDeviceFailed

    var description: String {
        switch self {
        case .notInstalled: "claude not installed"
        case .notLoggedIn: "claude not logged in"
        case .couldNotStart: "claude could not start"
        case .notReady: "polish tool not ready"
        case .ended: "claude ended"
        case .unreadable: "polish reply unreadable"
        case .rejected: "polish reply rejected"
        case .tooLong: "text too long"
        case .timedOut: "timed out"
        case .cancelled: "cancelled"
        case .keyRejected(let provider): "\(provider.title) key rejected"
        case .apiLimited: "api rate or credit limit"
        case .apiUnavailable: "api not available"
        case .apiUnreachable: "api not reachable"
        case .apiRequestRejected: "api request rejected"
        case .apiRefused: "api declined"
        case .onDeviceUnsupportedLanguage: "on-device model language unsupported"
        case .onDeviceRefused: "on-device model declined"
        case .onDeviceFailed: "on-device model failed"
        }
    }
}

enum DictationKeyEvent: Equatable {
    case pressed, released, cancelled
    /// The input ended. The owner must start it again.
    case unavailable
    /// The keys do not work now. The input stays started and sends `resumed` when they work again.
    case paused, resumed
}

@MainActor
protocol DictationKeyInput: AnyObject {
    func start(_ receive: @escaping @MainActor (DictationKeyEvent) -> Void) throws
    func setCancellable(_ cancellable: Bool) throws
    /// Sends no event after it returns, not even a cancel for a held key. The caller cancels its own work.
    func stop()
}

@MainActor
protocol DictationCapturing: AnyObject {
    /// `started` runs once, at the first sound buffer. A Bluetooth microphone can need more than a second for it.
    func begin(started: @escaping @MainActor () -> Void,
               level: @escaping @MainActor (Float) -> Void,
               failed: @escaping @MainActor (DictationCaptureFailure) -> Void) throws -> any DictationCapture
}

enum DictationCaptureFailure: String, Error, PublicLogValue {
    case permission, device, conversion
    var description: String { rawValue }
}

@MainActor
protocol DictationCapture: AnyObject {
    /// The microphone that this capture opens. Nil when the Mac has no input device.
    var microphone: MicrophoneDevice? { get }
    /// The name of the microphone that this capture opens. Nil when the Mac has no input device.
    var microphoneName: String? { get }
    /// Closes sample admission synchronously, including while startup is pending.
    func seal()
    /// Discards audio and prevents pending startup from reopening admission.
    func cancel()
    func audio() async throws -> DictationAudio
}

extension DictationCapture {
    var microphoneName: String? { microphone?.name }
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
    /// The key is held, but the microphone gives no sound yet.
    case startingMicrophone
    case listening(level: Float, warning: Bool, microphone: String?)
    case noSpeech(microphone: String?, canSwitchMicrophone: Bool = false)
    case microphoneSwitched(String)
    case transcribing, polishing, pasted, unpolished
    /// The key went down again while the last dictation is still in work, so nothing records.
    case stillWorking
    case error(DictationProblem)
    case keyRejected(LLMProvider)
    /// Nothing was pasted. The text is the last dictation, and `inHistory` tells whether Clipboard History has it too.
    case notPasted(DictationPasteBlock, inHistory: Bool)
}

/// Why nothing was pasted. A log can show the case name.
enum DictationPasteBlock: String, CaseIterable, PublicLogValue {
    /// The app or the field that had focus at key release lost it.
    case focusChanged
    case accessibilityOff
    /// The old clipboard has content that Mysli cannot read, so a paste would lose it.
    case clipboardUnreadable
    case failed

    /// Nil when the text was pasted and only the old clipboard did not come back.
    init?(_ error: Error) {
        switch error {
        case DictationPasteError.restore: return nil
        case DictationPasteError.snapshot: self = .clipboardUnreadable
        case CGEventKeystrokeSender.Failure.notAllowed: self = .accessibilityOff
        default: self = .failed
        }
    }

    var description: String { rawValue }

    func message(inHistory: Bool) -> String {
        let reason: String
        switch self {
        case .focusChanged, .failed:
            return inHistory ? "Not pasted: saved in Clipboard History" : "Not pasted: see Last Dictation on Home"
        // `MysliPermission.accessibility.title` does not fit: from macOS 27.3 it is System & App Protection Override.
        case .accessibilityOff: reason = "no permission to paste"
        // "the clipboard cannot be read" does not fit in the pill.
        case .clipboardUnreadable: reason = "clipboard not readable"
        }
        return "Not pasted: \(reason). \(Self.place(inHistory: inHistory))"
    }

    func accessibilityLabel(inHistory: Bool) -> String {
        let reason = switch self {
        case .focusChanged: "the focus changed"
        case .accessibilityOff: "\(Bundle.main.appName) has no permission to paste"
        case .clipboardUnreadable: "the clipboard cannot be read"
        case .failed: "the paste failed"
        }
        return "Dictation not pasted because \(reason). \(Self.place(inHistory: inHistory))"
    }

    private static func place(inHistory: Bool) -> String {
        inHistory ? "Saved in Clipboard History" : "See Last Dictation on Home"
    }
}

/// Why a dictation failed. A log can show the case name.
enum DictationProblem: String, CaseIterable, PublicLogValue {
    case microphonePermission, microphone, shortcut, speechModel, transcription
    /// The text was pasted, but the old clipboard did not come back.
    case clipboardNotRestored

    init(_ failure: DictationCaptureFailure) {
        self = failure == .permission ? .microphonePermission : .microphone
    }

    var description: String { rawValue }

    var message: String {
        switch self {
        case .microphonePermission: "\(Bundle.main.appName) has no access to the microphone"
        case .microphone: "The microphone does not work"
        case .shortcut: "The dictation key is not available"
        case .speechModel: "The speech model did not load. Hold the key to try again"
        case .transcription: "The speech could not be turned into text"
        case .clipboardNotRestored: "Pasted, but the old clipboard is lost"
        }
    }
}
