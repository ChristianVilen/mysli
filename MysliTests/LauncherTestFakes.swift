import Foundation
import os
@testable import Mysli

@MainActor
final class FakeAppDiscoverer: LauncherAppDiscovering {
    private struct FallbackState: Sendable {
        var records: [LauncherAppRecord]
        var scanCount = 0
    }

    let startResult: Bool
    private let fallbackState: OSAllocatedUnfairLock<FallbackState>
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var didStop: Bool { stopCount > 0 }
    private var onUpdate: (@MainActor ([LauncherAppRecord]) -> Void)?

    var fallbackRecords: [LauncherAppRecord] {
        get { fallbackState.withLock { $0.records } }
        set { fallbackState.withLock { $0.records = newValue } }
    }

    var fallbackScanCount: Int {
        fallbackState.withLock { $0.scanCount }
    }

    init(startResult: Bool = true, fallbackRecords: [LauncherAppRecord] = []) {
        self.startResult = startResult
        self.fallbackState = OSAllocatedUnfairLock(initialState: FallbackState(records: fallbackRecords))
    }

    func start(onUpdate: @escaping @MainActor ([LauncherAppRecord]) -> Void) -> Bool {
        startCount += 1
        self.onUpdate = onUpdate
        return startResult
    }

    func stop() {
        stopCount += 1
        onUpdate = nil
    }

    func makeFallbackScanner() -> @Sendable () -> [LauncherAppRecord] {
        let state = fallbackState
        return {
            state.withLock {
                $0.scanCount += 1
                return $0.records
            }
        }
    }

    func emit(_ records: [LauncherAppRecord]) {
        onUpdate?(records)
    }
}

final class FakeRunningAppController: LauncherRunningAppControlling {
    var apps: [LauncherRunningApp]
    private(set) var quitCalls: [String] = []
    private(set) var hideCalls: [String] = []
    private(set) var forceQuitCalls: [String] = []
    private(set) var recordedCalls: [String] = []

    init(apps: [LauncherRunningApp] = []) {
        self.apps = apps
    }

    func runningApps() -> [LauncherRunningApp] { apps }

    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let key = bundleID ?? bundleURL?.path ?? ""
        quitCalls.append(key)
        recordedCalls.append("quit:\(key)")
        return true
    }

    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let key = bundleID ?? bundleURL?.path ?? ""
        hideCalls.append(key)
        recordedCalls.append("hide:\(key)")
        return true
    }

    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let key = bundleID ?? bundleURL?.path ?? ""
        forceQuitCalls.append(key)
        recordedCalls.append("forceQuit:\(key)")
        return true
    }
}
