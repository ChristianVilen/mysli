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

final class FakeUnicodeSender: UnicodeKeystrokeSending {
    var sent: [String] = []
    var errorToThrow: Error?

    func sendUnicode(_ text: String) throws {
        sent.append(text)
        if let errorToThrow {
            throw errorToThrow
        }
    }
}

@MainActor
final class FakeEmojiPasteboard: DictationPasting {
    var isBusy = false
    var pasted: [PasteText] = []
    var errorToThrow: Error?
    var onPaste: (() -> Void)?

    func paste(_ text: PasteText) async throws {
        pasted.append(text)
        onPaste?()
        if let errorToThrow {
            throw errorToThrow
        }
    }

    func whenIdle() async {}
}

enum LauncherEmojiFixtures {
    static func sampleEntries() -> [LauncherEmojiEntry] {
        var entries: [LauncherEmojiEntry] = []
        // 13 Smileys (row 0: 0...9, row 1: 10...12) to test multi-row + short-row 2D navigation.
        let smileys: [(String, String, [String])] = [
            ("😀", "Grinning Face", ["smile", "happy"]),
            ("😃", "Grinning Face with Big Eyes", ["smile", "happy"]),
            ("😄", "Grinning Face with Smiling Eyes", ["laugh"]),
            ("😁", "Beaming Face", ["grin"]),
            ("😆", "Grinning Squinting Face", ["haha"]),
            ("😅", "Grinning Face with Sweat", ["phew"]),
            ("🤣", "Rolling on the Floor Laughing", ["rofl"]),
            ("😂", "Face with Tears of Joy", ["lol"]),
            ("🙂", "Slightly Smiling Face", ["smile"]),
            ("🙃", "Upside-Down Face", ["silly"]),
            ("😉", "Winking Face", ["wink"]),
            ("😊", "Smiling Face with Smiling Eyes", ["blush"]),
            ("😇", "Smiling Face with Halo", ["angel"]),
        ]
        for (glyph, name, keywords) in smileys {
            entries.append(LauncherEmojiEntry(baseGlyph: glyph, name: name, keywords: keywords, category: .smileys))
        }
        entries.append(LauncherEmojiEntry(
            baseGlyph: "👍",
            name: "Thumbs Up",
            keywords: ["yes", "approve", "ok"],
            category: .people,
            skinToneVariants: ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"]
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "👋",
            name: "Waving Hand",
            keywords: ["hello", "wave"],
            category: .people,
            skinToneVariants: ["👋🏻", "👋🏼", "👋🏽", "👋🏾", "👋🏿"]
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "🔥",
            name: "Fire",
            keywords: ["flame", "hot", "lit"],
            category: .nature
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "⌘",
            name: "Command Key",
            keywords: ["cmd", "mac", "shortcut"],
            category: .symbols,
            isSymbol: true
        ))
        entries.append(LauncherEmojiEntry(
            baseGlyph: "→",
            name: "Rightwards Arrow",
            keywords: ["arrow", "right"],
            category: .symbols,
            isSymbol: true
        ))
        return entries
    }
}
