import XCTest
@testable import Mysli

final class ModelInstallTests: XCTestCase {
    private var root: URL!
    private var downloads: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = try makeTemporaryDirectory().appendingPathComponent("models", isDirectory: true)
        downloads = []
    }

    private var partial: String { root.path + "/.model.partial" }

    private func makeInstall(lockWait: Duration = .zero) -> ModelInstall {
        ModelInstall(root: root, name: "model", label: "Test", lockWait: lockWait, lockRetryInterval: .milliseconds(5))
    }

    /// Writes into the partial folder before it throws, so the partial-folder rules run for real.
    private func download(failingWith error: Error? = nil) -> (URL) async throws -> Void {
        { [unowned self] partial in
            downloads.append(partial.path)
            try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: partial.appendingPathComponent("model.bin"))
            if let error { throw error }
        }
    }

    private func folderContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    }

    private func lockAsAnotherMysli() throws -> FileLock {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try FileLock.acquire(at: root.appendingPathComponent(".lock"))
    }

    func testTheModelIsInstalledOnlyByTheFinalRename() async throws {
        let install = makeInstall()
        XCTAssertFalse(install.isInstalled)

        try await install.install(using: download())

        XCTAssertTrue(install.isInstalled)
        XCTAssertEqual(downloads, [partial])
        XCTAssertEqual(try folderContents(), [".lock", "model"])
        XCTAssertEqual(try String(contentsOf: install.folder.appendingPathComponent("model.bin"), encoding: .utf8), "weights")
    }

    func testAFailedDownloadKeepsThePartialFolderAndTheNextDownloadResumesThere() async throws {
        let install = makeInstall()

        do {
            try await install.install(using: download(failingWith: TestError(errorDescription: "The network connection was lost.")))
            XCTFail("The download did not fail.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The network connection was lost.")
        }

        XCTAssertFalse(install.isInstalled)
        XCTAssertEqual(try folderContents(), [".lock", ".model.partial"])

        try await install.install(using: download())

        XCTAssertEqual(downloads, [partial, partial])
        XCTAssertEqual(try folderContents(), [".lock", "model"])
    }

    func testTheDownloadRunsOnlyWhileThisMysliHoldsTheLock() async throws {
        let lock = root.appendingPathComponent(".lock")
        let writeModel = download()
        var lockDuringDownload: [String] = []

        try await makeInstall().install { partial in
            do {
                try FileLock.acquire(at: lock).release()
                lockDuringDownload.append("free")
            } catch FileLockError.held {
                lockDuringDownload.append("held")
            } catch {
                lockDuringDownload.append("\(error)")
            }
            try await writeModel(partial)
        }

        XCTAssertEqual(lockDuringDownload, ["held"])
    }

    func testAWaitingDownloadUsesTheModelThatAnotherMysliInstalled() async throws {
        let install = makeInstall(lockWait: .seconds(5))
        let otherMysli = try lockAsAnotherMysli()
        let waiting = Task { try await install.install(using: download()) }
        try await Task.sleep(for: .milliseconds(30))

        try FileManager.default.createDirectory(at: install.folder, withIntermediateDirectories: false)
        otherMysli.release()
        try await waiting.value

        XCTAssertEqual(downloads, [])
    }

    func testAWaitingDownloadStartsWhenAnotherMysliStopsWithoutTheModel() async throws {
        let install = makeInstall(lockWait: .seconds(5))
        let otherMysli = try lockAsAnotherMysli()
        let waiting = Task { try await install.install(using: download()) }
        try await Task.sleep(for: .milliseconds(30))

        otherMysli.release()
        try await waiting.value

        XCTAssertTrue(install.isInstalled)
        XCTAssertEqual(downloads, [partial])
    }

    func testAModelThatAnotherMysliInstalledIsUsedAtOnceEvenWhileItHoldsTheLock() async throws {
        let install = makeInstall(lockWait: .seconds(5))
        let otherMysli = try lockAsAnotherMysli()
        defer { otherMysli.release() }
        try FileManager.default.createDirectory(at: install.folder, withIntermediateDirectories: false)

        try await install.install(using: download())

        XCTAssertEqual(downloads, [])
    }

    func testInstallExcludesTheModelsFolderFromBackups() async throws {
        try await makeInstall().install(using: download())

        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    @MainActor
    func testASecondInstallInThisMysliWaitsForTheRunningDownload() async throws {
        let install = makeInstall()
        let gate = DictationTestGate<Void>()
        let (events, event) = AsyncStream.makeStream(of: String.self)
        var downloads = 0
        let first = Task {
            try await install.install(onStart: { event.yield("first starts") }) { partial in
                await gate.value()
                downloads += 1
                try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
            }
        }
        await gate.waitUntilEntered()
        let second = Task {
            defer { event.yield("second ends") }
            try await install.install(onStart: { event.yield("second waits") }) { _ in downloads += 1 }
        }
        var seen: [String] = []
        for await name in events {
            seen.append(name)
            if name != "first starts" { break }
        }
        gate.resume(())
        try await first.value
        try await second.value

        XCTAssertEqual(seen, ["first starts", "second waits"])
        XCTAssertEqual(downloads, 1)
        XCTAssertTrue(install.isInstalled)
    }

    func testRemoveDeletesTheModelAndItsPartialDownloadOnlyWhileNoOtherMysliHoldsTheLock() async throws {
        let install = makeInstall()
        try await install.install(using: download())
        try FileManager.default.createDirectory(atPath: partial, withIntermediateDirectories: false)
        let otherMysli = try FileLock.acquire(at: root.appendingPathComponent(".lock"))

        do {
            try await install.remove()
            XCTFail("The model was removed while another Mysli held the lock.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Another Mysli is downloading the Test model.")
        }
        XCTAssertEqual(try folderContents(), [".lock", ".model.partial", "model"])

        otherMysli.release()
        try await install.remove()

        XCTAssertFalse(install.isInstalled)
        XCTAssertEqual(try folderContents(), [".lock"])
    }
}
