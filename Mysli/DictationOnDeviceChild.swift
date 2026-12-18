import Foundation

enum OnDevicePolishError: Error, Equatable, Sendable {
    case unavailable
    case contextWindowExceeded
    case unsupportedLanguage
    case refused
    case failed
}

protocol OnDevicePolishing: Sendable {
    var isAvailable: Bool { get }
    var contextSize: Int { get }
    func polish(instructions: String, prompt: String) async throws -> String
}

/// Fits a polish payload into the on-device context window: drops cursor prefix first, then cuts spellings.
enum DictationOnDeviceInput {
    struct Fitted: Equatable, Sendable {
        let fields: DictationClaudeWire.Fields
        let prompt: String
    }

    /// Fixed token headroom for session framing and tokenizer variance.
    private static let framingOverheadTokens = 256

    /// Conservative UTF-8 estimate (~1 token per 3 UTF-8 bytes) that stays safe across Latin and CJK scripts.
    private static func estimatedTokens(for text: String) -> Int {
        (text.utf8.count + 2) / 3
    }

    static func estimatedTotalTokens(for fields: DictationClaudeWire.Fields, instructions: String) throws -> Int {
        estimatedTotalTokens(encodedPrompt: try DictationClaudeWire.encode(fields),
                             dictatedText: fields.dictated_text_data,
                             instructions: instructions)
    }

    private static func estimatedTotalTokens(encodedPrompt: String, dictatedText: String, instructions: String) -> Int {
        let outputReserve = max(64, (estimatedTokens(for: dictatedText) * 5 + 3) / 4)
        return framingOverheadTokens
            + estimatedTokens(for: instructions)
            + estimatedTokens(for: encodedPrompt)
            + outputReserve
    }

    static func fit(_ fields: DictationClaudeWire.Fields, instructions: String, contextSize: Int) throws -> Fitted? {
        func tryFit(_ candidate: DictationClaudeWire.Fields) throws -> Fitted? {
            let prompt = try DictationClaudeWire.encode(candidate)
            let total = estimatedTotalTokens(encodedPrompt: prompt, dictatedText: candidate.dictated_text_data,
                                             instructions: instructions)
            return total <= contextSize ? Fitted(fields: candidate, prompt: prompt) : nil
        }

        if let fitted = try tryFit(fields) { return fitted }

        var trimmed = fields
        if trimmed.cursor_prefix_context_data != nil {
            trimmed.cursor_prefix_context_data = nil
            if let fitted = try tryFit(trimmed) { return fitted }
        }

        guard !trimmed.correct_spellings_data.isEmpty else { return nil }
        var minimal = trimmed
        minimal.correct_spellings_data = []
        guard var best = try tryFit(minimal) else { return nil }

        var low = 0
        var high = trimmed.correct_spellings_data.count
        while low < high {
            let mid = (low + high + 1) / 2
            var candidate = trimmed
            candidate.correct_spellings_data = Array(trimmed.correct_spellings_data.prefix(mid))
            if let fitted = try tryFit(candidate) {
                low = mid
                best = fitted
            } else {
                high = mid - 1
            }
        }
        return best
    }
}

@MainActor
final class DictationOnDeviceChild: DictationClaudeChild {
    private let model: any OnDevicePolishing
    private var prepared: DictationOnDeviceInput.Fitted?
    private var task: Task<Void, Never>?
    private var retired = false

    init(model: any OnDevicePolishing) {
        self.model = model
    }

    func prepareContent(_ request: DictationPolishRequest) throws -> String {
        guard model.isAvailable else { throw DictationPolishFailure.notReady }
        let fields = DictationClaudeWire.fields(for: request)
        guard let fitted = try DictationOnDeviceInput.fit(fields, instructions: DictationClaudeWire.instructions,
                                                          contextSize: model.contextSize) else {
            throw DictationPolishFailure.tooLong
        }
        prepared = fitted
        return fitted.prompt
    }

    func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void) {
        guard !retired, task == nil else { receive(.failure(DictationClaudeFailure.unavailable)); return }
        guard let prepared, prepared.prompt == content else {
            self.prepared = nil
            receive(.failure(DictationClaudeFailure.malformed))
            return
        }
        self.prepared = nil
        let model = self.model
        task = Task {
            guard !Task.isCancelled else { return }
            let result = await Self.run(prepared: prepared, model: model)
            guard !Task.isCancelled else { return }
            receive(result)
        }
    }

    func retire(_ reaped: @escaping @MainActor () -> Void) {
        retired = true
        prepared = nil
        task?.cancel()
        Task { [task] in
            await task?.value
            reaped()
        }
    }

    @concurrent
    private static func run(prepared: DictationOnDeviceInput.Fitted,
                            model: any OnDevicePolishing) async -> Result<String, Error> {
        let instructions = DictationClaudeWire.instructions
        var current = prepared

        while true {
            guard !Task.isCancelled else { return .failure(DictationPolishFailure.cancelled) }
            do {
                let reply = try await model.polish(instructions: instructions, prompt: current.prompt)
                return .success(try DictationClaudeWire.checkedReply(reply))
            } catch OnDevicePolishError.contextWindowExceeded {
                var nextFields = current.fields
                if nextFields.cursor_prefix_context_data != nil {
                    nextFields.cursor_prefix_context_data = nil
                } else if !nextFields.correct_spellings_data.isEmpty {
                    nextFields.correct_spellings_data = []
                } else {
                    return .failure(DictationPolishFailure.tooLong)
                }
                do {
                    current = DictationOnDeviceInput.Fitted(fields: nextFields, prompt: try DictationClaudeWire.encode(nextFields))
                } catch {
                    return .failure(error)
                }
            } catch {
                return .failure(error)
            }
        }
    }
}
