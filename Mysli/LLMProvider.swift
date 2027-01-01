import Foundation

/// A company whose model API Mysli calls with a key that the user saved. The raw value is the
/// Keychain account of that key.
enum LLMProvider: String, CaseIterable, Sendable {
    case anthropic
    case google
    case compatible

    var title: String {
        switch self {
        case .anthropic: "Claude API"
        case .google: "Gemini API"
        case .compatible: "OpenAI-compatible API"
        }
    }

    var keyUsage: String {
        switch self {
        case .anthropic: "For meeting summaries when Summary tool is Claude API, and for dictation when Polish tool is Claude API."
        case .google: "For meeting summaries when Summary tool is Gemini API, and for dictation when Polish tool is Gemini API."
        case .compatible: "For summaries with the HTTPS server you choose."
        }
    }

    var searchWords: String {
        switch self {
        case .anthropic: "api key anthropic claude token secret provider keychain"
        case .google: "api key google gemini token secret provider keychain"
        case .compatible: "openai compatible base url endpoint api key model"
        }
    }

    var keyPage: URL {
        switch self {
        case .anthropic: URL(string: "https://platform.claude.com/settings/keys")!
        case .google: URL(string: "https://aistudio.google.com/apikey")!
        case .compatible: URL(string: "https://platform.openai.com/api-keys")!
        }
    }
}

/// A model of one provider. Dictation and the clients take `AnthropicModel` or `GeminiModel`, so that
/// a request never gets a model of another provider.
enum LLMModel: Equatable, Sendable {
    case anthropic(AnthropicModel)
    case google(GeminiModel)
    case compatible(CompatibleModel?)

    var provider: LLMProvider {
        switch self {
        case .anthropic: .anthropic
        case .google: .google
        case .compatible: .compatible
        }
    }

    /// The model id of the API, which Settings stores.
    var id: String {
        switch self {
        case .anthropic(let model): model.rawValue
        case .google(let model): model.rawValue
        case .compatible(let model): model?.id ?? ""
        }
    }

    var title: String {
        switch self {
        case .anthropic(let model): model.title
        case .google(let model): model.title
        case .compatible(let model): model?.id ?? "No model"
        }
    }

    static func summaryChoices(for provider: LLMProvider) -> [LLMModel] {
        switch provider {
        case .anthropic: AnthropicModel.allCases.map(LLMModel.anthropic)
        case .google: GeminiModel.allCases.map(LLMModel.google)
        case .compatible: []
        }
    }

    static func summaryDefault(for provider: LLMProvider) -> LLMModel {
        switch provider {
        case .anthropic: .anthropic(.sonnet)
        case .google: .google(.hydrogen)
        case .compatible: .compatible(nil)
        }
    }

    static func dictationChoices(for provider: LLMProvider) -> [LLMModel] {
        switch provider {
        case .anthropic: AnthropicModel.dictationChoices.map(LLMModel.anthropic)
        case .google: GeminiModel.dictationChoices.map(LLMModel.google)
        case .compatible: []
        }
    }

    static func dictationDefault(for provider: LLMProvider) -> LLMModel {
        switch provider {
        case .anthropic: .anthropic(.haiku)
        case .google: .google(.flashLite)
        case .compatible: .compatible(nil)
        }
    }

    static func backgroundChoices(for provider: LLMProvider) -> [LLMModel] {
        switch provider {
        case .anthropic: AnthropicModel.backgroundChoices.map(LLMModel.anthropic)
        case .google: GeminiModel.backgroundChoices.map(LLMModel.google)
        case .compatible: []
        }
    }

    static func backgroundDefault(for provider: LLMProvider) -> LLMModel {
        switch provider {
        case .anthropic: .anthropic(.opus)
        case .google: .google(.carbon)
        case .compatible: .compatible(nil)
        }
    }
}

enum AnthropicModel: String, CaseIterable, Sendable {
    case haiku = "claude-haiku-5-5"
    case sonnet = "claude-sonnet-5-5"
    case opus = "claude-opus-5-5"
    case fable = "claude-fable-5-2"

    static let dictationChoices: [AnthropicModel] = [.haiku, .sonnet]
    static let backgroundChoices: [AnthropicModel] = [.opus, .fable, .sonnet]

    var title: String {
        switch self {
        case .haiku: "Haiku 5.5"
        case .sonnet: "Sonnet 5.5"
        case .opus: "Opus 5.5"
        case .fable: "Fable 5.2"
        }
    }

    /// Anthropic offers no server-side fallback for Haiku.
    var hasServerSideFallback: Bool { self != .haiku }
}

enum GeminiModel: String, CaseIterable, Sendable {
    case hydrogen = "gemini-4-hydrogen"
    case argon = "gemini-4-argon"
    case carbon = "gemini-4-carbon"
    case flashLite = "gemini-3.5-flash-lite"

    static let dictationChoices: [GeminiModel] = [.flashLite, .hydrogen]
    static let backgroundChoices: [GeminiModel] = [.carbon, .argon, .hydrogen]

    var title: String {
        switch self {
        case .hydrogen: "Gemini 4 Hydrogen"
        case .argon: "Gemini 4 Argon"
        case .carbon: "Gemini 4 Carbon"
        case .flashLite: "Gemini 3.5 Flash-Lite"
        }
    }
}

/// Why a provider API gave no usable reply. A cancelled task throws `CancellationError` instead.
enum LLMError: Error, Equatable, Sendable {
    case invalidKey
    /// Too many requests, or no credit left.
    case rateLimited
    case unavailable(status: Int)
    /// The provider's message can repeat a part of the request, so it is never logged in public.
    case rejected(status: Int, message: String)
    case network(String)
    case timedOut
    case refused
    /// The reply reached the output limit, so its end is missing.
    case truncated
    case unreadableReply
}
