import Foundation
import Network
import os

/// Answers as an Ollama server with one installed model, and gives the same answer to each prompt. It proves
/// the request of Mysli and how Mysli handles the reply, never the quality of an AI answer.
///
/// The shape of the replies was seen in a real run of Ollama 0.40.25 with an MLX model on 2026-12-23
/// (`RealOllamaTests`). The 404 comes only from the Ollama source. `/api/tags` is missing, because only the
/// model list in Settings uses it.
final class OllamaStandIn: Sendable {
    static let model = "mysli-stand-in"

    private struct Request {
        let path: String
        let body: Data
    }

    private struct ChatBody: Decodable {
        struct Message: Decodable { let content: String }
        let messages: [Message]
    }

    private let answer: String
    private let listener: NWListener
    private let queue = DispatchQueue(label: "OllamaStandIn")
    private let received = OSAllocatedUnfairLock(initialState: [String]())

    /// The prompts of all chat requests, in the order that they came.
    var prompts: [String] { received.withLock { $0 } }

    init(answer: String) throws {
        self.answer = answer
        let parameters = NWParameters.tcp
        // Only this Mac can connect. A listener on all addresses can show a firewall dialog.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// The port that the system picked.
    func start() async throws -> Int {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            receive(on: connection, after: Data())
        }
        let states = AsyncStream<NWListener.State> { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
        }
        listener.start(queue: queue)
        for await state in states {
            switch state {
            case .ready:
                guard let port = listener.port else { throw URLError(.cannotFindHost) }
                return Int(port.rawValue)
            case .failed(let error): throw error
            default: continue
            }
        }
        throw CancellationError()
    }

    func stop() { listener.cancel() }

    private func receive(on connection: NWConnection, after earlier: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            let bytes = earlier + (data ?? Data())
            if let request = Self.request(in: bytes) {
                let reply = reply(to: request)
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receive(on: connection, after: bytes)
            }
        }
    }

    /// Nil until the whole body is there.
    private static func request(in bytes: Data) -> Request? {
        guard let headEnd = bytes.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: bytes[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let lengthHeader = "content-length:"
        let lengthLine = lines.first { $0.lowercased().hasPrefix(lengthHeader) } ?? ""
        let length = Int(lengthLine.dropFirst(lengthHeader.count).trimmingCharacters(in: .whitespaces)) ?? 0
        let body = bytes[headEnd.upperBound...]
        guard body.count >= length else { return nil }
        let firstLine = lines[0].split(separator: " ")
        return Request(path: firstLine.count > 1 ? String(firstLine[1]) : "", body: Data(body.prefix(length)))
    }

    private func reply(to request: Request) -> Data {
        switch request.path {
        case "/api/version":
            return Self.http("200 OK", Self.line(["version": "0.40.25"]))
        case "/api/show":
            return Self.http("200 OK", Self.line([
                "capabilities": ["completion"],
                "model_info": ["general.architecture": "llama", "llama.context_length": 131_072],
            ]))
        case "/api/chat":
            guard let chat = try? JSONDecoder().decode(ChatBody.self, from: request.body) else {
                return Self.http("400 Bad Request", Self.line(["error": "invalid request"]))
            }
            received.withLock { $0.append(chat.messages.map(\.content).joined(separator: "\n")) }
            return Self.http("200 OK",
                Self.line(["message": ["role": "assistant", "content": answer], "done": false])
                + Self.line(["message": ["role": "assistant", "content": ""], "done": true, "done_reason": "stop",
                             "prompt_eval_count": 100, "eval_count": 100]))
        default:
            return Self.http("404 Not Found", Self.line(["error": "not found"]))
        }
    }

    private static func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object) + Data("\n".utf8)
    }

    private static func http(_ status: String, _ body: Data) -> Data {
        Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
    }
}
