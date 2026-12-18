import XCTest
import os
@testable import Mysli

final class ProcessCommandRunnerTests: XCTestCase {
    private let runner = ProcessCommandRunner()
    private let searchPath = ["/usr/bin", "/bin"]

    private func shell(_ script: String, timeout: Duration = .seconds(10)) async throws -> CommandResult {
        try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], input: nil,
                             searchPath: searchPath, timeout: timeout)
    }

    func testExitStatusIsReported() async throws {
        let success = try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], input: nil,
                                           searchPath: searchPath, timeout: .seconds(10))
        let failure = try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [], input: nil,
                                           searchPath: searchPath, timeout: .seconds(10))

        XCTAssertEqual(success, CommandResult(termination: .exited(0), stdout: "", stderr: ""))
        XCTAssertEqual(failure, CommandResult(termination: .exited(1), stdout: "", stderr: ""))
    }

    func testStdoutAndStderrAreKeptApart() async throws {
        let result = try await shell("echo answer; echo problem >&2; exit 3")

        XCTAssertEqual(result, CommandResult(termination: .exited(3), stdout: "answer\n", stderr: "problem\n"))
    }

    func testOutputLargerThanAPipeBufferArrivesWhole() async throws {
        let result = try await shell("head -c 100000 /dev/zero | tr '\\0' a")

        XCTAssertEqual(result.termination, .exited(0))
        XCTAssertEqual(result.stdout, String(repeating: "a", count: 100_000))
    }

    func testAChildThatRunsTooLongIsStopped() async throws {
        let runner = ProcessCommandRunner(killGrace: .milliseconds(20))
        let started = Date()

        let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 10"],
                                          input: nil, searchPath: searchPath, timeout: .milliseconds(50))

        XCTAssertEqual(result.termination, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testAChildThatIgnoresTerminateIsKilledAfterTheGracePeriod() async throws {
        let runner = ProcessCommandRunner(killGrace: .milliseconds(20))
        let started = Date()

        let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", "trap '' TERM; exec sleep 8"], input: nil,
                                          searchPath: searchPath, timeout: .milliseconds(50))

        XCTAssertEqual(result.termination, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    /// A SIGKILL after the group is gone could reach a new process that got the same group ID.
    func testThePendingKillIsCancelledWhenTheChildEndsAtTerminate() async throws {
        let graceCancelled = expectation(description: "the grace period before SIGKILL was cancelled")
        let runner = ProcessCommandRunner(killGrace: .seconds(60), sleep: { grace in
            do { try await Task.sleep(for: grace) } catch {
                graceCancelled.fulfill()
                throw error
            }
        })

        let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exec sleep 10"],
                                          input: nil, searchPath: searchPath, timeout: .milliseconds(20))

        XCTAssertEqual(result.termination, .timedOut)
        await fulfillment(of: [graceCancelled], timeout: 2)
    }

    func testWithoutAGracePeriodAChildThatIgnoresTerminateIsKilledAtOnce() async throws {
        let waited = OSAllocatedUnfairLock(initialState: false)
        let runner = ProcessCommandRunner(killGrace: .zero, sleep: { _ in waited.withLock { $0 = true } })

        let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", "trap '' TERM; exec sleep 8"], input: nil,
                                          searchPath: searchPath, timeout: .milliseconds(20))

        XCTAssertEqual(result.termination, .timedOut)
        XCTAssertFalse(waited.withLock { $0 })
    }

    /// stdin, stdout, and stderr, then the working folder and the run folder.
    func testOnlyTheOwnerCanOpenTheRunFolderAndItsFiles() async throws {
        let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", "stat -f %Lp; stat -f %Lp 0<&1; stat -f %Lp 0<&2; stat -f %Lp . .."],
                                          input: "Transcript", searchPath: searchPath, timeout: .seconds(10))

        XCTAssertEqual(result, CommandResult(termination: .exited(0), stdout: "600\n600\n600\n700\n700\n", stderr: ""))
    }

    func testTheChildReadsTheInputOnStdinOrGetsEndOfFile() async throws {
        let cat = URL(fileURLWithPath: "/bin/cat")
        let empty = try await runner.run(executable: cat, arguments: [], input: nil, searchPath: searchPath, timeout: .seconds(5))
        let echoed = try await runner.run(executable: cat, arguments: [], input: "Transcript:\nhello\n",
                                          searchPath: searchPath, timeout: .seconds(5))

        XCTAssertEqual(empty, CommandResult(termination: .exited(0), stdout: "", stderr: ""))
        XCTAssertEqual(echoed, CommandResult(termination: .exited(0), stdout: "Transcript:\nhello\n", stderr: ""))
    }

    func testTheChildRunsInAnEmptyFolderWithTheGivenSearchPath() async throws {
        let result = try await shell("ls -A | wc -l | tr -d ' '; echo \"$PATH\"")

        XCTAssertEqual(result.stdout, "0\n/usr/bin:/bin\n")
    }

    /// The working folder is inside the run folder. A file that has no name there cannot stay on disk
    /// after a crash or a Force Quit.
    func testTheInputAndTheOutputHaveNoFileNameWhileTheChildRuns() async throws {
        let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "ls -A .."],
                                          input: "Transcript:\nhello\n", searchPath: searchPath, timeout: .seconds(10))

        XCTAssertEqual(result, CommandResult(termination: .exited(0), stdout: "work\n", stderr: ""))
    }

    func testAMissingExecutableThrows() async {
        do {
            _ = try await runner.run(executable: URL(fileURLWithPath: "/nonexistent/agy"), arguments: [], input: nil,
                                     searchPath: searchPath, timeout: .seconds(5))
            XCTFail("expected a launch error")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileNoSuchFile, "\(error)")
        }
    }

    func testCancellingTheCallerStopsTheChild() async throws {
        let pidFile = try makeTemporaryDirectory().appendingPathComponent("pid")
        let run = Task {
            try await self.shell("echo $$ > '\(pidFile.path)'; exec sleep 10", timeout: .seconds(60))
        }
        let child = try await startedChild(writingItsIDTo: pidFile)

        run.cancel()

        do {
            _ = try await run.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let ended = await processEnds(child)
        XCTAssertTrue(ended, "the child kept running after cancellation")
    }

    func testCancellingTheCallerAlsoStopsACommandThatTheChildStarted() async throws {
        let runner = ProcessCommandRunner(killGrace: .milliseconds(20))
        let pidFile = try makeTemporaryDirectory().appendingPathComponent("pid")
        let run = Task {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                 arguments: ["-c", "sleep 10 & echo $! > '\(pidFile.path)'; wait"], input: nil,
                                 searchPath: self.searchPath, timeout: .seconds(60))
        }
        let grandchild = try await startedChild(writingItsIDTo: pidFile)
        defer { kill(grandchild, SIGKILL) }

        run.cancel()
        _ = try? await run.value

        let ended = await processEnds(grandchild)
        XCTAssertTrue(ended, "the command that the child started kept running after cancellation")
    }

    func testACommandThatTheChildStartedAndThatIgnoresTerminateIsKilledAfterTheGracePeriod() async throws {
        let runner = ProcessCommandRunner(killGrace: .milliseconds(20))
        let pidFile = try makeTemporaryDirectory().appendingPathComponent("pid")
        let script = "sh -c \"trap '' TERM; echo \\$\\$ > '\(pidFile.path)'; exec sleep 10\" & wait"
        let run = Task {
            try await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], input: nil,
                                 searchPath: self.searchPath, timeout: .seconds(60))
        }
        let grandchild = try await startedChild(writingItsIDTo: pidFile)
        defer { kill(grandchild, SIGKILL) }

        run.cancel()
        _ = try? await run.value

        let ended = await processEnds(grandchild)
        XCTAssertTrue(ended, "the command that ignores SIGTERM was not killed")
    }

    /// The runner returns after it sends SIGTERM, and the child ends a moment later.
    private func processEnds(_ pid: pid_t) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while kill(pid, 0) == 0 {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    private func startedChild(writingItsIDTo file: URL) async throws -> pid_t {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestError(errorDescription: "The child did not start.")
    }
}
