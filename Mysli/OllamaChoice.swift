import Foundation

/// The Ollama server on this Mac and the model that the user chose. The host is a constant, so that no
/// setting can send meeting text to another computer.
struct OllamaChoice: Equatable, Sendable {
    static let host = "127.0.0.1"
    static let defaultPort = 11434

    let port: Int
    /// Nil until the user chooses one. Mysli never chooses a model by itself.
    let model: String?

    /// The tool and its model, for the user.
    var inWords: String { SummaryTool.ollama.title + (model.map { " with \($0)" } ?? ", no model chosen") }

    static func isValid(port: Int) -> Bool { (1...65535).contains(port) }

    static func url(port: Int, path: String) -> URL {
        URL(string: "http://\(host):\(port)\(path)")!
    }

    /// True for a name such as "gpt-oss:120b-cloud". Ollama runs such a model on ollama.com and only
    /// passes the text through the server on this Mac.
    static func isCloudName(_ model: String) -> Bool {
        guard let colon = model.lastIndex(of: ":") else { return false }
        let tag = model[model.index(after: colon)...].lowercased()
        return !tag.contains("/") && (tag == "cloud" || tag.hasSuffix("-cloud"))
    }
}
