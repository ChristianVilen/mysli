import Foundation
import os

@MainActor
protocol DictationClaudeChild: AnyObject {
    func prepareContent(_ request: DictationPolishRequest) throws -> String
    func send(_ content: String, receive: @escaping @MainActor (Result<String, Error>) -> Void)
    func retire(_ reaped: @escaping @MainActor () -> Void)
}

extension DictationClaudeChild {
    func prepareContent(_ request: DictationPolishRequest) throws -> String {
        try DictationClaudeWire.content(request)
    }
}

@MainActor
final class DictationPolisher: DictationPolishing {
    private final class Preparation {
        var task: Task<Void, Never>?
    }

    private final class Request {
        let child: any DictationClaudeChild
        let baseline: PasteText
        let isEnglish: Bool
        let chars: Int
        let toolName: String
        let startedAt: TimeInterval
        let deadline: TimeInterval
        let continuation: CheckedContinuation<DictationPolishResult, Never>
        let cancelled: OSAllocatedUnfairLock<Bool>
        var cancelDeadline: (() -> Void)?

        init(child: any DictationClaudeChild, baseline: PasteText, isEnglish: Bool,
             toolName: String, startedAt: TimeInterval, deadline: TimeInterval,
             continuation: CheckedContinuation<DictationPolishResult, Never>, cancelled: OSAllocatedUnfairLock<Bool>) {
            self.child = child
            self.baseline = baseline
            self.isEnglish = isEnglish
            self.chars = baseline.value.count
            self.toolName = toolName
            self.startedAt = startedAt
            self.deadline = deadline
            self.continuation = continuation
            self.cancelled = cancelled
        }
    }

    private let launch: () async throws -> any DictationClaudeChild
    private let schedule: DictationSchedule
    private let tool: @MainActor () -> DictationPolishTool?
    private let now: () -> TimeInterval
    private let log: Log
    private var enabled = false
    private var preparation: Preparation?
    private var idle: (any DictationClaudeChild)?
    private var active: Request?
    private var retiring = 0
    private var launching = 0
    private var launchFailure: DictationPolishFailure?

    init(launch: @escaping () async throws -> any DictationClaudeChild,
         schedule: @escaping DictationSchedule = { DictationTimer.schedule($0, $1) },
         tool: @escaping @MainActor () -> DictationPolishTool? = { nil },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         log: Log = .dictation) {
        self.launch = launch
        self.schedule = schedule
        self.tool = tool
        self.now = now
        self.log = log
    }

    static func deadline(for text: PasteText) -> TimeInterval {
        let extra = max(0, text.value.count - 150)
        return min(10.0, 2.5 + Double(extra) / 100.0)
    }

    func prepare() async {
        guard !Task.isCancelled else { return }
        enabled = true
        await prepareIfEnabled()
    }

    private func prepareIfEnabled() async {
        guard enabled, idle == nil, active == nil else { return }
        if let preparation { await preparation.task?.value; return }
        guard retiring + launching < 2 else { return }
        let pending = Preparation()
        preparation = pending
        launching += 1
        pending.task = Task { [weak self, launch] in
            let child: (any DictationClaudeChild)?
            let failure: DictationPolishFailure?
            do { child = try await launch(); failure = nil }
            catch { child = nil; failure = DictationPolishFailure(error) }
            guard let self else { child?.retire({}); return }
            self.launching -= 1
            guard self.preparation === pending, self.enabled else {
                if let child { self.retire(child) }
                self.startSuccessor()
                return
            }
            self.preparation = nil
            self.idle = child
            self.launchFailure = failure
        }
        await pending.task?.value
    }

    func polish(_ request: DictationPolishRequest) async -> DictationPolishResult {
        guard !Task.isCancelled, enabled, active == nil, let child = idle else {
            startSuccessor()
            return .unavailable(noChildReason)
        }
        let content: String
        do { content = try child.prepareContent(request) }
        catch {
            startSuccessor()
            return .unavailable(DictationPolishFailure(error))
        }
        idle = nil
        let startedAt = now()
        let deadline = Self.deadline(for: request.localText)
        let toolName = tool()?.rawValue ?? "unknown"
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let pending = Request(child: child, baseline: request.localText, isEnglish: request.isEnglish,
                                      toolName: toolName, startedAt: startedAt, deadline: deadline,
                                      continuation: continuation, cancelled: cancelled)
                active = pending
                pending.cancelDeadline = schedule(deadline) { [weak self, weak pending] in
                    guard let pending else { return }
                    self?.finish(pending, .unavailable(.timedOut))
                }
                child.send(content) { [weak self, weak pending] result in
                    guard let self, let pending else { return }
                    switch result {
                    case .success(let output):
                        let accepted = DictationText.accept(output, baseline: pending.baseline, isEnglish: pending.isEnglish)
                        self.finish(pending, accepted.map(DictationPolishResult.polished) ?? .unavailable(.rejected))
                    case .failure(let error):
                        self.finish(pending, .unavailable(DictationPolishFailure(error)))
                    }
                }
                if Task.isCancelled { finish(pending, .unavailable(.cancelled)) }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Task { @MainActor [weak self, weak child] in
                guard let self, let child, let pending = self.active, pending.child === child else { return }
                self.finish(pending, .unavailable(.cancelled))
            }
        }
    }

    private var noChildReason: DictationPolishFailure {
        if Task.isCancelled { return .cancelled }
        guard enabled, active == nil, let launchFailure else { return .notReady }
        return launchFailure
    }

    func stop() {
        enabled = false
        preparation?.task?.cancel()
        preparation = nil
        if let pending = active { finish(pending, .unavailable(.cancelled)) }
        if let child = idle { idle = nil; retire(child) }
    }

    /// A child keeps the path that `launch` chose for it, so a change of path replaces the idle child.
    /// The active request keeps its child, and `finish` launches the next one.
    func replaceIdleChild() {
        preparation = nil
        if let child = idle { idle = nil; retire(child) }
        startSuccessor()
    }

    /// Starts a child only when enabled and no child is idle, active, or already launching.
    func retryIfNeeded() {
        startSuccessor()
    }

    private func finish(_ pending: Request, _ result: DictationPolishResult) {
        guard active === pending else { return }
        active = nil
        pending.cancelDeadline?()
        let finalResult: DictationPolishResult = pending.cancelled.withLock { $0 } ? .unavailable(.cancelled) : result
        let elapsedMs = max(0, Int(((now() - pending.startedAt) * 1000).rounded()))
        let deadlineText = String(format: "%.1f", pending.deadline)
        switch finalResult {
        case .polished:
            log.info("Polished dictation: tool=\(pending.toolName, privacy: .public), chars=\(pending.chars), elapsed=\(elapsedMs) ms, deadline=\(deadlineText, privacy: .public) s")
        case .unavailable(let failure):
            log.info("Polish finished without result: tool=\(pending.toolName, privacy: .public), chars=\(pending.chars), elapsed=\(elapsedMs) ms, deadline=\(deadlineText, privacy: .public) s, outcome=\(failure)")
        }
        pending.continuation.resume(returning: finalResult)
        retire(pending.child)
        startSuccessor()
    }

    private func retire(_ child: any DictationClaudeChild) {
        retiring += 1
        child.retire { [weak self] in
            guard let self else { return }
            self.retiring -= 1
            self.startSuccessor()
        }
    }

    private func startSuccessor() {
        guard enabled else { return }
        Task { [weak self] in await self?.prepareIfEnabled() }
    }
}

/// A child can also report a reason directly, such as `.notReady` when no Claude key is saved at the send.
extension DictationPolishFailure: Error {
    init(_ error: any Error) {
        if let failure = error as? DictationPolishFailure {
            self = failure
            return
        }
        if let error = error as? LLMError {
            self = Self(error, provider: .anthropic)
            return
        }
        if let error = error as? OnDevicePolishError {
            self = Self(error)
            return
        }
        switch error as? DictationClaudeFailure {
        case .notInstalled?: self = .notInstalled
        case .notLoggedIn?: self = .notLoggedIn
        case .unavailable?, nil: self = .couldNotStart
        case .ended?: self = .ended
        case .malformed?: self = .unreadable
        case .limit?: self = .tooLong
        }
    }

    init(_ error: OnDevicePolishError) {
        switch error {
        case .unavailable: self = .notReady
        case .contextWindowExceeded: self = .tooLong
        case .unsupportedLanguage: self = .onDeviceUnsupportedLanguage
        case .refused: self = .onDeviceRefused
        case .failed: self = .onDeviceFailed
        }
    }

    init(_ error: LLMError, provider: LLMProvider = .anthropic) {
        switch error {
        case .invalidKey: self = .keyRejected(provider)
        case .rateLimited: self = .apiLimited
        case .unavailable: self = .apiUnavailable
        case .network: self = .apiUnreachable
        case .rejected: self = .apiRequestRejected
        case .refused: self = .apiRefused
        case .timedOut: self = .timedOut
        case .truncated, .unreadableReply: self = .unreadable
        }
    }
}
