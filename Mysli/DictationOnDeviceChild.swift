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
    /// Fixed token headroom for session framing and tokenizer variance.
    private static let framingOverheadTokens = 256

    /// Conservative UTF-8 estimate (~1 token per 3 UTF-8 bytes) that stays safe across Latin and CJK scripts.
    static func estimatedTokens(for text: String) -> Int {
        (text.utf8.count + 2) / 3
    }

    static func estimatedTotalTokens(for fields: DictationClaudeWire.Fields, instructions: String) -> Int {
        let encoded = (try? DictationClaudeWire.encode(fields)) ?? fields.dictated_text_data
        let outputReserve = max(64, (estimatedTokens(for: fields.dictated_text_data) * 5 + 3) / 4)
        return framingOverheadTokens
            + estimatedTokens(for: instructions)
            + estimatedTokens(for: encoded)
            + outputReserve
    }

    static func fit(_ fields: DictationClaudeWire.Fields, instructions: String, contextSize: Int) -> DictationClaudeWire.Fields? {
        if estimatedTotalTokens(for: fields, instructions: instructions) <= contextSize {
            return fields
        }

        var trimmed = fields
        trimmed.cursor_prefix_context_data = nil
        if estimatedTotalTokens(for: trimmed, instructions: instructions) <= contextSize {
            return trimmed
        }

        var minimal = trimmed
        minimal.correct_spellings_data = []
        guard estimatedTotalTokens(for: minimal, instructions: instructions) <= contextSize else {
            return nil
        }

        var low = 0
        var high = trimmed.correct_spellings_data.count
        while low < high {
            let mid = (low + high + 1) / 2
            var candidate = trimmed
            candidate.correct_spellings_data = Array(trimmed.correct_spellings_data.prefix(mid))
            if estimatedTotalTokens(for: candidate, instructions: instructions) <= contextSize {
                low = mid
            } else {
                high = mid - 1
            }
        }
        trimmed.correct_spellings_data = Array(trimmed.correct_spellings_data.prefix(low))
        return trimmed
    }
}

/// One on-device polish request in place of a CLI process or API call. Never downloads a model,
/// never hits the network, and never falls back to another tool when unavailable.
@MainActor
final class DictationOnDeviceChild: DictationClaudeChild {
    private let model: any OnDevicePolishing
    private var task: Task<Void, Never>?
    private var retired = false

    init(model: any OnDevicePolishing) {
        self.model = model
    }

    func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void) {
        guard !retired, task == nil else { receive(.failure(DictationClaudeFailure.unavailable)); return }
        let model = self.model
        task = Task {
            guard !Task.isCancelled else { return }
            let result = await Self.run(content: content, model: model)
            guard !Task.isCancelled else { return }
            receive(result)
        }
    }

    func retire(_ reaped: @escaping @MainActor () -> Void) {
        retired = true
        task?.cancel()
        Task { [task] in
            await task?.value
            reaped()
        }
    }

    @concurrent
    private static func run(content: String, model: any OnDevicePolishing) async -> Result<String, Error> {
        guard model.isAvailable else { return .failure(DictationPolishFailure.notReady) }
        let decoded: DictationClaudeWire.Fields
        do { decoded = try JSONDecoder().decode(DictationClaudeWire.Fields.self, from: Data(content.utf8)) }
        catch { return .failure(DictationClaudeFailure.malformed) }

        let instructions = DictationClaudeWire.instructions
        guard var fields = DictationOnDeviceInput.fit(decoded, instructions: instructions, contextSize: model.contextSize) else {
            return .failure(DictationPolishFailure.tooLong)
        }

        while true {
            guard !Task.isCancelled else { return .failure(DictationPolishFailure.cancelled) }
            do {
                let prompt = try DictationClaudeWire.encode(fields)
                let reply = try await model.polish(instructions: instructions, prompt: prompt)
                return .success(try DictationClaudeWire.checkedReply(reply))
            } catch OnDevicePolishError.contextWindowExceeded {
                if fields.cursor_prefix_context_data != nil {
                    fields.cursor_prefix_context_data = nil
                } else if !fields.correct_spellings_data.isEmpty {
                    fields.correct_spellings_data = []
                } else {
                    return .failure(DictationPolishFailure.tooLong)
                }
            } catch {
                return .failure(error)
            }
        }
    }
}
