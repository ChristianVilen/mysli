import Foundation

/// Changes the microphone of one running capture. A new update waits until the one before it has an
/// answer or reaches its time limit, and the last request wins. The recording never waits for an update.
@MainActor
final class MicrophoneSwitch {
    typealias Update = @MainActor (String?) async throws -> Void

    /// Capture IDs. Nil is the system default.
    private enum InUse: Equatable {
        case known(String?)
        /// An update got no answer in time, or its answer came after a newer update was sent.
        case unknown
    }

    private let captureID: (String) -> String?
    private let limit: @MainActor (@escaping @MainActor () -> Void) -> Void
    private let log: Log
    private let onChanged: @MainActor () -> Void
    /// Nil after `stop()`.
    private var update: Update?
    private var requested: String?
    private var inUse: InUse
    private var lastAttempt = 0
    /// The attempt that has neither an answer nor reached its limit.
    private var pendingAttempt: Int?

    /// `onChanged` runs after each change, and also when macOS can have changed the microphone without an answer.
    init(from applied: String?, captureID: @escaping (String) -> String?, update: @escaping Update,
         limit: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void,
         log: Log, onChanged: @escaping @MainActor () -> Void) {
        requested = applied
        inUse = .known(applied)
        self.captureID = captureID
        self.update = update
        self.limit = limit
        self.log = log
        self.onChanged = onChanged
    }

    /// `uid` is a CoreAudio UID. After a failure or a time limit, a new request tries again.
    func request(_ uid: String?) {
        requested = uid.flatMap(captureID)
        sendIfNeeded()
    }

    func stop() {
        update = nil
        pendingAttempt = nil
    }

    private func sendIfNeeded() {
        guard let update, pendingAttempt == nil, inUse != .known(requested) else { return }
        lastAttempt += 1
        let attempt = lastAttempt
        let id = requested
        pendingAttempt = attempt
        Task { [weak self] in
            do {
                try await update(id)
                self?.succeeded(attempt, id: id)
            } catch {
                self?.failed(attempt, id: id, error: error)
            }
        }
        limit { [weak self] in self?.reachedLimit(attempt, id: id) }
    }

    private func succeeded(_ attempt: Int, id: String?) {
        guard update != nil else { return }
        let isLate = pendingAttempt != attempt
        if !isLate { pendingAttempt = nil }
        // After a newer update, nobody knows which one macOS applied last.
        inUse = attempt == lastAttempt ? .known(id) : .unknown
        onChanged()
        if isLate {
            log.notice("The recording changed to the \(Self.name(id), privacy: .public) after the time limit")
        } else {
            log.notice("The recording changed to the \(Self.name(id), privacy: .public)")
        }
        sendIfNeeded()
    }

    private func failed(_ attempt: Int, id: String?, error: any Error) {
        guard update != nil else { return }
        log.error("The recording could not change to the \(Self.name(id), privacy: .public): \(ErrorTag(error))")
        guard pendingAttempt == attempt else { return }
        pendingAttempt = nil
        if requested != id { sendIfNeeded() }
    }

    private func reachedLimit(_ attempt: Int, id: String?) {
        guard pendingAttempt == attempt else { return }
        pendingAttempt = nil
        inUse = .unknown
        log.error("macOS did not answer the change to the \(Self.name(id), privacy: .public) in time")
        onChanged()
        if requested != id { sendIfNeeded() }
    }

    /// For the log. Never the ID: it can hold the name of the device.
    private static func name(_ id: String?) -> String {
        id == nil ? "system default" : "chosen microphone"
    }
}
