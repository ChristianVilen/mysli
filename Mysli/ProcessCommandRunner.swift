import Foundation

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

final class ProcessCommandRunner: CommandRunning {
    private let killGrace: Duration

    init(killGrace: Duration = .seconds(5)) {
        self.killGrace = killGrace
    }

    @concurrent
    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult {
        let fileManager = FileManager.default
        let runFolder = fileManager.temporaryDirectory
            .appendingPathComponent("mysli-summary-\(UUID().uuidString)", isDirectory: true)
        let emptyWorkingDirectory = runFolder.appendingPathComponent("work", isDirectory: true)
        try fileManager.createDirectory(at: emptyWorkingDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: runFolder) }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // Files, not pipes: a pipe holds 64 KB, and a child that fills it
        // blocks until someone reads, so pipes would need reading while the
        // child runs. The same holds for stdin in the other direction.
        let stdinFile = try input.map { text in
            let file = try UnnamedFile(in: runFolder, name: "stdin")
            try file.writing.write(contentsOf: Data(text.utf8))
            return file
        }
        let stdoutFile = try UnnamedFile(in: runFolder, name: "stdout")
        let stderrFile = try UnnamedFile(in: runFolder, name: "stderr")
        defer {
            stdinFile?.close()
            stdoutFile.close()
            stderrFile.close()
        }
        process.standardInput = stdinFile?.reading ?? FileHandle.nullDevice
        process.standardOutput = stdoutFile.writing
        process.standardError = stderrFile.writing
        // So the CLI reads no project files or instructions (such as
        // CLAUDE.md) and asks for no workspace trust.
        process.currentDirectoryURL = emptyWorkingDirectory
        process.environment = ProcessInfo.processInfo.environment
            .merging(["PATH": searchPath.joined(separator: ":")]) { $1 }
        let (exits, exited) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in exited.finish() }

        try Task.checkCancellation()
        try process.run()
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return false }
            stop(process)
            return true
        }
        await withTaskCancellationHandler {
            for await _ in exits {}
        } onCancel: {
            stop(process)
        }
        timer.cancel()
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
    private func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard getpgid(pid) == pid else {
            process.terminate()
            let grace = killGrace
            Task {
                try? await Task.sleep(for: grace)
                if process.isRunning { kill(pid, SIGKILL) }
            }
            return
        }
        kill(-pid, SIGTERM)
        let grace = killGrace
        Task {
            try? await Task.sleep(for: grace)
            // Not only while the leader runs: the leader can end at SIGTERM and leave a child that ignores it.
            kill(-pid, SIGKILL)
        }
    }
}

/// A file that has lost its name before it holds content. The transcript, the notes, and the summary
/// in it go away with the last handle, so a crash, a Force Quit, or a power loss leaves none on disk.
/// Each handle has its own offset, so the reader starts at the first byte after any write.
private struct UnnamedFile {
    let reading: FileHandle
    let writing: FileHandle

    init(in folder: URL, name: String) throws {
        let url = folder.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { unlink(url.path) }
        writing = try FileHandle(forWritingTo: url)
        reading = try FileHandle(forReadingFrom: url)
    }

    func close() {
        try? reading.close()
        try? writing.close()
    }
}
