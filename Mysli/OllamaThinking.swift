import Foundation

/// Ollama puts the thinking of a model in its own field. This is for a model whose template Ollama does not
/// know, so that its thinking comes as a part of the answer.
enum OllamaThinking {
    private static let markers = [(opening: "<think>", closing: "</think>"), (opening: "[THINK]", closing: "[/THINK]")]

    /// The answer without the thinking. Nil when it is not clear where the thinking ends, because a failure is
    /// better than a summary with thinking in it, or one that lost its start. So an answer that only quotes a
    /// marker fails too.
    static func removed(from content: String) -> String? {
        let start = content.drop(while: \.isWhitespace)
        var answer = content[...]
        if let block = markers.first(where: { start.hasPrefix($0.opening) }) {
            guard let end = start.range(of: block.closing) else { return nil }
            answer = start[end.upperBound...]
        } else if let end = markers.compactMap({ content.range(of: $0.closing) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            // The template of the model can write the opening marker, and then the reply has only the closing one.
            let thinking = content[..<end.lowerBound]
            guard !hasMarker(thinking), !thinking.contains("`"), !hasHeading(thinking) else { return nil }
            answer = content[end.upperBound...]
        }
        return hasMarker(answer) ? nil : String(answer)
    }

    private static func hasMarker(_ text: Substring) -> Bool {
        markers.contains { text.contains($0.opening) || text.contains($0.closing) }
    }

    private static func hasHeading(_ text: Substring) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { $0.prefixMatch(of: /\s*#{1,6}(\s|$)/) != nil }
    }
}
