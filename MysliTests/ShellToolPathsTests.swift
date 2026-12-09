import XCTest
@testable import Mysli

@MainActor
final class ShellToolPathsTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = try makeTemporaryDirectory()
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

    func testTheCommandForClaudeIsPinned() {
        XCTAssertEqual(ShellToolPaths.command(for: [.claude]),
                       "echo mysli-shell-path-begin-claude; command -v claude; echo mysli-shell-path-end-claude")
        XCTAssertEqual(ShellToolPaths.command(for: [.antigravity, .claude]),
                       "echo mysli-shell-path-begin-agy; command -v agy; echo mysli-shell-path-end-agy; "
                       + "echo mysli-shell-path-begin-claude; command -v claude; echo mysli-shell-path-end-claude")
    }

    func testLookUpRunsTheLoginShellWithAnInteractiveLoginCommand() async {
        let runner = ScriptedShell(answer(both))

        await makePaths(runner).lookUp()

        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(runner.calls.first?.arguments, ["-ilc", ShellToolPaths.command(for: SummaryCLI.allCases)])
        XCTAssertEqual(runner.calls.first?.executable.path, "/bin/zsh")
    }

    func testAPathBetweenTheMarkersIsFoundAmongOtherStartupText() {
        let output = "Welcome\nmysli-shell-path-begin-agy\n/x/agy\nmysli-shell-path-end-agy\nnoise\n"
            + "mysli-shell-path-begin-claude\n  /x/claude  \nmysli-shell-path-end-claude\nbye\n"

        let paths = ShellToolPaths.paths(in: output, for: SummaryCLI.allCases, isExecutable: { $0.hasPrefix("/x/") })

        XCTAssertEqual(paths, [.antigravity: "/x/agy", .claude: "/x/claude"])
    }

    func testAnAnswerThatIsNotOneExecutablePathGivesNil() throws {
        let alias = "mysli-shell-path-begin-claude\nalias claude=something\nmysli-shell-path-end-claude\n"
        let two = "mysli-shell-path-begin-claude\n/x/claude\n/x/other\nmysli-shell-path-end-claude\n"
        let empty = "mysli-shell-path-begin-claude\nmysli-shell-path-end-claude\n"
        let notExecutable = "mysli-shell-path-begin-claude\n/y/claude\nmysli-shell-path-end-claude\n"

        for output in [alias, two, empty, notExecutable] {
            let paths = ShellToolPaths.paths(in: output, for: [.claude], isExecutable: { $0.hasPrefix("/x/") })
            XCTAssertEqual(paths.count, 1, output)
            let entry = try XCTUnwrap(paths[.claude], "the entry exists: \(output)")
            XCTAssertNil(entry, output)
        }
    }

    func testACLIWithoutMarkersGetsNoEntry() {
        let output = "mysli-shell-path-begin-agy\n/x/agy\nmysli-shell-path-end-agy\nmysli-shell-path-begin-claude\n/x/claude\n"

        let paths = ShellToolPaths.paths(in: output, for: SummaryCLI.allCases, isExecutable: { $0.hasPrefix("/x/") })

        XCTAssertEqual(paths, [.antigravity: "/x/agy"])
    }

    func testLookUpThenPathReturnsTheShellAnswer() async {
        let paths = makePaths(ScriptedShell(answer(both)))

        await paths.lookUp()

        XCTAssertEqual(paths.path(for: .claude), "/x/claude")
        XCTAssertEqual(paths.path(for: .antigravity), "/x/agy")
    }

    func testATimedOutLookUpKeepsTheOldPath() async {
        let runner = ScriptedShell(answer(both))
        let paths = makePaths(runner)
        await paths.lookUp()
        runner.result = .success(CommandResult(termination: .timedOut, stdout: "", stderr: ""))

        await paths.lookUp()

        XCTAssertEqual(runner.calls.count, 2)
        XCTAssertEqual(paths.path(for: .claude), "/x/claude")
    }

    func testACLIInTheFixedFoldersIsNotAskedFor() async {
        let runner = ScriptedShell(answer("mysli-shell-path-begin-claude\n/x/claude\nmysli-shell-path-end-claude\n"))
        let inFixedFolder = SummaryCLI.antigravity.candidatePaths(home: home)[0]
        let paths = makePaths(runner) { $0 == inFixedFolder || $0.hasPrefix("/x/") }

        await paths.lookUp()

        XCTAssertEqual(runner.calls.first?.arguments, ["-ilc", ShellToolPaths.command(for: [.claude])])
        XCTAssertEqual(paths.path(for: .claude), "/x/claude")
    }

    func testNoProcessStartsWhenEveryCLIIsInTheFixedFolders() async {
        let runner = ScriptedShell(answer(both))
        let fixed = Set(SummaryCLI.allCases.flatMap { $0.candidatePaths(home: home) })
        let paths = makePaths(runner) { fixed.contains($0) }

        await paths.lookUp()

        XCTAssertEqual(runner.calls.count, 0)
    }

    func testTheLoginShellIsTheShellVariableWhenItIsAnAbsoluteExecutablePath() {
        XCTAssertEqual(ShellToolPaths.loginShell(environment: ["SHELL": "/opt/fish"], isExecutable: { $0 == "/opt/fish" }),
                       "/opt/fish")
        XCTAssertEqual(ShellToolPaths.loginShell(environment: ["SHELL": "/opt/fish"], isExecutable: { _ in false }),
                       "/bin/zsh")
        XCTAssertEqual(ShellToolPaths.loginShell(environment: ["SHELL": "fish"], isExecutable: { _ in true }), "/bin/zsh")
        XCTAssertEqual(ShellToolPaths.loginShell(environment: [:], isExecutable: { _ in true }), "/bin/zsh")
    }

    func testASecondLookUpDuringARunningOneStartsNoSecondProcess() async {
        let runner = ScriptedShell(answer(both), gated: true)
        let paths = makePaths(runner)
        let first = Task { await paths.lookUp() }
        await waitUntil { runner.calls.count == 1 }

        let second = Task { await paths.lookUp() }
        for _ in 0..<20 { await Task.yield() }
        runner.open()
        await first.value
        await second.value

        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(paths.path(for: .claude), "/x/claude")
    }

    func testACancelledCallerReturnsAtOnceAndTheLookUpContinuesForOthers() async {
        let runner = ScriptedShell(answer(both), gated: true)
        let paths = makePaths(runner)
        let caller = Task { await paths.lookUp() }
        await waitUntil { runner.calls.count == 1 }

        caller.cancel()
        await caller.value

        XCTAssertNil(paths.path(for: .claude), "the shell has not answered yet")
        runner.open()
        await waitUntil { paths.path(for: .claude) != nil }
        XCTAssertEqual(paths.path(for: .claude), "/x/claude")
        XCTAssertEqual(runner.calls.count, 1)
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
