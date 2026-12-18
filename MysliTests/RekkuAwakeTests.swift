import Darwin
import os
import XCTest
@testable import Mysli

final class RekkuAwakeTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-10T22:00:00Z")!
    private let futureDate = ISO8601DateFormatter().date(from: "2026-12-10T23:45:00Z")!

    // MARK: - awake.json decoding

    func testDecodeAgentsOnly() {
        let json = Data(#"{"pid":12345,"active":true,"activeAgents":2}"#.utf8)
        let state = RekkuAwakeState.decode(from: json, now: now, isProcessAlive: { $0 == 12345 })
        XCTAssertEqual(state, RekkuAwakeState(activeAgents: 2, manualUntil: nil))
        XCTAssertTrue(state.isActive(now: now))
        XCTAssertFalse(state.hasFutureManualTimer(now: now))
    }

    func testDecodeManualTimerOnly() {
        let json = Data(#"{"pid":12345,"active":true,"activeAgents":0,"manualUntil":"2026-12-10T23:45:00Z"}"#.utf8)
        let state = RekkuAwakeState.decode(from: json, now: now, isProcessAlive: { _ in true })
        XCTAssertEqual(state, RekkuAwakeState(activeAgents: 0, manualUntil: futureDate))
        XCTAssertTrue(state.isActive(now: now))
        XCTAssertTrue(state.hasFutureManualTimer(now: now))
    }

    func testDecodeBothAgentsAndManualTimer() {
        let json = Data(#"{"pid":12345,"active":true,"activeAgents":3,"manualUntil":"2026-12-10T23:45:00Z"}"#.utf8)
        let state = RekkuAwakeState.decode(from: json, now: now, isProcessAlive: { _ in true })
        XCTAssertEqual(state, RekkuAwakeState(activeAgents: 3, manualUntil: futureDate))
    }

    func testDecodeInactiveFlagReturnsInactive() {
        let json = Data(#"{"pid":12345,"active":false,"activeAgents":2,"manualUntil":"2026-12-10T23:45:00Z"}"#.utf8)
        let state = RekkuAwakeState.decode(from: json, now: now, isProcessAlive: { _ in true })
        XCTAssertEqual(state, .inactive)
    }

    func testDecodeZeroAgentsWithNoOrPastManualTimerReturnsInactive() {
        let noTimer = Data(#"{"pid":12345,"active":true,"activeAgents":0}"#.utf8)
        XCTAssertEqual(RekkuAwakeState.decode(from: noTimer, now: now, isProcessAlive: { _ in true }), .inactive)

        let pastTimer = Data(#"{"pid":12345,"active":true,"activeAgents":0,"manualUntil":"2026-12-10T21:59:59Z"}"#.utf8)
        XCTAssertEqual(RekkuAwakeState.decode(from: pastTimer, now: now, isProcessAlive: { _ in true }), .inactive)
    }

    func testDecodeDeadOrInvalidPIDReturnsInactive() {
        let dead = Data(#"{"pid":99999,"active":true,"activeAgents":2}"#.utf8)
        XCTAssertEqual(RekkuAwakeState.decode(from: dead, now: now, isProcessAlive: { _ in false }), .inactive)

        let zeroPID = Data(#"{"pid":0,"active":true,"activeAgents":2}"#.utf8)
        XCTAssertEqual(RekkuAwakeState.decode(from: zeroPID, now: now, isProcessAlive: { _ in true }), .inactive)

        let negativePID = Data(#"{"pid":-5,"active":true,"activeAgents":2}"#.utf8)
        XCTAssertEqual(RekkuAwakeState.decode(from: negativePID, now: now, isProcessAlive: { _ in true }), .inactive)
    }

    func testDecodeMalformedJSONReturnsInactive() {
        let malformed = Data("not-json".utf8)
        XCTAssertEqual(RekkuAwakeState.decode(from: malformed, now: now, isProcessAlive: { _ in true }), .inactive)
    }

    // MARK: - Monitor file reading & missing directory behavior

    func testMonitorDoesNotCreateMissingDirectoryAndReadsFileChanges() throws {
        let parent = try makeTemporaryDirectory()
        let rekkuDir = parent.appendingPathComponent("Rekku", isDirectory: true)
        let monitor = RekkuAwakeMonitor(
            directoryURL: rekkuDir,
            now: { self.now },
            isProcessAlive: { $0 == 4242 }
        )
        defer { monitor.stop() }

        var changeCount = 0
        monitor.onStateChange = { changeCount += 1 }

        monitor.start()
        XCTAssertEqual(monitor.state, .inactive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rekkuDir.path))
        XCTAssertEqual(changeCount, 0)

        try FileManager.default.createDirectory(at: rekkuDir, withIntermediateDirectories: true)
        let stateFile = rekkuDir.appendingPathComponent("awake.json")
        try Data(#"{"pid":4242,"active":true,"activeAgents":1}"#.utf8).write(to: stateFile, options: .atomic)
        monitor.refresh()

        XCTAssertEqual(monitor.state, RekkuAwakeState(activeAgents: 1, manualUntil: nil))
        XCTAssertEqual(changeCount, 1)

        try FileManager.default.removeItem(at: stateFile)
        monitor.refresh()

        XCTAssertEqual(monitor.state, .inactive)
        XCTAssertEqual(changeCount, 2)
    }

    func testConcurrentStartStopAndRefreshRemainThreadSafe() throws {
        let parent = try makeTemporaryDirectory()
        let rekkuDir = parent.appendingPathComponent("Rekku", isDirectory: true)
        try FileManager.default.createDirectory(at: rekkuDir, withIntermediateDirectories: true)
        let stateFile = rekkuDir.appendingPathComponent("awake.json")
        try Data(#"{"pid":4242,"active":true,"activeAgents":2}"#.utf8).write(to: stateFile, options: .atomic)

        let monitor = RekkuAwakeMonitor(
            directoryURL: rekkuDir,
            now: { self.now },
            isProcessAlive: { $0 == 4242 }
        )
        defer { monitor.stop() }

        let callbacks = OSAllocatedUnfairLock(initialState: 0)
        monitor.onStateChange = {
            callbacks.withLock { $0 += 1 }
        }

        DispatchQueue.concurrentPerform(iterations: 64) { index in
            switch index % 4 {
            case 0:
                monitor.start()
            case 1:
                monitor.stop()
            case 2:
                monitor.refresh()
            default:
                _ = monitor.state
            }
        }

        monitor.stop()
        monitor.refresh()
        XCTAssertEqual(monitor.state, RekkuAwakeState(activeAgents: 2, manualUntil: nil))
        XCTAssertGreaterThanOrEqual(callbacks.withLock { $0 }, 1)
    }

    // MARK: - Control socket framing

    func testSendAwakeOffToMissingSocketReturnsFalse() throws {
        let dir = try makeTemporaryDirectory()
        let socketURL = dir.appendingPathComponent("rekku.sock")
        XCTAssertFalse(RekkuAwakeMonitor.sendAwakeOff(socketURL: socketURL, timeout: 0.2))
    }

    func testSendAwakeOffRejectsOverlongSocketPath() {
        let overlong = "/tmp/" + String(repeating: "a", count: 120) + ".sock"
        XCTAssertFalse(RekkuAwakeMonitor.sendAwakeOff(socketURL: URL(fileURLWithPath: overlong), timeout: 0.2))
    }

    func testSendAwakeOffSendsCommandAndParsesReply() throws {
        // `sockaddr_un.sun_path` holds 104 bytes on macOS; `FileManager.default.temporaryDirectory`
        // under `/var/folders/...` can exceed that limit, so socket tests bind short paths in `/tmp`.
        let socketPath = "/tmp/mysli-rekku-\(UUID().uuidString.prefix(8)).sock"
        let socketURL = URL(fileURLWithPath: socketPath)
        defer { unlink(socketPath) }

        let serverFD = try bindUnixSocket(at: socketPath)
        defer { Darwin.close(serverFD) }

        let receivedRequest = OSAllocatedUnfairLock(initialState: "")
        let serverDone = expectation(description: "server handled request")
        DispatchQueue.global().async {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD >= 0 {
                var buf = [UInt8](repeating: 0, count: 256)
                let n = Darwin.read(clientFD, &buf, buf.count)
                if n > 0 {
                    let text = String(decoding: buf[0..<n], as: UTF8.self)
                    receivedRequest.withLock { $0 = text }
                }
                let reply = Data("{\"ok\":true,\"active\":false,\"activeAgents\":0}\n".utf8)
                _ = reply.withUnsafeBytes { Darwin.write(clientFD, $0.baseAddress!, reply.count) }
                Darwin.close(clientFD)
            }
            serverDone.fulfill()
        }

        let ok = RekkuAwakeMonitor.sendAwakeOff(socketURL: socketURL, timeout: 1.0)
        wait(for: [serverDone], timeout: 1.0)

        XCTAssertTrue(ok)
        XCTAssertEqual(receivedRequest.withLock { $0 }, "{\"cmd\":\"awakeOff\"}\n")
    }

    func testSendAwakeOffReturnsFalseOnErrorReply() throws {
        let socketPath = "/tmp/mysli-rekku-err-\(UUID().uuidString.prefix(8)).sock"
        let socketURL = URL(fileURLWithPath: socketPath)
        defer { unlink(socketPath) }

        let serverFD = try bindUnixSocket(at: socketPath)
        defer { Darwin.close(serverFD) }

        let serverDone = expectation(description: "server handled error reply")
        DispatchQueue.global().async {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD >= 0 {
                var buf = [UInt8](repeating: 0, count: 256)
                _ = Darwin.read(clientFD, &buf, buf.count)
                let reply = Data("{\"ok\":false,\"error\":\"not running\"}\n".utf8)
                _ = reply.withUnsafeBytes { Darwin.write(clientFD, $0.baseAddress!, reply.count) }
                Darwin.close(clientFD)
            }
            serverDone.fulfill()
        }

        let ok = RekkuAwakeMonitor.sendAwakeOff(socketURL: socketURL, timeout: 1.0)
        wait(for: [serverDone], timeout: 1.0)

        XCTAssertFalse(ok)
    }

    private func bindUnixSocket(at path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        XCTAssertEqual(Darwin.listen(fd, 1), 0)
        return fd
    }
}
