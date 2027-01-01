import Foundation

/// Target language for generated meeting notes, stored in Settings under `"summaryLanguage"`.
enum SummaryLanguage: Equatable, Hashable, Sendable {
    case matchTranscript
    case code(String)

    var rawValue: String {
        switch self {
        case .matchTranscript: "match"
        case .code(let code): code
        }
    }

    init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "match" {
            self = .matchTranscript
        } else if WhisperKitTranscriber.supportedLanguageCodes.contains(trimmed) {
            self = .code(trimmed)
        } else {
            self = .matchTranscript
        }
    }

    var displayName: String {
        switch self {
        case .matchTranscript: "Match transcript"
        case .code(let code): WhisperLanguages.displayName(for: code)
        }
    }

    var promptInstruction: String {
        switch self {
        case .matchTranscript:
            """
            Write the notes in the language of the transcript, and keep the Markdown section headings in English. \
            If the transcript uses multiple languages, write the notes in the primary language (or in English if no \
            single language dominates), add a brief sentence at the end of "## Summary" stating which languages were \
            spoken and translated, and mark specific translated points or quotes with a short inline note such as \
            "(spoken in Finnish)".
            """
        case .code:
            """
            Write the notes in \(displayName), and keep the Markdown section headings in English. \
            If the transcript (or part of it) was spoken in another language, translate those points into \(displayName), \
            add a brief sentence at the end of "## Summary" stating which language(s) were spoken and translated to \
            \(displayName), and mark specific translated points or quotes with a short inline note such as \
            "(spoken in Finnish)".
            """
        }
    }
}

enum SummaryTier: Equatable, Sendable {
    case meeting
    case background
}

/// The raw value is stored in Settings.
enum SummaryStyle: String, CaseIterable, Equatable, Sendable {
    case automatic
    case standard
    case brief
    case oneOnOne = "one-on-one"
    case talk

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .standard: "Standard"
        case .brief: "Brief / Slack"
        case .oneOnOne: "1:1"
        case .talk: "Talk / Notes"
        }
    }

    /// The last section of `formatInstructions` that a finished summary always has. The sections after
    /// it can be left out. Keep in step with `formatInstructions`.
    var lastRequiredSection: String {
        switch self {
        case .automatic: "Summary"
        case .standard: "Key points"
        case .brief: "Highlights"
        case .oneOnOne: "Topics discussed"
        case .talk: "Key takeaways"
        }
    }

    var formatInstructions: String {
        switch self {
        case .automatic:
            """
            Write Markdown in Mysli's house style: start with "## Executive summary" (one to three crisp bottom-line \
            TL;DR bullets covering the outcome, key decision, or main takeaway), then "## Summary" (a concise two to \
            five sentence narrative overview adding context without repeating the TL;DR verbatim), then plain English \
            "##" section headings and scannable bullet lists. Choose the section structure that best fits the call \
            (for example: standup or status sync, talk/webinar/demo, 1:1, or decision/vendor/planning call) using \
            clear headings such as "## Decisions", "## Action items", "## Key points", "## Takeaways", "## Updates", \
            "## Blockers", or "## Open questions". Omit sections that do not apply rather than writing empty placeholders.
            """
        case .standard:
            """
            Write Markdown with exactly these sections:
            ## Executive summary
            One to three crisp bottom-line TL;DR bullets.
            ## Summary
            Three to five sentences giving fuller context without repeating the TL;DR verbatim.
            ## Decisions
            A bullet list. Write "None recorded." if there are none.
            ## Action items
            A checklist. Write "None recorded." if there are none.
            ## Key points
            A bullet list.
            """
        case .brief:
            """
            Write a short, scannable Slack-ready update in Markdown:
            ## Summary
            One to three crisp sentences.
            ## Highlights
            At most five short bullets covering the main updates or decisions.
            ## Action items
            A checklist. Omit this section if there are no action items.
            Keep it brief and omit filler or minor back-and-forth.
            """
        case .oneOnOne:
            """
            Write 1:1 meeting notes in Markdown:
            ## Executive summary
            One to two crisp bottom-line TL;DR bullets.
            ## Summary
            Two to three sentences giving context without repeating the TL;DR verbatim.
            ## Topics discussed
            Concise bullets grouped by theme, including updates, feedback, or concerns.
            ## Action items
            A checklist. Omit this section if there are no action items.
            ## Open questions
            A bullet list of unresolved items or topics to revisit. Omit this section if there are none.
            """
        case .talk:
            """
            Write talk or presentation notes in Markdown:
            ## Executive summary
            One to two crisp TL;DR bullets capturing the core takeaway.
            ## Summary
            Two to four sentences capturing the main thesis and scope without repeating the TL;DR verbatim.
            ## Key takeaways
            Scannable bullets of the main ideas.
            ## Notable details
            Specific facts, examples, or caveats from the talk. Omit this section if there are none.
            ## Follow-ups
            A checklist. Omit this section if there are no explicit follow-ups.
            """
        }
    }
}

/// The raw value is stored in Settings.
enum SummaryTool: String, CaseIterable, Sendable {
    case automatic
    case antigravity = "agy"
    case claude = "claude"
    case claudeAPI = "claude-api"
    case geminiAPI = "gemini-api"
    case compatible = "openai-compatible"
    case ollama = "ollama"
    case appleOnDevice = "apple-on-device"

    /// Explicit provider/CLI/on-device choices in user-facing order (excluding Automatic).
    static let explicitChoices: [SummaryTool] = [.claudeAPI, .geminiAPI, .compatible, .claude, .antigravity, .ollama, .appleOnDevice]

    func isOffered(onDeviceAvailable: Bool) -> Bool {
        switch self {
        case .automatic, .antigravity, .claude, .claudeAPI, .geminiAPI, .compatible, .ollama: true
        case .appleOnDevice: onDeviceAvailable
        }
    }

    /// The matching dictation polish tool when this solution also polishes dictation, or nil when dictation is separate.
    var matchingPolishTool: DictationPolishTool? {
        switch self {
        case .claudeAPI: .claudeAPI
        case .geminiAPI: .geminiAPI
        case .claude: .claudeCode
        case .appleOnDevice: .appleOnDevice
        case .antigravity, .ollama, .compatible, .automatic: nil
        }
    }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .antigravity: SummaryCLI.antigravity.title
        case .claude: SummaryCLI.claude.title
        case .claudeAPI: LLMProvider.anthropic.title
        case .geminiAPI: LLMProvider.google.title
        case .compatible: LLMProvider.compatible.title
        case .ollama: "Ollama"
        case .appleOnDevice: "Apple on-device"
        }
    }

    /// In the order that Mysli tries them. An API, Ollama, or on-device tool has none.
    var clis: [SummaryCLI] {
        switch self {
        case .automatic: [.antigravity, .claude]
        case .antigravity: [.antigravity]
        case .claude: [.claude]
        case .claudeAPI, .geminiAPI, .compatible, .ollama, .appleOnDevice: []
        }
    }

    var provider: LLMProvider? {
        switch self {
        case .claudeAPI: .anthropic
        case .geminiAPI: .google
        case .compatible: .compatible
        case .automatic, .antigravity, .claude, .ollama, .appleOnDevice: nil
        }
    }

    /// In the order that Mysli tries them. An API, Ollama, or on-device tool has only itself, and Automatic
    /// has only CLIs: a transcript never goes to a tool that the user did not select. `ollama` has no
    /// default, so that no caller sends a job to another port or model than the chosen one.
    func engines(model: (LLMProvider) -> LLMModel, ollama: OllamaChoice) -> [SummaryEngine] {
        if self == .appleOnDevice { return [.appleOnDevice] }
        if self == .ollama { return [.ollama(ollama)] }
        if let provider { return [.api(model(provider))] }
        return clis.map { .cli($0) }
    }

    func backgroundEngines(model: (LLMProvider) -> LLMModel, ollama: OllamaChoice) -> [SummaryEngine] {
        if self == .appleOnDevice { return [.appleOnDevice] }
        if self == .ollama { return [.ollama(ollama)] }
        if let provider { return [.api(model(provider), tier: .background)] }
        return clis.flatMap { cli -> [SummaryEngine] in
            switch cli {
            case .antigravity: [.cli(.antigravity, tier: .background), .cli(.antigravity, tier: .meeting)]
            case .claude: [.cli(.claude, tier: .background)]
            }
        }
    }

    func backgroundToolSummary(ollama: OllamaChoice) -> String {
        switch self {
        case .automatic:
            let labels = clis.map { SummaryEngine.cli($0, tier: .background).backgroundTitle }
            return "Automatic (\(labels.joined(separator: ", fallback ")))"
        case .antigravity, .claude:
            return SummaryEngine.cli(clis[0], tier: .background).backgroundTitle
        case .claudeAPI:
            return SummaryEngine.api(.backgroundDefault(for: .anthropic), tier: .background).backgroundTitle
        case .geminiAPI:
            return SummaryEngine.api(.backgroundDefault(for: .google), tier: .background).backgroundTitle
        case .compatible: return title
        case .ollama:
            return ollama.inWords
        case .appleOnDevice:
            return "Apple on-device (not supported for generation)"
        }
    }
}

enum SummaryEngine: Equatable, Sendable {
    case cli(SummaryCLI, tier: SummaryTier = .meeting)
    case api(LLMModel, tier: SummaryTier = .meeting)
    case ollama(OllamaChoice)
    case appleOnDevice

    /// Never meeting content, so a log can show it.
    var name: String {
        switch self {
        case .cli(let cli, _): cli.rawValue
        case .api(let model, _): model.provider.title
        case .ollama: SummaryTool.ollama.title
        case .appleOnDevice: SummaryTool.appleOnDevice.title
        }
    }

    /// The tool and its model, for a public log. The user can give an Ollama model any name, so it stays out.
    var logLabel: String {
        switch self {
        case .cli(let cli, let tier): "\(name) \(cli.tierLabel(tier))"
        case .api(let model, _): "\(name) \(model.id)"
        case .ollama, .appleOnDevice: name
        }
    }

    var title: String {
        switch self {
        case .cli(let cli, _): cli.title
        case .api, .ollama, .appleOnDevice: name
        }
    }

    var backgroundTitle: String {
        switch self {
        case .cli(let cli, let tier): "\(cli.title) · \(cli.tierLabel(tier))"
        case .api(let model, .background) where model.provider == .anthropic: "\(model.provider.title) (high effort)"
        case .api, .ollama, .appleOnDevice: name
        }
    }

    /// Nil for Ollama, because `OllamaError` has the first step for each of its failures.
    var setUpHint: String? {
        switch self {
        case .cli(let cli, _): cli.setUpHint
        case .api: "Add one in \(SettingsPage.ai.settingsPath)."
        case .ollama: nil
        case .appleOnDevice: "Turn on Apple Intelligence in System Settings, or choose another summary tool in \(SettingsPage.ai.settingsPath)."
        }
    }

    var noSummary: String {
        switch self {
        case .cli: "\(name) exited without writing a summary"
        case .api: "\(name) sent no summary"
        case .ollama, .appleOnDevice: "\(name) returned no summary"
        }
    }
}

enum SummaryCLI: String, CaseIterable {
    case antigravity = "agy"
    case claude = "claude"

    var productName: String {
        switch self {
        case .antigravity: "Antigravity"
        case .claude: "Claude Code"
        }
    }

    var title: String { "\(productName) (\(rawValue))" }

    private var installPage: String? {
        switch self {
        case .antigravity: nil
        case .claude: "https://claude.com/claude-code"
        }
    }

    var installSource: String { installPage.map { "\(productName) from \($0)" } ?? productName }

    var setUpHint: String {
        "Install it\(installPage.map { " from \($0)" } ?? ""), then open Terminal, run \(rawValue) once, and log in."
    }

    static func isExecutable(_ path: String) -> Bool { FileManager.default.isExecutableFile(atPath: path) }

    func candidatePaths(home: URL) -> [String] {
        Self.userToolDirectories(home: home).map { "\($0)/\(rawValue)" }
    }

    /// The fixed folders first, then the path that the login shell gave.
    func installedPath(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                       isExecutable: (String) -> Bool = SummaryCLI.isExecutable,
                       shellPath: (SummaryCLI) -> String? = ShellToolPaths.shared.path(for:)) -> String? {
        if let path = candidatePaths(home: home).first(where: isExecutable) { return path }
        return shellPath(self).flatMap { isExecutable($0) ? $0 : nil }
    }

    /// The reason in a login or usage-limit message of claude, or nil for any other text. Measured with
    /// claude 2.1.327 and an empty CLAUDE_CONFIG_DIR: exit status 1, an empty stderr, and "Not logged
    /// in · Please run /login" on stdout. The other texts are in the claude 2.1.355 binary. A long text
    /// is not a message: an answer can quote these words. agy has no known texts.
    func accountFailure(in output: String) -> SummaryFailure.Reason? {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard self == .claude, text.count <= 500 else { return nil }
        if text.hasPrefix("Not logged in") || text.localizedCaseInsensitiveContains("please run /login") { return .notLoggedIn }
        let usageLimit = /(?:hit|reached) your [^\n]{0,40}limit|(?:usage|spend|hour|session|weekly|opus|sonnet|fable) limit reached|out of extra usage|credit balance is too low/
        return text.contains(usageLimit.ignoresCase()) ? .usageLimit(text) : nil
    }

    /// A GUI app does not get the user's shell PATH. The CLIs are looked for
    /// here first, then through `ShellToolPaths`. These folders also go on the
    /// child's PATH, for a CLI that starts other tools from them.
    static func userToolDirectories(home: URL) -> [String] {
        ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
    }

    static let systemDirectories = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// `--tools ""` turns every tool off, and `--strict-mcp-config` without `--mcp-config` loads no MCP
    /// server. `--setting-sources ""` keeps the user's own CLAUDE.md, hooks, and settings out of the
    /// prompt. Not `--bare`: it needs an API key and fails with a subscription login.
    private static let claudeIsolation = ["--tools", "", "--no-session-persistence", "--strict-mcp-config",
                                          "--setting-sources", "", "--disable-slash-commands"]

    /// The whole PATH of a child that runs `executable`. An npm install of a CLI is a script that starts
    /// `node` from the same folder, so a folder outside `userToolDirectories` goes first. The path is not
    /// resolved through its symlink, because the link is beside `node` and its target is not.
    static func searchPath(running executable: String, home: URL) -> [String] {
        let folder = URL(fileURLWithPath: executable).deletingLastPathComponent().path
        let fixed = userToolDirectories(home: home)
        return (fixed.contains(folder) ? [] : [folder]) + fixed + systemDirectories
    }

    func tierLabel(_ tier: SummaryTier) -> String {
        switch (self, tier) {
        case (.antigravity, .meeting): "default model"
        case (.antigravity, .background): "Gemini 4 Carbon (high effort)"
        case (.claude, .meeting): "Sonnet (medium effort)"
        case (.claude, .background): "Opus (high effort)"
        }
    }

    /// The arguments, and the text for stdin. Measured with agy: `-p` takes
    /// the prompt as its value, so agy's flags come first and the prompt stays
    /// on the command line (agy has no stdin mode for plain text). No agy flag
    /// turns its tools off; `--sandbox` limits its terminal. ARG_MAX (1 MB, about
    /// 15 hours of speech) limits that argument; a longer prompt fails to start agy.
    /// claude reads the prompt on stdin, so it does not show in `ps`.
    func invocation(prompt: String, tier: SummaryTier) -> (arguments: [String], input: String?) {
        switch (self, tier) {
        case (.antigravity, .meeting):
            return (["--sandbox", "--disable-slash-commands", "-p", prompt], nil)
        case (.antigravity, .background):
            return (["--sandbox", "--disable-slash-commands", "--model", "gemini-4-carbon", "--effort", "high", "-p", prompt], nil)
        case (.claude, .meeting):
            return (["-p", "--model", "sonnet", "--effort", "medium"] + Self.claudeIsolation, prompt)
        case (.claude, .background):
            return (["-p", "--model", "opus", "--effort", "high"] + Self.claudeIsolation, prompt)
        }
    }
}

/// Non-summary features that reuse the selected summary tool but require larger context windows
/// than the on-device model supports.
enum SummaryFeature: Equatable, Sendable {
    case ask
    case backgroundGeneration
    case knowledgeBaseDraft
    case knowledgeBaseSetup
    case prepBrief

    var title: String {
        switch self {
        case .ask: "Ask"
        case .backgroundGeneration: "Background generation"
        case .knowledgeBaseDraft: "Send to Knowledge Base drafts"
        case .knowledgeBaseSetup: "Detect Setup with AI"
        case .prepBrief: "AI Prep Brief"
        }
    }

    fileprivate var log: Log {
        switch self {
        case .ask, .backgroundGeneration, .prepBrief: .meeting
        case .knowledgeBaseDraft, .knowledgeBaseSetup: .knowledgeBase
        }
    }
}

struct SummaryFailure: Equatable, CustomStringConvertible {
    enum Reason: Equatable {
        case notInstalled(searched: [String])
        case notLoggedIn
        case couldNotLaunch(String)
        /// `stderrTail` is the end of stdout when stderr is empty: claude prints its errors there.
        case exited(status: Int32, stderrTail: String)
        /// The user's plan has no usage left for now. The text is what the CLI printed, which can say
        /// when the limit resets.
        case usageLimit(String)
        case timedOut
        case emptyOutput
        /// A refusal, a question, or a text that stops early. See `SummaryReply.isSummary`.
        case notASummary
        case noAPIKey
        case api(LLMError)
        case ollama(OllamaError)
        case onDevice(OnDeviceModelError)
        case unsupportedByEngine(SummaryFeature)

        /// A new try a moment later can work: no connection, too many requests, or an overloaded
        /// service. Never a login, a key, or a usage limit.
        var isTemporary: Bool {
            switch self {
            case .api(.network), .api(.rateLimited), .api(.unavailable): true
            case .exited(_, let output):
                output.contains(/overloaded|api error: 5\d\d|rate limit|connection error|unable to connect|network error|econnreset|econnrefused|etimedout|enotfound/.ignoresCase())
            default: false
            }
        }
    }
    let engine: SummaryEngine
    let reason: Reason

    static func unsupportedOnDevice(_ feature: SummaryFeature) -> SummaryFailure {
        SummaryFailure(engine: .appleOnDevice, reason: .unsupportedByEngine(feature))
    }

    var logMessage: LogMessage {
        let name = engine.name
        switch reason {
        case .notInstalled(let searched):
            return "\(name, privacy: .public) is not installed. Mysli looked for it at \(searched.joined(separator: ", ")) and in the PATH of the login shell."
        case .notLoggedIn, .timedOut, .emptyOutput, .notASummary, .noAPIKey, .onDevice, .unsupportedByEngine:
            return "\(description, privacy: .public)"
        case .usageLimit(let message):
            return "\(name, privacy: .public) reached a usage limit: \(message)"
        case .couldNotLaunch(let message):
            return "\(name, privacy: .public) could not start: \(message)"
        case .exited(let status, let stderrTail):
            if stderrTail.isEmpty {
                return "\(name, privacy: .public) exited with status \(status)"
            }
            return "\(name, privacy: .public) exited with status \(status): \(stderrTail)"
        case .api(.rejected(let status, let message)):
            return "\(name, privacy: .public) did not accept the request (HTTP \(status)): \(message)"
        case .api(.network(let message)):
            return "Mysli could not connect to \(name, privacy: .public): \(message)"
        case .api:
            return "\(description, privacy: .public)"
        case .ollama(let error):
            if case .rejected(let status, let message) = error {
                return "\(name, privacy: .public) failed: \(error.kind, privacy: .public) (HTTP \(status ?? 200)): \(message)"
            }
            return "\(name, privacy: .public) failed: \(error.kind, privacy: .public)"
        }
    }

    var description: String {
        let name = engine.name
        let setUpHint = engine.setUpHint.map { " \($0)" } ?? ""
        switch reason {
        case .notInstalled(let searched):
            return "\(engine.title) is not installed.\(setUpHint) Mysli looked for it at \(searched.joined(separator: ", ")), "
                + "and in the PATH of your login shell."
        case .notLoggedIn:
            return "\(engine.title) is not logged in. Open Terminal, run \(name), and log in."
        case .couldNotLaunch(let message):
            return "\(name) could not start: \(message)"
        case .exited(let status, let stderrTail):
            let detail = Self.oneLine(stderrTail)
            return detail.isEmpty ? "\(name) exited with status \(status)" : "\(name) exited with status \(status): \(detail)"
        case .usageLimit(let message):
            return "\(engine.title) reached its usage limit: “\(Self.oneLine(message))” "
                + "Wait until the limit resets, or choose another AI tool in \(SettingsPage.ai.settingsPath)."
        case .timedOut:
            return "\(name) took too long and was stopped"
        case .emptyOutput:
            return engine.noSummary
        case .notASummary:
            return "\(name) answered, but the answer was not a complete summary"
        case .noAPIKey:
            return "\(name) has no API key.\(setUpHint)"
        case .api(let error):
            return Self.description(of: error, from: name)
        case .ollama(let error):
            return error.message
        case .onDevice(let error):
            return Self.description(of: error)
        case .unsupportedByEngine(let feature):
            return "\(feature.title) is not available with \(engine.title) because the on-device model’s context window is too small. Choose another summary tool in \(SettingsPage.ai.settingsPath)."
        }
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func description(of error: OnDeviceModelError) -> String {
        let page = SettingsPage.ai.settingsPath
        switch error {
        case .unavailable:
            return "Apple on-device is not available on this Mac. Turn on Apple Intelligence in System Settings, or choose another summary tool in \(page)."
        case .contextWindowExceeded:
            return "This meeting was too large for Apple on-device to summarize. Choose another summary tool in \(page)."
        case .unsupportedLanguage:
            return "Apple on-device does not support the language of this meeting. Choose another summary tool in \(page), or change Summary language."
        case .refused:
            return "Apple on-device declined to write this summary."
        case .failed:
            return "Apple on-device could not write this summary."
        }
    }

    fileprivate static func shortReason(of error: OnDeviceModelError) -> String {
        switch error {
        case .unavailable: "Apple on-device is not available on this Mac"
        case .contextWindowExceeded: "This meeting was too large for Apple on-device"
        case .unsupportedLanguage: "Apple on-device does not support this language"
        case .refused: "Apple on-device declined to write this summary"
        case .failed: "Apple on-device could not write this summary"
        }
    }

    private static func description(of error: LLMError, from name: String) -> String {
        switch error {
        case .invalidKey: "\(name) did not accept the API key. Check it in \(SettingsPage.ai.settingsPath)."
        case .rateLimited: "\(name) is rate limited or out of credit. Try again later."
        case .unavailable(let status): "\(name) is not available (HTTP \(status)). Try again later."
        case .rejected(let status, let message) where message.isEmpty: "\(name) did not accept the request (HTTP \(status))."
        case .rejected(let status, let message): "\(name) did not accept the request (HTTP \(status)): \(message)"
        case .network(let message): "Mysli could not connect to \(name): \(message)"
        case .timedOut: "\(name) took too long and was stopped"
        case .refused: "\(name) declined to write this summary."
        case .truncated: "\(name) stopped before the summary was complete."
        case .unreadableReply: "\(name) sent a reply that Mysli could not read."
        }
    }

    /// Without the details of `description`, which can hold text from the provider.
    fileprivate static func shortReason(of error: LLMError, from name: String) -> String {
        switch error {
        case .invalidKey: "\(name) did not accept the API key"
        case .rateLimited: "\(name) is rate limited or out of credit"
        case .unavailable: "\(name) is not available now"
        case .rejected: "\(name) did not accept the request"
        case .network: "Mysli could not connect to \(name)"
        case .timedOut: "\(name) took too long"
        case .refused: "\(name) declined to write this summary"
        case .truncated: "\(name) stopped before the summary was complete"
        case .unreadableReply: "\(name) sent a reply that Mysli could not read"
        }
    }
}

/// What the user can do after every summary tool of a job failed.
enum SummaryNextStep: Equatable {
    case installTool
    /// What to do before a new try, as the start of a sentence that the caller ends, for example with
    /// ", then try again.".
    case doFirst(String)
    case retry
}

extension [SummaryFailure] {
    var noToolInstalled: Bool {
        !isEmpty && allSatisfy {
            if case .notInstalled = $0.reason { return true }
            return false
        }
    }

    var noAPIKeySaved: Bool { !isEmpty && allSatisfy { $0.reason == .noAPIKey } }

    var nextStep: SummaryNextStep {
        let page = SettingsPage.ai.settingsPath
        if noToolInstalled { return .installTool }
        if noAPIKeySaved { return .doFirst("Add a key in \(page)") }
        switch onlyFailureOfAnInstalledTool?.reason {
        case .api(.invalidKey): return .doFirst("Check the key in \(page)")
        case .notLoggedIn: return .doFirst("Log in to it in Terminal")
        case .usageLimit: return .doFirst("Wait until the limit resets, or choose another AI tool in \(page)")
        case .ollama(let error): return error.firstStep.map(SummaryNextStep.doFirst) ?? .retry
        default: return .retry
        }
    }

    /// With Automatic, most users have only one of the CLIs, and its failure is the one that matters.
    private var onlyFailureOfAnInstalledTool: SummaryFailure? {
        let installed = filter { if case .notInstalled = $0.reason { false } else { true } }
        return installed.count == 1 ? installed[0] : nil
    }

    /// One sentence without its full stop, for a notification or the notes panel.
    var shortReason: String {
        if noToolInstalled { return "No summary tool is installed" }
        if noAPIKeySaved { return "No API key is saved" }
        if let failure = onlyFailureOfAnInstalledTool {
            switch failure.reason {
            case .notLoggedIn: return "\(failure.engine.title) is not logged in"
            case .usageLimit: return "\(failure.engine.title) reached its usage limit"
            case .notASummary: return "\(failure.engine.title) did not send a complete summary"
            case .api(let error): return SummaryFailure.shortReason(of: error, from: failure.engine.title)
            case .ollama(let error): return error.shortReason
            case .onDevice(let error): return SummaryFailure.shortReason(of: error)
            case .unsupportedByEngine(let feature): return "\(feature.title) is not available with \(failure.engine.title)"
            case .timedOut: return "\(failure.engine.title) took too long"
            default: break
            }
        }
        return "The summary tool did not answer"
    }
}

extension [SummaryEngine] {
    /// Returns the immediate failure list when a non-summary feature is invoked with Apple on-device.
    func unsupportedOnDeviceFailure(for feature: SummaryFeature) -> [SummaryFailure]? {
        contains(.appleOnDevice) ? [.unsupportedOnDevice(feature)] : nil
    }
}

enum SummaryResult: Equatable {
    case written(markdown: String, suspects: [SuspectWord], by: SummaryEngine, after: [SummaryFailure])
    case failed([SummaryFailure])
    case cancelled
}

enum BackgroundSynthesisResult: Equatable, Sendable {
    case written(markdown: String)
    case failed([SummaryFailure])
}

enum MeetingAskRunResult<Answer: Equatable & Sendable>: Equatable, Sendable {
    case answered(Answer)
    case failed([SummaryFailure])
    case cancelled
}

struct Summarizer {
    private let runner: CommandRunning
    private let keys: APIKeyStoring
    private let clients: LLMClients
    private let ollama: OllamaClient
    private let shellPaths: ShellToolPaths
    private let home: URL
    private let isExecutable: (String) -> Bool
    private let timeout: Duration
    private let context: MeetingContextFile?
    private let onDeviceModel: any OnDeviceLanguageModeling
    private let waitToRetry: @Sendable () async throws -> Void

    /// `shellPaths` has no default: without `.shared`, a CLI that only the login shell finds counts as not installed.
    /// `waitToRetry` runs before the second try of a tool that failed for a temporary reason.
    /// `timeout` is not for Ollama: a model on this Mac is slow for every feature, so `OllamaClient` has its own.
    init(runner: CommandRunning = ProcessCommandRunner(),
         keys: APIKeyStoring,
         transport: HTTPTransport,
         shellPaths: ShellToolPaths,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isExecutable: @escaping (String) -> Bool = SummaryCLI.isExecutable,
         timeout: Duration = .seconds(600),
         context: MeetingContextFile? = nil,
         onDeviceModel: any OnDeviceLanguageModeling = UnavailableOnDeviceLanguageModel(),
         waitToRetry: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(15)) }) {
        self.runner = runner
        self.keys = keys
        clients = LLMClients(transport: transport)
        ollama = OllamaClient(transport: transport)
        self.shellPaths = shellPaths
        self.home = home
        self.isExecutable = isExecutable
        self.timeout = timeout
        self.context = context
        self.onDeviceModel = onDeviceModel
        self.waitToRetry = waitToRetry
    }

    @concurrent
    func summarize(transcript: String, knownWords: RelevantKnownWords, engines: [SummaryEngine],
                   typedNotes: String = "", style: SummaryStyle = .automatic,
                   summaryLanguage: SummaryLanguage = .matchTranscript,
                   previousActionItems: [CarriedOverActionItem] = [],
                   knowledgeBaseContext: String? = nil) async -> SummaryResult {
        let backgroundContext = context?.read()
        var promptCache: String?
        func fullPrompt() -> String {
            if let promptCache { return promptCache }
            let made = SummaryPrompt.make(transcript: transcript, knownWords: knownWords, context: backgroundContext,
                                          knowledgeBaseContext: knowledgeBaseContext,
                                          typedNotes: typedNotes, style: style, summaryLanguage: summaryLanguage,
                                          previousActionItems: previousActionItems)
            promptCache = made
            return made
        }

        switch await run(engines: engines, feature: nil, execute: { engine in
            switch engine {
            case .cli(let cli, let tier):
                return await output(of: cli, tier: tier, prompt: fullPrompt())
            case .api(let model, let tier):
                return await output(of: model, tier: tier, prompt: fullPrompt())
            case .ollama(let choice):
                return await output(of: choice, prompt: fullPrompt())
            case .appleOnDevice:
                let input = OnDeviceSummaryInput(
                    transcript: transcript,
                    knownWords: knownWords,
                    context: backgroundContext,
                    knowledgeBaseContext: knowledgeBaseContext,
                    typedNotes: typedNotes,
                    style: style,
                    summaryLanguage: summaryLanguage,
                    previousActionItems: previousActionItems
                )
                return await outputOnDevice(input)
            }
        }, parse: { text, engine -> Parsed<SummaryReply> in
            let reply = SummaryReply.parse(text)
            if reply.notes.isEmpty { return .refused(.emptyOutput) }
            // The on-device prompt asks for no review block, and its model reports a refusal as an error.
            if engine != .appleOnDevice, !SummaryReply.isSummary(text, style: style) { return .refused(.notASummary) }
            return .value(reply)
        }) {
        case .written(let reply, let engine, let failures):
            return .written(markdown: reply.notes, suspects: reply.suspects, by: engine, after: failures)
        case .failed(let failures):
            return .failed(failures)
        case .cancelled:
            return .cancelled
        }
    }

    @concurrent
    func synthesizeBackground(prompt: String, engines: [SummaryEngine],
                              clean: @Sendable (String) -> String) async -> BackgroundSynthesisResult {
        switch await runPrompt(prompt, engines: engines, feature: .backgroundGeneration, parse: { text -> String? in
            let cleaned = clean(text)
            return cleaned.isEmpty ? nil : cleaned
        }) {
        case .written(let markdown, _, _):
            return .written(markdown: markdown)
        case .failed(let failures):
            return .failed(failures)
        case .cancelled:
            return .failed([])
        }
    }

    @concurrent
    func answerQuestion<Answer: Equatable & Sendable>(prompt: String, engines: [SummaryEngine],
                                                      feature: SummaryFeature,
                                                      parse: @Sendable (String) -> Answer?) async -> MeetingAskRunResult<Answer> {
        switch await runPrompt(prompt, engines: engines, feature: feature, parse: parse) {
        case .written(let answer, _, _):
            return .answered(answer)
        case .failed(let failures):
            return .failed(failures)
        case .cancelled:
            return .cancelled
        }
    }

    private enum RunOutcome<Value> {
        case written(Value, by: SummaryEngine, after: [SummaryFailure])
        case failed([SummaryFailure])
        case cancelled
    }

    private func runPrompt<Value>(_ prompt: String, engines: [SummaryEngine], feature: SummaryFeature,
                                  parse: @Sendable (String) -> Value?) async -> RunOutcome<Value> {
        await run(engines: engines, feature: feature, execute: { engine in
            switch engine {
            case .cli(let cli, let tier): await output(of: cli, tier: tier, prompt: prompt)
            case .api(let model, let tier): await output(of: model, tier: tier, prompt: prompt)
            case .ollama(let choice): await output(of: choice, prompt: prompt)
            case .appleOnDevice: .failed(.unsupportedByEngine(feature))
            }
        }, parse: { text, _ in parse(text).map(Parsed.value) ?? .refused(.emptyOutput) })
    }

    private enum Parsed<Value> {
        case value(Value)
        case refused(SummaryFailure.Reason)
    }

    private enum Attempt<Value> {
        case written(Value)
        case failed(SummaryFailure.Reason)
        case cancelled
    }

    /// `feature` is nil for a meeting summary. Only a summary waits and tries a temporary failure again,
    /// because nobody waits in front of it. `MeetingProcessor` logs the failures of a summary.
    private func run<Value>(engines: [SummaryEngine], feature: SummaryFeature?,
                            execute: (SummaryEngine) async -> Output,
                            parse: @Sendable (String, SummaryEngine) -> Parsed<Value>) async -> RunOutcome<Value> {
        func attempt(_ engine: SummaryEngine) async -> Attempt<Value> {
            switch await execute(engine) {
            case .reply(let text):
                switch parse(text, engine) {
                case .value(let value): return .written(value)
                case .refused(let reason):
                    if case .cli(let cli, _) = engine, let failure = cli.accountFailure(in: text) { return .failed(failure) }
                    return .failed(reason)
                }
            case .failed(let reason): return .failed(reason)
            case .cancelled: return .cancelled
            }
        }

        var failures: [SummaryFailure] = []
        for engine in engines {
            if Task.isCancelled { return .cancelled }
            var result = await attempt(engine)
            if feature == nil, case .failed(let reason) = result, reason.isTemporary {
                Log.meeting.notice("\(SummaryFailure(engine: engine, reason: reason).logMessage). This can be temporary, so Mysli tries it once more.")
                do { try await waitToRetry() } catch { return .cancelled }
                result = await attempt(engine)
            }
            switch result {
            case .written(let value):
                return .written(value, by: engine, after: failures)
            case .failed(let reason):
                let failure = SummaryFailure(engine: engine, reason: reason)
                if let feature { feature.log.error("\(feature.title, privacy: .public) failed: \(failure.logMessage)") }
                failures.append(failure)
            case .cancelled:
                return .cancelled
            }
        }
        if Task.isCancelled { return .cancelled }
        return .failed(failures)
    }

    private enum Output {
        case reply(String)
        case failed(SummaryFailure.Reason)
        case cancelled
    }

    private func outputOnDevice(_ input: OnDeviceSummaryInput) async -> Output {
        switch await OnDeviceSummaryRunner(model: onDeviceModel).summarize(input) {
        case .written(let markdown): .reply(markdown)
        case .emptyOutput: .failed(.emptyOutput)
        case .failed(let error): .failed(.onDevice(error))
        case .cancelled: .cancelled
        }
    }

    private func output(of cli: SummaryCLI, tier: SummaryTier, prompt: String) async -> Output {
        if installedPath(of: cli) == nil {
            await shellPaths.lookUp()
            if Task.isCancelled { return .cancelled }
        }
        guard let path = installedPath(of: cli) else {
            return .failed(.notInstalled(searched: cli.candidatePaths(home: home)))
        }
        let searchPath = SummaryCLI.searchPath(running: path, home: home)
        do {
            let invocation = cli.invocation(prompt: prompt, tier: tier)
            let result = try await runner.run(executable: URL(fileURLWithPath: path),
                                              arguments: invocation.arguments, input: invocation.input,
                                              searchPath: searchPath, timeout: timeout)
            switch result.termination {
            case .exited(0): return .reply(result.stdout)
            case .exited(let status):
                if let failure = cli.accountFailure(in: result.stdout) ?? cli.accountFailure(in: result.stderr) {
                    return .failed(failure)
                }
                let stderrIsEmpty = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return .failed(.exited(status: status, stderrTail: String((stderrIsEmpty ? result.stdout : result.stderr).suffix(300))))
            case .timedOut: return .failed(.timedOut)
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            return .failed(.couldNotLaunch(error.localizedDescription))
        }
    }

    private func installedPath(of cli: SummaryCLI) -> String? {
        cli.installedPath(home: home, isExecutable: isExecutable, shellPath: shellPaths.path(for:))
    }

    private func output(of choice: OllamaChoice, prompt: String) async -> Output {
        do {
            return .reply(try await ollama.generate(prompt: prompt, choice: choice))
        } catch let error as OllamaError {
            return .failed(.ollama(error))
        } catch LLMError.timedOut {
            return .failed(.timedOut)
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            return .failed(.couldNotLaunch(error.localizedDescription))
        }
    }

    private func output(of model: LLMModel, tier: SummaryTier, prompt: String) async -> Output {
        let key: String?
        do { key = try keys.key(for: model.provider) } catch { return .failed(.couldNotLaunch(error.localizedDescription)) }
        guard let key else { return .failed(.noAPIKey) }
        do {
            let effort: AnthropicRequest.Effort = tier == .background ? .high : .medium
            return .reply(try await clients.summary(prompt: prompt, model: model, effort: effort, key: key, timeout: timeout))
        } catch LLMError.timedOut {
            return .failed(.timedOut)
        } catch let error as LLMError {
            return .failed(.api(error))
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            return .failed(.couldNotLaunch(error.localizedDescription))
        }
    }
}
