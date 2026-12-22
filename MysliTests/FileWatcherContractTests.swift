import Foundation
import os
import XCTest
@testable import Mysli

// Run with: just test-contract
// Or directly: TEST_RUNNER_MYSLI_CONTRACT_TESTS=1 xcodebuild -project Mysli.xcodeproj -scheme Mysli -only-testing:MysliTests/FileWatcherContractTests test
//
// Runs the same LauncherFileWatching contract against FakeFileWatcher and real SystemFSEventsWatcher.
// Watches only temporary folders; needs no permission prompts and never touches protected folders.
final class FileWatcherContractTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        guard ProcessInfo.processInfo.environment["MYSLI_CONTRACT_TESTS"] == "1" else {
            throw XCTSkip("Opt-in macOS contract test. Run with `just test-contract`.")
        }
    }

    func testFakeFileWatcherMatchesContract() throws {
        try assertFileWatcherContract({ FakeFileWatcher() }, label: "FakeFileWatcher")
    }

    func testRealSystemFSEventsWatcherMatchesContract() throws {
        try assertFileWatcherContract({ SystemFSEventsWatcher() }, label: "SystemFSEventsWatcher")
    }

    func testRealSystemFSEventsWatcherDeliversCreateEventInTemporaryDirectory() async throws {
        let dir = try makeTemporaryDirectory()
        let watcher = SystemFSEventsWatcher()
        defer { watcher.stop() }

        let filename = "fsevents-contract-\(UUID().uuidString).txt"
        let target = dir.appendingPathComponent(filename)
        let received = expectation(description: "FSEvents delivers create event for temporary file")
        let fulfilled = OSAllocatedUnfairLock(initialState: false)

        XCTAssertTrue(watcher.start(roots: [dir]) { events in
            let matched = events.contains { event in
                URL(fileURLWithPath: event.path).lastPathComponent == filename && event.flags != 0
            }
            guard matched else { return }
            let shouldFulfill = fulfilled.withLock { done in
                guard !done else { return false }
                done = true
                return true
            }
            if shouldFulfill { received.fulfill() }
        })

        try Data("contract".utf8).write(to: target, options: .atomic)
        await fulfillment(of: [received], timeout: 3)
        watcher.stop()
    }

    // MARK: - Shared contract (runs identically on FakeFileWatcher and SystemFSEventsWatcher)

    private func assertFileWatcherContract(_ make: () -> any LauncherFileWatching,
                                           label: String,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) throws {
        let dirA = try makeTemporaryDirectory()
        let dirB = try makeTemporaryDirectory()
        let watcher = make()
        defer { watcher.stop() }

        // stop() before start() must be a safe no-op.
        watcher.stop()

        // Empty roots cannot be watched and must return false.
        XCTAssertFalse(watcher.start(roots: [], onEvents: { _ in }),
                       "\(label): start(roots: []) must return false", file: file, line: line)

        XCTAssertTrue(watcher.start(roots: [dirA], onEvents: { _ in }),
                      "\(label): start(roots: [dirA]) must succeed", file: file, line: line)

        // Restarting with new roots replaces the active stream cleanly.
        XCTAssertTrue(watcher.start(roots: [dirB], onEvents: { _ in }),
                      "\(label): restarting with new roots must succeed", file: file, line: line)

        // Repeated stop() calls are idempotent.
        watcher.stop()
        watcher.stop()
    }
}
