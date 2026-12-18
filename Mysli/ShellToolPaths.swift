import Foundation
import os

/// Where the login shell of the user finds each `SummaryCLI` that is not in `SummaryCLI.userToolDirectories`.
/// An npm install under nvm, fnm, Volta, mise, asdf, or Bun puts a CLI in a folder that only the PATH of that
/// shell has, and a GUI app does not get that PATH. The paths stay in memory.
final class ShellToolPaths: @unchecked Sendable {
    static let timeout: Duration = .seconds(5)
    /// Starts no process until someone calls `lookUp()`, so the test host and previews can read it.
    /// An interactive shell ignores SIGTERM, so a grace period before SIGKILL would only make the timeout longer.
    static let shared = ShellToolPaths(runner: ProcessCommandRunner(killGrace: .zero))
    /// For tests, previews, and the isolated UI-test app. A lookup starts no process and finds nothing.
    static let inert = ShellToolPaths(runner: NoShell())

    private struct State {
        var paths: [SummaryCLI: String] = [:]
        var lookup: Task<Void, Never>?
    }

    private let runner: CommandRunning
    private let timeout: Duration
    private let home: URL
    private let isExecutable: (String) -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())
    @MainActor private var observers: [@MainActor () -> Void] = []

    init(runner: CommandRunning, timeout: Duration = ShellToolPaths.timeout,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isExecutable: @escaping (String) -> Bool = SummaryCLI.isExecutable) {
        self.runner = runner
        self.timeout = timeout
        self.home = home
        self.isExecutable = isExecutable
    }

    /// The path from the last shell answer, or nil.
    func path(for cli: SummaryCLI) -> String? {
        state.withLock { $0.paths[cli] }
    }

    /// Runs on the main actor after a lookup changed a path.
    @MainActor
    func addObserver(_ observer: @escaping @MainActor () -> Void) {
        observers.append(observer)
    }

    /// Asks the login shell for each CLI that is not in the fixed folders. A call during a lookup waits for
    /// that lookup. A timeout, a failed start, or an answer that cannot be read keeps the old paths.
    /// A cancelled caller returns at once, and the lookup continues for the other callers.
    @concurrent
    func lookUp() async {
        let missing = SummaryCLI.allCases.filter { !$0.candidatePaths(home: home).contains(where: isExecutable) }
        guard !missing.isEmpty else { return }
        let lookup = state.withLock { state in
            if let running = state.lookup { return running }
            let started = Task { await self.run(missing) }
            state.lookup = started
            return started
        }
        // `lookup.value` does not return early for a cancelled caller. The iteration of a stream does.
        let (finished, finish) = AsyncStream<Void>.makeStream()
        Task {
            await lookup.value
            finish.finish()
        }
        for await _ in finished {}
    }

    @concurrent
    private func run(_ clis: [SummaryCLI]) async {
        let found = await askShell(for: clis)
        let changed = state.withLock { state in
            state.lookup = nil
            var changed: [(cli: SummaryCLI, path: String?)] = []
            for (cli, path) in found where state.paths[cli] != path {
                state.paths[cli] = path
                changed.append((cli, path))
            }
            return changed
        }
        guard !changed.isEmpty else { return }
        for (cli, path) in changed {
            if let path {
                Log.app.notice("The login shell finds \(cli.rawValue, privacy: .public) at \(path)")
            } else {
                Log.app.notice("The login shell no longer finds \(cli.rawValue, privacy: .public)")
            }
        }
        await notifyObservers()
    }

    @MainActor
    private func notifyObservers() {
        for observer in observers { observer() }
    }

    private func askShell(for clis: [SummaryCLI]) async -> [SummaryCLI: String?] {
        let shell = Self.loginShell(isExecutable: isExecutable)
        let result: CommandResult
        do {
            // Interactive as well as login, because nvm and similar tools set up the PATH only in the
            // startup files of an interactive shell, such as .zshrc.
            result = try await runner.run(executable: URL(fileURLWithPath: shell),
                                          arguments: ["-ilc", Self.command(for: clis)], input: nil,
                                          searchPath: SummaryCLI.systemDirectories, timeout: timeout)
        } catch {
            Log.app.error("Mysli could not start the login shell (\(ErrorTag(error))): \(error.localizedDescription)")
            return [:]
        }
        guard result.termination != .timedOut else {
            Log.app.notice("The login shell took too long, so Mysli keeps the tool paths that it had")
            return [:]
        }
        return Self.paths(in: result.stdout, for: clis, isExecutable: isExecutable)
    }

    static func loginShell(environment: [String: String] = ProcessInfo.processInfo.environment,
                           isExecutable: (String) -> Bool) -> String {
        guard let shell = environment["SHELL"], shell.hasPrefix("/"), isExecutable(shell) else { return "/bin/zsh" }
        return shell
    }

    /// The same text works in zsh, bash, and fish. The startup files of an interactive shell can print text
    /// of their own, so a marker line goes before and after each answer.
    static func command(for clis: [SummaryCLI]) -> String {
        clis.map { cli in
            let markers = markers(for: cli)
            return "echo \(markers.begin); command -v \(cli.rawValue); echo \(markers.end)"
        }.joined(separator: "; ")
    }

    /// A CLI whose markers are missing has no entry, so its old path stays. A CLI with markers gets the path
    /// between them, or nil when the answer is not one line with an absolute path to an executable file.
    /// For an alias or a function, `command -v` prints other text.
    static func paths(in output: String, for clis: [SummaryCLI],
                      isExecutable: (String) -> Bool) -> [SummaryCLI: String?] {
        let lines = output.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var paths: [SummaryCLI: String?] = [:]
        for cli in clis {
            let markers = markers(for: cli)
            guard let begin = lines.firstIndex(of: markers.begin),
                  let end = lines[begin...].firstIndex(of: markers.end) else { continue }
            let answer = lines[(begin + 1)..<end]
            let path = answer.count == 1 ? answer.first : nil
            paths.updateValue(path.flatMap { $0.hasPrefix("/") && isExecutable($0) ? $0 : nil }, forKey: cli)
        }
        return paths
    }

    private static func markers(for cli: SummaryCLI) -> (begin: String, end: String) {
        ("mysli-shell-path-begin-\(cli.rawValue)", "mysli-shell-path-end-\(cli.rawValue)")
    }
}

private struct NoShell: CommandRunning {
    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult {
        CommandResult(termination: .exited(0), stdout: "", stderr: "")
    }
}
