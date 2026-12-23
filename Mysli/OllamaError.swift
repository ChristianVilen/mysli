import Foundation

enum OllamaError: Error, Equatable, Sendable {
    /// Nothing answers at the port, or the program that answers is not Ollama.
    case notRunning(port: Int)
    case tooOld(version: String)
    case noModelChosen
    case modelMissing(String)
    /// The model runs on ollama.com, so the text would leave this Mac.
    case cloudModel(String)
    case promptTooLong(model: String)
    /// The reply stopped at the output limit, or the prompt and the reply filled the context. So a part of
    /// the text can be missing.
    case incomplete
    /// The server took the request, but its reply did not come to an end.
    case connectionLost
    case unreadableReply
    /// Nobody can say where the thinking ends and the answer starts.
    case thinkingInAnswer(model: String)
    /// The status is nil when the error came after the start of the reply. The message can repeat a part
    /// of the request, so it is never logged in public.
    case rejected(status: Int?, message: String)

    /// For a log. It holds no model name and no text of the server.
    var kind: String {
        switch self {
        case .notRunning: "not running"
        case .tooOld: "too old"
        case .noModelChosen: "no model chosen"
        case .modelMissing: "model missing"
        case .cloudModel: "cloud model"
        case .promptTooLong: "prompt too long"
        case .incomplete: "stopped at a length limit"
        case .connectionLost: "connection lost"
        case .unreadableReply: "unreadable reply"
        case .thinkingInAnswer: "thinking in the answer"
        case .rejected: "rejected"
        }
    }

    /// One sentence without its full stop and without the error text of the server, for a notification.
    var shortReason: String {
        switch self {
        case .notRunning(let port): "No Ollama server answers at port \(port) on this Mac"
        case .tooOld(let version): "Ollama \(version) is too old for \(Bundle.main.appName)"
        case .noModelChosen: "No Ollama model is chosen"
        case .modelMissing(let model): "The model \(model) is not installed in Ollama"
        case .cloudModel(let model): "The Ollama model \(model) runs on ollama.com and not on this Mac"
        case .promptTooLong(let model): "This text is too long for the Ollama model \(model)"
        case .incomplete: "Ollama stopped at a length limit before the answer was complete"
        case .connectionLost: "The connection to Ollama ended before the answer was complete"
        case .unreadableReply: "Ollama sent a reply that \(Bundle.main.appName) could not read"
        case .thinkingInAnswer(let model): "The Ollama model \(model) mixed its thinking into the answer"
        case .rejected(let status?, _): "Ollama answered with an error (HTTP \(status))"
        case .rejected(nil, _): "Ollama stopped with an error"
        }
    }

    /// What the user must do before a new try can work, as the start of a sentence, or nil.
    var firstStep: String? {
        let page = SettingsPage.ai.settingsPath
        return switch self {
        case .notRunning: "Open Ollama, or check its port"
        case .tooOld: "Update Ollama to version \(OllamaClient.minimumVersion) or later"
        case .noModelChosen: "Choose one in \(page)"
        case .modelMissing: "Download it in Ollama, or choose another model in \(page)"
        case .cloudModel: "Choose a model that runs on this Mac in \(page)"
        case .promptTooLong: "Choose a model with a larger context, or another summary tool, in \(page)"
        case .thinkingInAnswer: "Choose another model, or another summary tool, in \(page)"
        case .incomplete, .connectionLost, .unreadableReply, .rejected: nil
        }
    }

    var message: String {
        let next = firstStep.map { "\($0), then try again." }
            ?? "Try again, or choose another model in \(SettingsPage.ai.settingsPath)."
        if case .rejected(_, let detail) = self, !detail.isEmpty { return "\(shortReason): \(detail)" }
        return "\(shortReason). \(next)"
    }
}
