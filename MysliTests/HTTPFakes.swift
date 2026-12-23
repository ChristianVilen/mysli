import Foundation
import os
@testable import Mysli

/// Records every request and answers each with the same reply. Without `reply` or `fail`, it answers
/// 404 "not faked".
final class FakeHTTPTransport: HTTPTransport {
    private struct State {
        var requests: [URLRequest] = []
        var result: Result<(status: Int, body: Data), Error> = .success((404, Data(#"{"error":{"message":"not faked"}}"#.utf8)))
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var requests: [URLRequest] { state.withLock { $0.requests } }

    func reply(status: Int, json: String) {
        state.withLock { $0.result = .success((status, Data(json.utf8))) }
    }

    func fail(with error: Error) {
        state.withLock { $0.result = .failure(error) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let result = state.withLock { state in
            state.requests.append(request)
            return state.result
        }
        let reply = try result.get()
        return (reply.body, HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

/// An Ollama server that answers per path. The shape of a normal reply of each path was seen in a real run of
/// 0.40.25 with an MLX model on 2026-12-23 (`RealOllamaTests`). The errors in the stream, the cloud fields, and
/// a missing model come only from the Ollama source (api/types.go and server/routes.go, 0.12.6 and the source
/// of 2026-12-23). A path without a reply fails to connect.
final class FakeOllamaTransport: HTTPTransport {
    static let localShow = #"{"capabilities":["completion"],"model_info":{"general.architecture":"llama","llama.context_length":131072,"llama.rope.freq_base":10000.5,"tokenizer.ggml.tokens":null}}"#

    private struct State {
        var requests: [URLRequest] = []
        var replies: [String: Result<(status: Int, body: String), Error>]
    }

    private let state: OSAllocatedUnfairLock<State>

    init(version: String = "0.12.6", tags: String = #"{"models":[]}"#, show: String = localShow, chat: String = "") {
        state = OSAllocatedUnfairLock(initialState: State(replies: [
            "/api/version": .success((200, #"{"version":"\#(version)"}"#)),
            "/api/tags": .success((200, tags)),
            "/api/show": .success((200, show)),
            "/api/chat": .success((200, chat)),
        ]))
    }

    /// The Ollama source leaves `prompt_eval_count` and `eval_count` out when they are 0.
    static func stream(_ parts: [String], thinking: String = "", doneReason: String = "stop",
                       promptTokens: Int = 0, replyTokens: Int = 0) -> String {
        func line(_ object: [String: Any]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
        }
        let thoughts = thinking.isEmpty ? "" : line(["message": ["role": "assistant", "content": "", "thinking": thinking], "done": false])
        var last: [String: Any] = ["message": ["role": "assistant", "content": ""], "done": true, "done_reason": doneReason]
        if promptTokens > 0 { last["prompt_eval_count"] = promptTokens }
        if replyTokens > 0 { last["eval_count"] = replyTokens }
        return thoughts + parts.map { line(["message": ["role": "assistant", "content": $0], "done": false]) }.joined() + line(last)
    }

    var requests: [URLRequest] { state.withLock { $0.requests } }
    var paths: [String] { requests.compactMap { $0.url?.path } }

    func reply(_ path: String, status: Int = 200, _ body: String) {
        state.withLock { $0.replies[path] = .success((status, body)) }
    }

    func fail(_ path: String, with error: Error) {
        state.withLock { $0.replies[path] = .failure(error) }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let result = state.withLock { state in
            state.requests.append(request)
            return state.replies[request.url!.path] ?? .failure(URLError(.cannotConnectToHost))
        }
        let reply = try result.get()
        return (Data(reply.body.utf8),
                HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

/// Holds one request without a reply until its task is cancelled.
final class HangingHTTPTransport: HTTPTransport {
    private struct State {
        var requests: [URLRequest] = []
        var reply: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var cancelled = false
        var sentWaiters: [CheckedContinuation<Void, Never>] = []
        var cancelWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var requests: [URLRequest] { state.withLock { $0.requests } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (cancelled, waiters) = state.withLock { state in
                    state.requests.append(request)
                    if !state.cancelled { state.reply = continuation }
                    defer { state.sentWaiters = [] }
                    return (state.cancelled, state.sentWaiters)
                }
                waiters.forEach { $0.resume() }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let (reply, waiters) = state.withLock { state in
                state.cancelled = true
                defer { state.reply = nil; state.cancelWaiters = [] }
                return (state.reply, state.cancelWaiters)
            }
            reply?.resume(throwing: CancellationError())
            waiters.forEach { $0.resume() }
        }
    }

    func waitForRequest() async {
        await withCheckedContinuation { continuation in
            let sent = state.withLock { state in
                if state.requests.isEmpty { state.sentWaiters.append(continuation) }
                return !state.requests.isEmpty
            }
            if sent { continuation.resume() }
        }
    }

    func waitForCancellation() async {
        await withCheckedContinuation { continuation in
            let cancelled = state.withLock { state in
                if !state.cancelled { state.cancelWaiters.append(continuation) }
                return state.cancelled
            }
            if cancelled { continuation.resume() }
        }
    }
}

/// Every header of the request, with its name in lowercase. URLRequest changes the case of some names.
func headers(_ request: URLRequest) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
}

/// The JSON of a request body or a literal, for a comparison that ignores key order and spacing.
func jsonObject(_ data: Data?) throws -> NSDictionary {
    guard let data, let object = try JSONSerialization.jsonObject(with: data) as? NSDictionary else {
        throw CocoaError(.coderReadCorrupt)
    }
    return object
}

func jsonObject(_ text: String) throws -> NSDictionary {
    try jsonObject(Data(text.utf8))
}
