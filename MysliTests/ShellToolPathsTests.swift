import Foundation
import Testing
@testable import Mysli

@MainActor
final class ShellToolPathsTests {
    private let home: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("shell-paths-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    private func answer(_ text: String) -> Result<CommandResult, Error> {
        .success(CommandResult(termination: .exited(0), stdout: text, stderr: ""))
    }

    private let both = "mysli-shell-path-begin-agy\n/x/agy\nmysli-shell-path-end-agy\n"
        + "mysli-shell-path-begin-claude\n/x/claude\nmysli-shell-path-end-claude\n"

    private func makePaths(_ runner: ScriptedShell, isExecutable: @escaping (String) -> Bool = { $0.hasPrefix("/x/") })
        -> ShellToolPaths {
        ShellToolPaths(runner: runner, home: home, isExecutable: isExecutable)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() {
            await Task.yield()
        }
    }

    @Test func `The command for Claude is pinned`() {
        #expect(ShellToolPaths.command(for: [.claude])
                == "echo mysli-shell-path-begin-claude; command -v claude; echo mysli-shell-path-end-claude")
        #expect(ShellToolPaths.command(for: [.antigravity, .claude])
                == "echo mysli-shell-path-begin-agy; command -v agy; echo mysli-shell-path-end-agy; "
                + "echo mysli-shell-path-begin-claude; command -v claude; echo mysli-shell-path-end-claude")
    }

    @Test func `Look up runs the login shell with an interactive login command`() async {
        let runner = ScriptedShell(answer(both))

        await makePaths(runner).lookUp()

        #expect(runner.calls.count == 1)
        #expect(runner.calls.first?.arguments == ["-ilc", ShellToolPaths.command(for: SummaryCLI.allCases)])
        #expect(runner.calls.first?.executable.path == "/bin/zsh")
    }

    @Test func `A path between the markers is found among other startup text`() {
        let output = "Welcome\nmysli-shell-path-begin-agy\n/x/agy\nmysli-shell-path-end-agy\nnoise\n"
            + "mysli-shell-path-begin-claude\n  /x/claude  \nmysli-shell-path-end-claude\nbye\n"

        let paths = ShellToolPaths.paths(in: output, for: SummaryCLI.allCases, isExecutable: { $0.hasPrefix("/x/") })

        #expect(paths == [.antigravity: "/x/agy", .claude: "/x/claude"])
    }

    @Test func `An answer that is not one executable path gives nil`() throws {
        let alias = "mysli-shell-path-begin-claude\nalias claude=something\nmysli-shell-path-end-claude\n"
        let two = "mysli-shell-path-begin-claude\n/x/claude\n/x/other\nmysli-shell-path-end-claude\n"
        let empty = "mysli-shell-path-begin-claude\nmysli-shell-path-end-claude\n"
        let notExecutable = "mysli-shell-path-begin-claude\n/y/claude\nmysli-shell-path-end-claude\n"

        for output in [alias, two, empty, notExecutable] {
            let paths = ShellToolPaths.paths(in: output, for: [.claude], isExecutable: { $0.hasPrefix("/x/") })
            #expect(paths.count == 1)
            let entry = try #require(paths[.claude])
            #expect(entry == nil)
        }
    }

    @Test func `A CLI without markers gets no entry`() {
        let output = "mysli-shell-path-begin-agy\n/x/agy\nmysli-shell-path-end-agy\nmysli-shell-path-begin-claude\n/x/claude\n"

        let paths = ShellToolPaths.paths(in: output, for: SummaryCLI.allCases, isExecutable: { $0.hasPrefix("/x/") })

        #expect(paths == [.antigravity: "/x/agy"])
    }

    @Test func `Look up then path returns the shell answer`() async {
        let paths = makePaths(ScriptedShell(answer(both)))

        await paths.lookUp()

        #expect(paths.path(for: .claude) == "/x/claude")
        #expect(paths.path(for: .antigravity) == "/x/agy")
    }

    @Test func `A timed out look up keeps the old path`() async {
        let runner = ScriptedShell(answer(both))
        let paths = makePaths(runner)
        await paths.lookUp()
        runner.result = .success(CommandResult(termination: .timedOut, stdout: "", stderr: ""))

        await paths.lookUp()

        #expect(runner.calls.count == 2)
        #expect(paths.path(for: .claude) == "/x/claude")
    }

    @Test func `A CLI in the fixed folders is not asked for`() async {
        let runner = ScriptedShell(answer("mysli-shell-path-begin-claude\n/x/claude\nmysli-shell-path-end-claude\n"))
        let inFixedFolder = SummaryCLI.antigravity.candidatePaths(home: home)[0]
        let paths = makePaths(runner) { $0 == inFixedFolder || $0.hasPrefix("/x/") }

        await paths.lookUp()

        #expect(runner.calls.first?.arguments == ["-ilc", ShellToolPaths.command(for: [.claude])])
        #expect(paths.path(for: .claude) == "/x/claude")
    }

    @Test func `No process starts when every CLI is in the fixed folders`() async {
        let runner = ScriptedShell(answer(both))
        let fixed = Set(SummaryCLI.allCases.flatMap { $0.candidatePaths(home: home) })
        let paths = makePaths(runner) { fixed.contains($0) }

        await paths.lookUp()

        #expect(runner.calls.isEmpty)
    }

    @Test func `The login shell is the SHELL variable when it is an absolute executable path`() {
        #expect(ShellToolPaths.loginShell(environment: ["SHELL": "/opt/fish"], isExecutable: { $0 == "/opt/fish" }) == "/opt/fish")
        #expect(ShellToolPaths.loginShell(environment: ["SHELL": "/opt/fish"], isExecutable: { _ in false }) == "/bin/zsh")
        #expect(ShellToolPaths.loginShell(environment: ["SHELL": "fish"], isExecutable: { _ in true }) == "/bin/zsh")
        #expect(ShellToolPaths.loginShell(environment: [:], isExecutable: { _ in true }) == "/bin/zsh")
    }

    @Test func `A second look up during a running one starts no second process`() async {
        let runner = ScriptedShell(answer(both), gated: true)
        let paths = makePaths(runner)
        let first = Task { await paths.lookUp() }
        await waitUntil { runner.calls.count == 1 }

        let second = Task { await paths.lookUp() }
        for _ in 0..<20 { await Task.yield() }
        runner.open()
        await first.value
        await second.value

        #expect(runner.calls.count == 1)
        #expect(paths.path(for: .claude) == "/x/claude")
    }

    @Test func `A cancelled caller returns at once and the look up continues for others`() async {
        let runner = ScriptedShell(answer(both), gated: true)
        let paths = makePaths(runner)
        let caller = Task { await paths.lookUp() }
        await waitUntil { runner.calls.count == 1 }

        caller.cancel()
        await caller.value

        #expect(paths.path(for: .claude) == nil)
        runner.open()
        await waitUntil { paths.path(for: .claude) != nil }
        #expect(paths.path(for: .claude) == "/x/claude")
        #expect(runner.calls.count == 1)
    }
}

private final class ScriptedShell: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _result: Result<CommandResult, Error>
    private var _calls: [(executable: URL, arguments: [String])] = []
    private let gate = AsyncStream<Void>.makeStream()

    init(_ result: Result<CommandResult, Error>, gated: Bool = false) {
        _result = result
        if !gated { gate.continuation.finish() }
    }

    var result: Result<CommandResult, Error> {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }

    var calls: [(executable: URL, arguments: [String])] { lock.withLock { _calls } }

    func open() { gate.continuation.finish() }

    func run(executable: URL, arguments: [String], input: String?, searchPath: [String],
             timeout: Duration) async throws -> CommandResult {
        lock.withLock { _calls.append((executable, arguments)) }
        for await _ in gate.stream {}
        return try result.get()
    }
}
