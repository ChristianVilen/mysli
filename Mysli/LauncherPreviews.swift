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

#Preview("Launcher · Settings (Spotlight Conflict)") {
    LauncherPreview.settingsPage(withSpotlightConflict: true)
}

@MainActor
private enum LauncherPreview {
    static func panel(query: String, openActionMenu: Bool = false) -> NSViewController {
        let discoverer = InertDiscoverer()
        let appIndex = LauncherAppIndex(discoverer: discoverer)
        let running = InertRunningApps()
        let store = LauncherFrecencyStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("mysli-preview-\(UUID().uuidString).json")
        )
        let controller = LauncherController(
            appIndex: appIndex,
            runningApps: running,
            mysliState: { LauncherMysliState(enabledTools: Set(MysliTool.allCases), keepAwakeActive: true) },
            refreshMeetings: { _, done in done(sampleMeetings()) },
            calculator: LauncherCalculator(
                now: { Date(timeIntervalSince1970: 1_765_800_000) },
                localTimeZone: TimeZone(identifier: "Europe/Helsinki")!
            ),
            frecencyStore: store,
            actions: .inert
        )
        controller.seedPreviewState(
            apps: sampleApps(),
            mysli: LauncherMysliActions.items(for: LauncherMysliState(enabledTools: Set(MysliTool.allCases), keepAwakeActive: true)),
            meetings: sampleMeetings(),
            query: query,
            openActionMenu: openActionMenu
        )

        let icons = LauncherIconCache(loader: { _ in nil })
        let panel = LauncherPanel(controller: controller, screens: PreviewScreens(), iconCache: icons)
        panel.bindController()
        panel.reload()
        return AppKitPreview.host(contentOf: panel)
    }

    static func settingsPage(withSpotlightConflict: Bool) -> NSViewController {
        let defaults = PreviewDefaults()
        let settings = Settings(defaults: defaults.values, loginItem: LauncherPreviewLoginItem())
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
}

@MainActor
private final class InertDiscoverer: LauncherAppDiscovering {
    func start(onUpdate: @escaping @MainActor ([LauncherAppRecord]) -> Void) -> Bool { true }
    func stop() {}
    func scanFallbackDirectories() -> [LauncherAppRecord] { [] }
}

private final class InertRunningApps: LauncherRunningAppControlling {
    func runningApps() -> [LauncherRunningApp] { [] }
    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool { false }
    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool { false }
    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool { false }
}

private struct LauncherPreviewLoginItem: LoginItemManaging {
    var isEnabled: Bool { false }
    func setEnabled(_ enabled: Bool) throws {}
}
#endif
