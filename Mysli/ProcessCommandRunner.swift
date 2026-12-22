import Foundation
import os

struct CommandResult: Equatable {
    enum Termination: Equatable {
        case exited(Int32)
        case timedOut
    }
    let termination: Termination
    let stdout: String
    let stderr: String
}

protocol CommandRunning {
    /// `input` becomes the child's stdin; without it, stdin is at end of file.
    /// `searchPath` is the child's whole `PATH`, in order.
    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult
}

final class ProcessCommandRunner: CommandRunning, Sendable {
    private let killGrace: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    /// `sleep` waits out the grace period before SIGKILL.
    init(killGrace: Duration = .seconds(5),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.killGrace = killGrace
        self.sleep = sleep
    }

    @concurrent
    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult {
        let fileManager = FileManager.default
        let runFolder = fileManager.temporaryDirectory
            .appendingPathComponent("mysli-summary-\(UUID().uuidString)", isDirectory: true)
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fileManager.createDirectory(at: runFolder, withIntermediateDirectories: false, attributes: ownerOnly)
        defer { try? fileManager.removeItem(at: runFolder) }
        let emptyWorkingDirectory = runFolder.appendingPathComponent("work", isDirectory: true)
        try fileManager.createDirectory(at: emptyWorkingDirectory, withIntermediateDirectories: false, attributes: ownerOnly)

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // Files, not pipes: a pipe holds 64 KB, and a child that fills it
        // blocks until someone reads, so pipes would need reading while the
        // child runs. The same holds for stdin in the other direction.
        let stdinFile = try input.map { text in
            let file = try UnnamedFile(in: runFolder, name: "stdin")
            defer { try? file.writing.close() }
            try file.writing.write(contentsOf: Data(text.utf8))
            return file
        }
        let stdoutFile = try UnnamedFile(in: runFolder, name: "stdout")
        let stderrFile = try UnnamedFile(in: runFolder, name: "stderr")
        defer {
            try? stdinFile?.reading.close()
            stdoutFile.close()
            stderrFile.close()
        }
        process.standardInput = stdinFile?.reading ?? FileHandle.nullDevice
        process.standardOutput = stdoutFile.writing
        process.standardError = stderrFile.writing
        // So the CLI reads no project files or project instructions, and asks for no
        // workspace trust. It does not stop the user's own instructions, such as
        // ~/.claude/CLAUDE.md: the arguments of `SummaryCLI.invocation` do that.
        process.currentDirectoryURL = emptyWorkingDirectory
        process.environment = ProcessInfo.processInfo.environment
            .merging(["PATH": searchPath.joined(separator: ":")]) { $1 }
        let (exits, exited) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in exited.finish() }

        try Task.checkCancellation()
        try process.run()
        let pid = process.processIdentifier
        let pendingKill = PendingKill()
        let timer = Task {
            // The child does not run while the Mac sleeps, so that time does not count.
            do { try await Task.sleep(for: timeout, clock: .suspending) } catch { return false }
            stop(process, pendingKill: pendingKill)
            return true
        }
        await withTaskCancellationHandler {
            for await _ in exits {}
        } onCancel: {
            stop(process, pendingKill: pendingKill)
        }
        timer.cancel()
        // A SIGKILL is still owed only to commands left in the group. With none left, the group ID is free,
        // and a new process can get it before the grace period ends.
        pendingKill.childEnded(groupIsEmpty: kill(-pid, 0) != 0)
        try Task.checkCancellation()

        let termination: CommandResult.Termination = await timer.value ? .timedOut : .exited(process.terminationStatus)
        return CommandResult(termination: termination,
                             stdout: String(decoding: try stdoutFile.reading.readToEnd() ?? Data(), as: UTF8.self),
                             stderr: String(decoding: try stderrFile.reading.readToEnd() ?? Data(), as: UTF8.self))
    }

    /// SIGTERM lets the CLI clean up. SIGKILL follows for a child that ignores it. Both go to the whole
    /// process group: a command that a login shell or a CLI started stays alive when only its parent gets
    /// the signal. Measured on 2026-12-08: `Process` makes its child the leader of a new group, and the
    /// commands of a shell without a terminal stay in that group.
    private func stop(_ process: Process, pendingKill: PendingKill) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard getpgid(pid) == pid else {
            process.terminate()
            pendingKill.schedule(after: killGrace, sleep: sleep) {
                if process.isRunning { kill(pid, SIGKILL) }
            }
            return
        }
        kill(-pid, SIGTERM)
        pendingKill.schedule(after: killGrace, sleep: sleep) {
            // Not only while the leader runs: the leader can end at SIGTERM and leave a child that ignores it.
            kill(-pid, SIGKILL)
        }
    }
}

/// The SIGKILL that follows SIGTERM after the grace period, for one run.
private final class PendingKill: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var childEnded = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Sends at once when `grace` is zero. Schedules nothing after the child ended or when a kill is pending.
    func schedule(after grace: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void,
                  send: @escaping @Sendable () -> Void) {
        guard grace > .zero else {
            send()
            return
        }
        state.withLock { state in
            guard !state.childEnded, state.task == nil else { return }
            state.task = Task {
                do { try await sleep(grace) } catch { return }
                guard !Task.isCancelled else { return }
                send()
            }
        }
    }

    /// Cancels the pending kill when no process is left to get it.
    func childEnded(groupIsEmpty: Bool) {
        state.withLock { state in
            state.childEnded = true
            if groupIsEmpty { state.task?.cancel() }
        }
    }
}

/// A file that has lost its name before it holds content. The transcript, the notes, and the summary
/// in it go away with the last handle, so a crash, a Force Quit, or a power loss leaves none on disk.
/// Each handle has its own offset, so the reader starts at the first byte after any write.
private struct UnnamedFile {
    let reading: FileHandle
    let writing: FileHandle

    /// Only the owner can open the file during the moment it has a name.
    init(in folder: URL, name: String) throws {
        let path = folder.appendingPathComponent(name).path
        let writingDescriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard writingDescriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(path) }
        let readingDescriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard readingDescriptor >= 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            Darwin.close(writingDescriptor)
            throw POSIXError(code)
        }
        writing = FileHandle(fileDescriptor: writingDescriptor, closeOnDealloc: true)
        reading = FileHandle(fileDescriptor: readingDescriptor, closeOnDealloc: true)
    }

    func close() {
        try? reading.close()
        try? writing.close()
    }
}
