import Darwin
import Foundation
import os

/// Effective keep-awake state reported by Rekku (`~/Library/Application Support/Rekku/awake.json`).
struct RekkuAwakeState: Equatable, Sendable {
    let activeAgents: Int
    let manualUntil: Date?

    static let inactive = RekkuAwakeState(activeAgents: 0, manualUntil: nil)

    func hasFutureManualTimer(now: Date) -> Bool {
        guard let manualUntil else { return false }
        return manualUntil > now
    }

    func isActive(now: Date) -> Bool {
        activeAgents > 0 || hasFutureManualTimer(now: now)
    }

    /// Decodes Rekku's `awake.json`, applying crash-safety checks so stale files from a dead
    /// process or expired timers read as `.inactive`.
    static func decode(
        from data: Data,
        now: Date,
        isProcessAlive: (pid_t) -> Bool = RekkuAwakeMonitor.processIsAlive
    ) -> RekkuAwakeState {
        struct Payload: Decodable {
            let pid: Int
            let active: Bool
            let activeAgents: Int
            let manualUntil: Date?
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: data) else {
            return .inactive
        }
        guard payload.active,
              let pid = pid_t(exactly: payload.pid),
              pid > 0,
              isProcessAlive(pid) else {
            return .inactive
        }

        let state = RekkuAwakeState(
            activeAgents: max(0, payload.activeAgents),
            manualUntil: payload.manualUntil
        )
        return state.isActive(now: now) ? state : .inactive
    }
}

/// Seam over Rekku's state file watcher and control socket so `KeepAwakeController` can be
/// tested without touching `~/Library/Application Support/Rekku/`.
protocol RekkuAwakeObserving: AnyObject {
    var state: RekkuAwakeState { get }
    var onStateChange: (() -> Void)? { get set }
    func start()
    func stop()
    func refresh()
    func cancelManualTimer()
}

/// Watches `~/Library/Application Support/Rekku/awake.json` via a lightweight directory
/// `DispatchSource` and sends `{"cmd":"awakeOff"}\n` to `rekku.sock` when the user cancels
/// Rekku's manual timer. Completely silent when Rekku is not installed or not running.
final class RekkuAwakeMonitor: RekkuAwakeObserving, @unchecked Sendable {
    private struct WatcherState: @unchecked Sendable {
        var source: DispatchSourceFileSystemObject?
        var watchingTargetDirectory = false
        var stopped = true
        var awakeState: RekkuAwakeState = .inactive
        var onStateChange: (() -> Void)?
    }

    static var defaultDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Rekku", isDirectory: true)
    }

    private let directoryURL: URL
    private let stateFileURL: URL
    private let socketURL: URL
    private let now: () -> Date
    private let isProcessAlive: (pid_t) -> Bool
    private let socketTimeout: TimeInterval
    private let watchQueue = DispatchQueue(label: "io.github.christianvilen.mysli.rekku-awake", qos: .utility)
    private let watcher = OSAllocatedUnfairLock(initialState: WatcherState())

    var state: RekkuAwakeState {
        watcher.withLock { $0.awakeState }
    }

    var onStateChange: (() -> Void)? {
        get { watcher.withLock { $0.onStateChange } }
        set { watcher.withLock { $0.onStateChange = newValue } }
    }

    init(
        directoryURL: URL = RekkuAwakeMonitor.defaultDirectoryURL,
        now: @escaping () -> Date = { Date() },
        isProcessAlive: @escaping (pid_t) -> Bool = RekkuAwakeMonitor.processIsAlive,
        socketTimeout: TimeInterval = 2.0
    ) {
        self.directoryURL = directoryURL
        self.stateFileURL = directoryURL.appendingPathComponent("awake.json")
        self.socketURL = directoryURL.appendingPathComponent("rekku.sock")
        self.now = now
        self.isProcessAlive = isProcessAlive
        self.socketTimeout = socketTimeout
    }

    deinit {
        stop()
    }

    func start() {
        watcher.withLock { $0.stopped = false }
        attachWatcher()
        refresh()
    }

    func stop() {
        let oldSource: DispatchSourceFileSystemObject? = watcher.withLock { state in
            state.stopped = true
            state.watchingTargetDirectory = false
            let existing = state.source
            state.source = nil
            return existing
        }
        oldSource?.cancel()
    }

    func refresh() {
        let shouldUpgradeWatcher = watcher.withLock { !$0.stopped && !$0.watchingTargetDirectory }
        if shouldUpgradeWatcher, FileManager.default.fileExists(atPath: directoryURL.path) {
            attachWatcher()
        }

        let nextState = readState()
        let callback: (() -> Void)? = watcher.withLock { state in
            guard nextState != state.awakeState else { return nil }
            state.awakeState = nextState
            return state.onStateChange
        }
        callback?()
    }

    func cancelManualTimer() {
        let socketURL = self.socketURL
        let timeout = self.socketTimeout
        Task { [weak self] in
            _ = await offMainActor {
                Self.sendAwakeOff(socketURL: socketURL, timeout: timeout)
            }
            guard let monitor = self else { return }
            await MainActor.run {
                monitor.refresh()
            }
        }
    }

    private func readState() -> RekkuAwakeState {
        guard let data = try? Data(contentsOf: stateFileURL) else {
            return .inactive
        }
        return RekkuAwakeState.decode(from: data, now: now(), isProcessAlive: isProcessAlive)
    }

    private func attachWatcher() {
        let isStopped = watcher.withLock { $0.stopped }
        guard !isStopped else { return }

        let targetFD = Darwin.open(directoryURL.path, O_EVTONLY)
        let fd: Int32
        let watchingTarget: Bool
        if targetFD >= 0 {
            fd = targetFD
            watchingTarget = true
        } else {
            let parentPath = directoryURL.deletingLastPathComponent().path
            let parentFD = Darwin.open(parentPath, O_EVTONLY)
            guard parentFD >= 0 else { return }
            fd = parentFD
            watchingTarget = false
        }

        let mask: DispatchSource.FileSystemEvent = watchingTarget
            ? [.write, .delete, .rename, .extend, .attrib]
            : [.write]
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: watchQueue)
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            if watchingTarget {
                let events = source.data
                if events.contains(.delete) || events.contains(.rename) {
                    self.attachWatcher()
                }
                DispatchQueue.main.async { [weak self] in
                    self?.refresh()
                }
            } else if FileManager.default.fileExists(atPath: self.directoryURL.path) {
                self.attachWatcher()
                DispatchQueue.main.async { [weak self] in
                    self?.refresh()
                }
            }
        }

        let outcome: (stopped: Bool, previous: DispatchSourceFileSystemObject?) = watcher.withLock { state in
            guard !state.stopped else { return (true, nil) }
            let previous = state.source
            // Resume before publishing into `state.source` so a concurrent `stop()` or
            // `attachWatcher()` never cancels and releases a suspended DispatchSource.
            source.resume()
            state.source = source
            state.watchingTargetDirectory = watchingTarget
            return (false, previous)
        }

        if outcome.stopped {
            source.resume()
            source.cancel()
            return
        }

        outcome.previous?.cancel()
    }

    static func processIsAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    /// Sends `{"cmd":"awakeOff"}\n` to Rekku's Unix domain stream socket and reads one JSON reply
    /// line. Returns true when Rekku replies with `{"ok":true,...}`.
    static func sendAwakeOff(socketURL: URL, timeout: TimeInterval = 2.0) -> Bool {
        let pathBytes = Array(socketURL.path.utf8)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLength = MemoryLayout.size(ofValue: addr.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < maxPathLength else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let clamped = max(0.05, timeout)
        let secs = Int(clamped)
        let usecs = Int32((clamped - Double(secs)) * 1_000_000)
        var tv = timeval(tv_sec: secs, tv_usec: usecs)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            Log.keepAwake.info("Rekku socket connect skipped (errno \(errno))")
            return false
        }

        let request = Data("{\"cmd\":\"awakeOff\"}\n".utf8)
        var written = 0
        while written < request.count {
            let n = request.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: written), request.count - written)
            }
            if n > 0 {
                written += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                Log.keepAwake.error("Rekku socket write failed (errno \(errno))")
                return false
            }
        }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while response.count < 4096 {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                response.append(contentsOf: buffer[0..<n])
                if buffer[0..<n].contains(UInt8(ascii: "\n")) { break }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                Log.keepAwake.error("Rekku socket read failed (errno \(errno))")
                return false
            }
        }

        struct Reply: Decodable {
            let ok: Bool
            let error: String?
        }

        let lineData = response.firstIndex(of: UInt8(ascii: "\n"))
            .map { response.prefix(upTo: $0) } ?? response
        guard let reply = try? JSONDecoder().decode(Reply.self, from: lineData) else {
            Log.keepAwake.error("Rekku socket returned an unreadable reply")
            return false
        }
        if !reply.ok {
            Log.keepAwake.error("Rekku cancel failed: \(reply.error ?? "unknown")")
        }
        return reply.ok
    }
}
