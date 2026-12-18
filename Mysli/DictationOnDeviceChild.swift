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

/// Fits a dictation polish payload into the on-device model's context window (instructions + input + output).
/// Drops cursor prefix first, then cuts the spellings list, and returns nil when even the minimal payload does not fit.
enum DictationOnDeviceInput {
    struct Fitted: Equatable, Sendable {
        let fields: DictationClaudeWire.Fields
        let prompt: String
    }

    /// Fixed token headroom for session framing and tokenizer variance.
    private static let framingOverheadTokens = 256

    /// Conservative UTF-8 estimate (~1 token per 3 UTF-8 bytes) that stays safe across Latin and CJK scripts.
    static func estimatedTokens(for text: String) -> Int {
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
        trimmed.cursor_prefix_context_data = nil
        if let fitted = try tryFit(trimmed) { return fitted }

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

/// One on-device polish request in place of a CLI process or API call. Never downloads a model,
/// never hits the network, and never falls back to another tool when unavailable.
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
        let model = self.model
        let prepared = self.prepared?.prompt == content ? self.prepared : nil
        self.prepared = nil
        task = Task {
            guard !Task.isCancelled else { return }
            let result = await Self.run(content: content, prepared: prepared, model: model)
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
    private static func run(content: String, prepared: DictationOnDeviceInput.Fitted?,
                            model: any OnDevicePolishing) async -> Result<String, Error> {
        guard model.isAvailable else { return .failure(DictationPolishFailure.notReady) }
        let instructions = DictationClaudeWire.instructions
        var current: DictationOnDeviceInput.Fitted
        if let prepared {
            current = prepared
        } else {
            let decoded: DictationClaudeWire.Fields
            do { decoded = try JSONDecoder().decode(DictationClaudeWire.Fields.self, from: Data(content.utf8)) }
            catch { return .failure(DictationClaudeFailure.malformed) }
            do {
                guard let fitted = try DictationOnDeviceInput.fit(decoded, instructions: instructions,
                                                                  contextSize: model.contextSize) else {
                    return .failure(DictationPolishFailure.tooLong)
                }
                current = fitted
            } catch {
                return .failure(error)
            }
        }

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
