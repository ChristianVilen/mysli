import Foundation

/// `<name>/` exists only when the model is complete: that is the only install
/// state. A download writes `.<name>.partial/`, which the next download
/// continues in, and holds `.lock`, because the hub downloader appends to
/// fixed `.incomplete` paths that two Mysli processes would corrupt.
struct ModelInstall {
    let root: URL
    let name: String
    let label: String
    /// About how much a download of the model gets, for the text that tells the user.
    var downloadBytes: Int64 = 0
    /// How long `install` waits while another Mysli holds the lock.
    var lockWait: Duration = .zero
    var lockRetryInterval: Duration = .milliseconds(250)

    var folder: URL { root.appendingPathComponent(name, isDirectory: true) }
    private var partial: URL { root.appendingPathComponent(".\(name).partial", isDirectory: true) }
    /// Where `remove` renames the model before it deletes it.
    private var removing: URL { root.appendingPathComponent(".\(name).removing", isDirectory: true) }
    private var key: String { folder.standardizedFileURL.path }

    var isInstalled: Bool { FileManager.default.fileExists(atPath: folder.path) }

    /// The model, a partial download, or what a stopped `remove` left.
    var hasFiles: Bool { [folder, partial, removing].contains { FileManager.default.fileExists(atPath: $0.path) } }

    /// Calls `download` only while this Mysli holds the lock and the model is
    /// still missing. A failed or cancelled `download` keeps the partial folder.
    /// While this Mysli already installs the model, waits for that install and downloads nothing.
    /// `onStart` runs once, right before the download starts or when the wait for one starts.
    @concurrent
    func install(onStart: @MainActor () -> Void = {}, using download: (URL) async throws -> Void) async throws {
        var started = false
        while !installsInProgress.claim(key) {
            if !started {
                started = true
                await onStart()
            }
            switch await installsInProgress.waitForRunning(key) {
            case .installed: return
            case .failed(let message): throw MeetingStepError(message)
            case .cancelled: throw CancellationError()
            case .stopped: continue
            }
        }
        var outcome = InstallsInProgress.Outcome.stopped
        defer { installsInProgress.finish(key, outcome) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            excludeFromBackup()
            guard let lock = try await acquireLock() else {
                outcome = .installed
                return
            }
            defer { lock.release() }
            // Another Mysli can install the model and release the lock before this one gets it.
            guard !isInstalled else {
                outcome = .installed
                return
            }
            if !started { await onStart() }
            try await download(partial)
            try FileManager.default.moveItem(at: partial, to: folder)
            outcome = .installed
        } catch {
            // URLSession reports a cancelled download as URLError(.cancelled), so the task is asked.
            if !Task.isCancelled { outcome = .failed(error.localizedDescription) }
            throw error
        }
    }

    /// Deletes the model and its partial download for good, not to the Trash. Throws, and deletes
    /// nothing, while this Mysli or another one installs the model.
    @concurrent
    func remove() async throws {
        guard installsInProgress.claim(key) else { throw MeetingStepError("Mysli is downloading the \(label) model.") }
        defer { installsInProgress.finish(key, .stopped) }
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let lock: FileLock
        do {
            lock = try acquireLockOnce()
        } catch FileLockError.held {
            throw heldError
        }
        defer { lock.release() }
        let files = FileManager.default
        if files.fileExists(atPath: removing.path) { try files.removeItem(at: removing) }
        // A rename first, so that a stop in the middle never leaves part of a model where `isInstalled` looks.
        if isInstalled { try files.moveItem(at: folder, to: removing) }
        for url in [removing, partial] where files.fileExists(atPath: url.path) {
            try files.removeItem(at: url)
        }
    }

    /// The bytes that the model, its partial download, and what a stopped `remove` left take on disk.
    func sizeOnDisk() -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        var total: Int64 = 0
        for url in [folder, partial, removing] {
            guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { continue }
            for case let file as URL in files {
                guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
                total += Int64(values.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }

    /// Nil if another Mysli installed the model while holding the lock.
    private func acquireLock() async throws -> FileLock? {
        let clock = ContinuousClock()
        let deadline = clock.now + lockWait
        while true {
            do {
                return try acquireLockOnce()
            } catch FileLockError.held {
                if isInstalled { return nil }
                guard clock.now < deadline else { throw heldError }
                try await Task.sleep(for: lockRetryInterval)
            }
        }
    }

    /// Throws `FileLockError.held` while another Mysli holds the lock.
    private func acquireLockOnce() throws -> FileLock {
        do {
            return try FileLock.acquire(at: root.appendingPathComponent(".lock"))
        } catch FileLockError.failed(let reason) {
            throw MeetingStepError("Mysli could not lock the \(label) models folder \(root.path): \(reason).")
        }
    }

    private var heldError: MeetingStepError { MeetingStepError("Another Mysli is downloading the \(label) model.") }

    func excludeFromBackup() {
        var folder = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try folder.setResourceValues(values)
        } catch {
            Log.meeting.error("Could not exclude the \(label, privacy: .public) model cache from backups (code \((error as NSError).code)): \(error.localizedDescription)")
        }
    }
}

/// The installs and removals that run in this Mysli, by model folder. The file lock cannot do this:
/// this Mysli would find its own lock held and fail as if another Mysli downloaded the model.
private let installsInProgress = InstallsInProgress()

private final class InstallsInProgress: @unchecked Sendable {
    enum Outcome { case installed, failed(String), stopped, cancelled }

    private let lock = NSLock()
    private var waiters: [String: [UUID: CheckedContinuation<Outcome, Never>]] = [:]

    /// True when the caller now runs the install or removal of `key` and must call `finish`.
    func claim(_ key: String) -> Bool {
        lock.withLock {
            guard waiters[key] == nil else { return false }
            waiters[key] = [:]
            return true
        }
    }

    func finish(_ key: String, _ outcome: Outcome) {
        let waiting = lock.withLock { waiters.removeValue(forKey: key) } ?? [:]
        for waiter in waiting.values { waiter.resume(returning: outcome) }
    }

    /// The outcome of what runs for `key`. `.stopped` when nothing runs any more.
    func waitForRunning(_ key: String) async -> Outcome {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now: Outcome? = lock.withLock {
                    guard waiters[key] != nil else { return .stopped }
                    guard !Task.isCancelled else { return .cancelled }
                    waiters[key]?[id] = continuation
                    return nil
                }
                if let now { continuation.resume(returning: now) }
            }
        } onCancel: {
            let waiter = lock.withLock { waiters[key]?.removeValue(forKey: id) }
            waiter?.resume(returning: .cancelled)
        }
    }
}
