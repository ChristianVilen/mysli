#if DEBUG
import Cocoa
import SwiftUI

#Preview("Launcher · Suggestions") {
    LauncherPreview.panel(query: "")
}

#Preview("Launcher · Search") {
    LauncherPreview.panel(query: "saf")
}

#Preview("Launcher · Inline Calc") {
    LauncherPreview.panel(query: "15% of 3720")
}

#Preview("Launcher · Action Menu (⌘K)") {
    LauncherPreview.panel(query: "saf", openActionMenu: true)
}

#Preview("Launcher · Emoji & Symbols") {
    LauncherPreview.panel(query: "", mode: .emoji, seedFrequentEmoji: true)
}

#Preview("Launcher · Emoji Search") {
    LauncherPreview.panel(query: "fire", mode: .emoji)
}

#Preview("Launcher · Search Menu Items") {
    LauncherPreview.panel(
        query: "export",
        mode: .menu,
        frontApp: LauncherPreview.sampleMenuFrontApp(),
        menuSnapshot: LauncherPreview.sampleMenuSnapshot()
    )
}

#Preview("Launcher · Menu (Needs Accessibility)") {
    LauncherPreview.panel(
        query: "",
        mode: .menu,
        frontApp: LauncherPreview.sampleMenuFrontApp(),
        menuAccessibilityDenied: true
    )
}

#Preview("Launcher · File Search (Code Peek)") {
    LauncherPreview.panel(
        query: "launcher",
        mode: .files,
        fileMatches: LauncherPreview.sampleFileMatches(),
        filePreviewVisual: .text(
            LauncherPreview.sampleMarkdownPreview,
            language: .markdown,
            truncated: true
        )
    )
}

#Preview("Launcher · Expanded File Preview (⌘Y)") {
    LauncherPreview.panel(
        query: "launcher",
        mode: .files,
        fileMatches: LauncherPreview.sampleFileMatches(),
        expandedFilePreviewVisual: .text(
            LauncherPreview.sampleSwiftPreview,
            language: .code(.swift),
            truncated: false
        )
    )
}

#Preview("Launcher · Files (iCloud Placeholder)") {
    LauncherPreview.panel(
        query: "archive",
        mode: .files,
        fileMatches: LauncherPreview.sampleDatalessFileMatches()
    )
}

#Preview("Launcher · Settings (Spotlight Conflict)") {
    LauncherPreview.settingsPage(withSpotlightConflict: true)
}

@MainActor
private enum LauncherPreview {
    static func panel(
        query: String,
        mode: LauncherMode = .all,
        openActionMenu: Bool = false,
        seedFrequentEmoji: Bool = false,
        frontApp: LauncherFrontApp? = nil,
        menuSnapshot: LauncherMenuBarSnapshot? = nil,
        menuAccessibilityDenied: Bool = false,
        fileMatches: [LauncherFileMatch] = [],
        filePreviewVisual: LauncherFilePreviewModel.Visual? = nil,
        expandedFilePreviewVisual: LauncherFilePreviewModel.Visual? = nil
    ) -> NSViewController {
        let discoverer = InertDiscoverer()
        let appIndex = LauncherAppIndex(discoverer: discoverer)
        let running = InertRunningApps()
        let store = LauncherFrecencyStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("mysli-preview-unused.json"),
            persistToDisk: false
        )
        let emojiEntries = sampleEmojiEntries()
        if seedFrequentEmoji {
            for entry in emojiEntries.prefix(6) {
                store.recordPick(itemID: entry.id, kind: .emoji, rawQuery: "")
            }
        }
        let controller = LauncherController(
            appIndex: appIndex,
            runningApps: running,
            mysliState: { LauncherMysliState(enabledTools: Set(MysliTool.allCases), keepAwakeActive: true) },
            meetingsFolder: { FileManager.default.temporaryDirectory },
            refreshMeetings: { _, done in done(sampleMeetings()) },
            calculator: LauncherCalculator(
                now: { Date(timeIntervalSince1970: 1_765_800_000) },
                localTimeZone: TimeZone(identifier: "Europe/Helsinki")!
            ),
            frecencyStore: store,
            actions: .inert,
            emojiIndex: LauncherEmojiIndex(entries: emojiEntries),
            emojiInserter: .inert(canInsert: true)
        )
        controller.seedPreviewState(
            apps: sampleApps(),
            mysli: LauncherMysliActions.items(for: LauncherMysliState(enabledTools: Set(MysliTool.allCases), keepAwakeActive: true)),
            meetings: sampleMeetings(),
            query: query,
            mode: mode,
            openActionMenu: openActionMenu,
            frontApp: frontApp,
            menuSnapshot: menuSnapshot,
            menuAccessibilityDenied: menuAccessibilityDenied,
            fileMatches: fileMatches,
            filePreviewVisual: filePreviewVisual,
            expandedFilePreviewVisual: expandedFilePreviewVisual
        )

        let icons = LauncherIconCache(loader: { _ in nil })
        let panel = LauncherPanel(controller: controller, screens: PreviewScreens(), iconCache: icons)
        panel.bindController()
        panel.reload()
        return AppKitPreview.host(contentOf: panel)
    }

    static func settingsPage(withSpotlightConflict: Bool) -> NSViewController {
        let defaults = PreviewDefaults()
        let settings = Settings(defaults: defaults.values, loginItem: PreviewLoginItem())
        settings.launcherEnabled = true
        let controller = SettingsWindowController(
            settings: settings,
            apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            permissionActions: .inert,
            meetingLanguages: FixedMeetingLanguages.sample,
            openURL: { _ in }
        )
        if withSpotlightConflict {
            controller.showLauncherConflicts([.openLauncher])
        }
        return controller.makePreview(retaining: defaults, page: .launcher)
    }

    static func sampleApps() -> [LauncherItem] {
        [
            LauncherItem(
                id: "com.apple.Safari",
                category: .app,
                title: "Safari",
                subtitle: "Application",
                searchAliases: ["browser", "web"],
                symbolName: "safari",
                isRunning: true,
                primaryAction: .openApp(url: URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"), bundleID: "com.apple.Safari"),
                secondaryActions: [.revealInFinder, .hideApp, .quitApp, .forceQuitApp, .copyPath]
            ),
            LauncherItem(
                id: "com.apple.Terminal",
                category: .app,
                title: "Terminal",
                subtitle: "Utilities",
                searchAliases: ["shell", "zsh"],
                symbolName: "terminal",
                isRunning: true,
                primaryAction: .openApp(url: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), bundleID: "com.apple.Terminal"),
                secondaryActions: [.revealInFinder, .hideApp, .quitApp, .forceQuitApp, .copyPath]
            ),
            LauncherItem(
                id: "com.apple.dt.Xcode",
                category: .app,
                title: "Xcode",
                subtitle: "Application",
                symbolName: "hammer",
                isRunning: false,
                primaryAction: .openApp(url: URL(fileURLWithPath: "/Applications/Xcode.app"), bundleID: "com.apple.dt.Xcode"),
                secondaryActions: [.revealInFinder, .copyPath]
            ),
            LauncherItem(
                id: "com.apple.Notes",
                category: .app,
                title: "Notes",
                subtitle: "Application",
                symbolName: "note.text",
                isRunning: false,
                primaryAction: .openApp(url: URL(fileURLWithPath: "/System/Applications/Notes.app"), bundleID: "com.apple.Notes"),
                secondaryActions: [.revealInFinder, .copyPath]
            ),
        ]
    }

    static func sampleMeetings() -> [LauncherItem] {
        [
            LauncherItem(
                id: "/tmp/2026-12-15_09-30",
                category: .meeting,
                title: "Weekly Safety Review",
                subtitle: "Meeting · Today, 09:30",
                searchAliases: ["2026-12-15_09-30", "meeting"],
                symbolName: MysliTool.meetings.symbolName,
                primaryAction: .openMeeting(folderURL: URL(fileURLWithPath: "/tmp/2026-12-15_09-30")),
                secondaryActions: [.revealInFinder, .copyPath],
                allowInEmptySuggestions: false
            )
        ]
    }

    static func sampleEmojiEntries() -> [LauncherEmojiEntry] {
        [
            LauncherEmojiEntry(baseGlyph: "🔥", name: "Fire", keywords: ["flame", "hot", "lit"], category: .nature),
            LauncherEmojiEntry(baseGlyph: "👍", name: "Thumbs Up", keywords: ["yes", "approve", "ok"], category: .people, skinToneVariants: ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"]),
            LauncherEmojiEntry(baseGlyph: "😀", name: "Grinning Face", keywords: ["smile", "happy"], category: .smileys),
            LauncherEmojiEntry(baseGlyph: "😂", name: "Face with Tears of Joy", keywords: ["laugh", "lol"], category: .smileys),
            LauncherEmojiEntry(baseGlyph: "🎉", name: "Party Popper", keywords: ["celebrate", "tada"], category: .activities),
            LauncherEmojiEntry(baseGlyph: "🚀", name: "Rocket", keywords: ["launch", "ship", "space"], category: .travel),
            LauncherEmojiEntry(baseGlyph: "✨", name: "Sparkles", keywords: ["magic", "shine"], category: .activities),
            LauncherEmojiEntry(baseGlyph: "❤️", name: "Red Heart", keywords: ["love"], category: .smileys),
            LauncherEmojiEntry(baseGlyph: "🚒", name: "Fire Engine", keywords: ["truck", "fire"], category: .travel),
            LauncherEmojiEntry(baseGlyph: "🧨", name: "Firecracker", keywords: ["fire", "boom"], category: .activities),
            LauncherEmojiEntry(baseGlyph: "⌘", name: "Command Key", keywords: ["cmd", "mac", "shortcut"], category: .symbols, isSymbol: true),
            LauncherEmojiEntry(baseGlyph: "⌥", name: "Option Key", keywords: ["alt", "mac"], category: .symbols, isSymbol: true),
            LauncherEmojiEntry(baseGlyph: "⌃", name: "Control Key", keywords: ["ctrl", "mac"], category: .symbols, isSymbol: true),
            LauncherEmojiEntry(baseGlyph: "⇧", name: "Shift Key", keywords: ["shift", "mac"], category: .symbols, isSymbol: true),
            LauncherEmojiEntry(baseGlyph: "→", name: "Rightwards Arrow", keywords: ["arrow", "right"], category: .symbols, isSymbol: true),
            LauncherEmojiEntry(baseGlyph: "✓", name: "Check Mark", keywords: ["check", "done"], category: .symbols, isSymbol: true),
        ]
    }

    static func sampleMenuFrontApp() -> LauncherFrontApp {
        LauncherFrontApp(
            pid: 5150,
            localizedName: "Xcode"
        )
    }

    static func sampleMenuSnapshot() -> LauncherMenuBarSnapshot {
        LauncherMenuBarSnapshot.preview(
            frontApp: sampleMenuFrontApp(),
            items: [
                LauncherMenuBarItem(id: "menu.0", title: "Export…", path: ["File"], shortcutHint: "⇧⌘E"),
                LauncherMenuBarItem(id: "menu.1", title: "PDF…", path: ["File", "Export As"], shortcutHint: "⇧⌘P"),
                LauncherMenuBarItem(id: "menu.2", title: "Export Localizations…", path: ["Product"], shortcutHint: nil),
                LauncherMenuBarItem(id: "menu.3", title: "Build", path: ["Product"], shortcutHint: "⌘B"),
                LauncherMenuBarItem(id: "menu.4", title: "Test", path: ["Product"], shortcutHint: "⌘U"),
                LauncherMenuBarItem(id: "menu.5", title: "Re-Indent", path: ["Editor", "Structure"], shortcutHint: "⌃I"),
            ]
        )
    }

    static func sampleFileMatches() -> [LauncherFileMatch] {
        let modified = Date(timeIntervalSince1970: 1_765_800_000)
        return [
            LauncherFileMatch(
                file: LauncherFileMetadata(
                    url: URL(fileURLWithPath: "/Users/demo/work/mysli/docs/launcher.md"),
                    name: "launcher.md",
                    parentPath: "~/work/mysli/docs",
                    isDirectory: false,
                    isDataless: false,
                    size: 18_420,
                    modifiedAt: modified
                ),
                score: 240,
                matchedUTF16Ranges: [NSRange(location: 0, length: 8)]
            ),
            LauncherFileMatch(
                file: LauncherFileMetadata(
                    url: URL(fileURLWithPath: "/Users/demo/work/mysli/Mysli/LauncherPanel.swift"),
                    name: "LauncherPanel.swift",
                    parentPath: "~/work/mysli/Mysli",
                    isDirectory: false,
                    isDataless: false,
                    size: 29_104,
                    modifiedAt: modified.addingTimeInterval(-3600)
                ),
                score: 210,
                matchedUTF16Ranges: [NSRange(location: 0, length: 8)]
            ),
            LauncherFileMatch(
                file: LauncherFileMetadata(
                    url: URL(fileURLWithPath: "/Users/demo/work/mysli/docs"),
                    name: "docs",
                    parentPath: "~/work/mysli",
                    isDirectory: true,
                    isDataless: false,
                    size: 0,
                    modifiedAt: modified.addingTimeInterval(-7200)
                ),
                score: 160,
                matchedUTF16Ranges: []
            ),
        ]
    }

    static let sampleMarkdownPreview = """
    # Launcher

    Direction B floating search capsule + morphing Liquid Glass drawer.

    ## Modes
    - `All` — apps, settings, actions, calculator, and top files
    - `Files` — local file index with live content previews
    - `Menu` — frontmost app menu bar search
    - `Emoji & Symbols` — grid picker on `⌃⌘Space`
    """

    static let sampleSwiftPreview = """
    import Cocoa

    @MainActor
    final class LauncherPanel: FloatingPanel {
        // Unified Liquid Glass drawer expands in place on ⌘Y.
        func reload() {
            let isExpanded = controller.isExpandedFilePreviewOpen
            expandedFilePreviewView.isHidden = !isExpanded
            updatePanelFrameForCurrentHeight()
        }
    }
    """

    static func sampleDatalessFileMatches() -> [LauncherFileMatch] {
        [
            LauncherFileMatch(
                file: LauncherFileMetadata(
                    url: URL(fileURLWithPath: "/Users/demo/Documents/Q4-Archive.zip"),
                    name: "Q4-Archive.zip",
                    parentPath: "~/Documents",
                    isDirectory: false,
                    isDataless: true,
                    size: 482_100_000,
                    modifiedAt: Date(timeIntervalSince1970: 1_765_700_000)
                ),
                score: 200,
                matchedUTF16Ranges: [NSRange(location: 3, length: 7)]
            )
        ]
    }
}

@MainActor
private final class InertDiscoverer: LauncherAppDiscovering {
    func start(onUpdate: @escaping @MainActor ([LauncherAppRecord]) -> Void) -> Bool { true }
    func stop() {}
    func makeFallbackScanner() -> @Sendable () -> [LauncherAppRecord] { { [] } }
}

private final class InertRunningApps: LauncherRunningAppControlling {
    func runningApps() -> [LauncherRunningApp] { [] }
    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool { false }
    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool { false }
    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool { false }
}
#endif
