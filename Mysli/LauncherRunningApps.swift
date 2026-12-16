import Cocoa

/// Value snapshot of a currently running macOS application.
struct LauncherRunningApp: Sendable, Equatable {
    let bundleID: String?
    let bundleURL: URL?

    init(
        bundleID: String? = nil,
        bundleURL: URL? = nil
    ) {
        self.bundleID = bundleID
        self.bundleURL = bundleURL
    }
}

/// Pre-indexed set of running application bundle IDs and canonical bundle paths so enriching
/// installed apps requires zero per-item filesystem symlink resolution.
struct LauncherRunningAppSnapshot: Sendable, Equatable {
    let bundleIDs: Set<String>
    let paths: Set<String>

    init(
        runningApps: [LauncherRunningApp],
        canonicalURL: (URL) -> URL = LauncherAppIndex.defaultCanonicalURL
    ) {
        var ids: Set<String> = []
        var paths: Set<String> = []
        for app in runningApps {
            if let bundleID = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleID.isEmpty {
                ids.insert(bundleID.lowercased())
            }
            if let bundleURL = app.bundleURL {
                paths.insert(canonicalURL(bundleURL).path.lowercased())
            }
        }
        self.bundleIDs = ids
        self.paths = paths
    }

    func contains(bundleID: String?, canonicalPath: String) -> Bool {
        if let bundleID, bundleIDs.contains(bundleID.lowercased()) {
            return true
        }
        return paths.contains(canonicalPath.lowercased())
    }
}

/// Injectable seam for inspecting and controlling running macOS applications
/// without requiring Accessibility or other special permissions.
protocol LauncherRunningAppControlling: AnyObject {
    func runningApps() -> [LauncherRunningApp]
    @discardableResult
    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool
    @discardableResult
    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool
    @discardableResult
    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool
}

/// Production controller backed by `NSWorkspace.shared.runningApplications`.
final class WorkspaceRunningAppController: LauncherRunningAppControlling {
    private let runningApplications: () -> [NSRunningApplication]
    private let canonicalURL: (URL) -> URL
    private let currentPID: pid_t

    init(
        workspace: NSWorkspace = .shared,
        runningApplications: (() -> [NSRunningApplication])? = nil,
        canonicalURL: @escaping (URL) -> URL = LauncherAppIndex.defaultCanonicalURL,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        self.runningApplications = runningApplications ?? { workspace.runningApplications }
        self.canonicalURL = canonicalURL
        self.currentPID = currentPID
    }

    func runningApps() -> [LauncherRunningApp] {
        runningApplications().compactMap { app in
            guard !app.isTerminated, app.processIdentifier != currentPID else { return nil }
            return LauncherRunningApp(
                bundleID: app.bundleIdentifier,
                bundleURL: app.bundleURL
            )
        }
    }

    @discardableResult
    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        var succeeded = false
        for app in matchingApplications(bundleID: bundleID, bundleURL: bundleURL) where app.terminate() {
            succeeded = true
        }
        return succeeded
    }

    @discardableResult
    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool {
        var succeeded = false
        for app in matchingApplications(bundleID: bundleID, bundleURL: bundleURL) where app.hide() {
            succeeded = true
        }
        return succeeded
    }

    @discardableResult
    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        var succeeded = false
        for app in matchingApplications(bundleID: bundleID, bundleURL: bundleURL) where app.forceTerminate() {
            succeeded = true
        }
        return succeeded
    }

    private func matchingApplications(bundleID: String?, bundleURL: URL?) -> [NSRunningApplication] {
        let targetID = bundleID?.lowercased()
        let targetPath = bundleURL.map { canonicalURL($0).path.lowercased() }

        return runningApplications().filter { app in
            guard !app.isTerminated, app.processIdentifier != currentPID else { return false }
            if let targetID, !targetID.isEmpty,
               let appID = app.bundleIdentifier?.lowercased(),
               appID == targetID {
                return true
            }
            if let targetPath,
               let appURL = app.bundleURL,
               canonicalURL(appURL).path.lowercased() == targetPath {
                return true
            }
            return false
        }
    }
}

/// Enriches app launcher items with live running state and running-app controls,
/// and routes running-app secondary actions through `LauncherRunningAppControlling`.
enum LauncherRunningApps {
    private static let runningActionKinds: Set<LauncherSecondaryActionKind> = [
        .hideApp,
        .quitApp,
        .forceQuitApp,
    ]

    static func snapshot(
        using controller: LauncherRunningAppControlling,
        canonicalURL: (URL) -> URL = LauncherAppIndex.defaultCanonicalURL
    ) -> LauncherRunningAppSnapshot {
        LauncherRunningAppSnapshot(runningApps: controller.runningApps(), canonicalURL: canonicalURL)
    }

    static func enrich(
        _ items: [LauncherItem],
        using controller: LauncherRunningAppControlling,
        canonicalURL: (URL) -> URL = LauncherAppIndex.defaultCanonicalURL
    ) -> [LauncherItem] {
        enrich(items, runningApps: controller.runningApps(), canonicalURL: canonicalURL)
    }

    static func enrich(
        _ items: [LauncherItem],
        runningApps: [LauncherRunningApp],
        canonicalURL: (URL) -> URL = LauncherAppIndex.defaultCanonicalURL
    ) -> [LauncherItem] {
        let snapshot = LauncherRunningAppSnapshot(runningApps: runningApps, canonicalURL: canonicalURL)
        return items.map { enrich($0, snapshot: snapshot) }
    }

    static func enrich(_ item: LauncherItem, snapshot: LauncherRunningAppSnapshot) -> LauncherItem {
        guard item.category == .app, case .openApp(let url, let bundleID) = item.primaryAction else {
            return item
        }

        // `LauncherAppIndex` already supplies canonical URLs, so match directly on bundleID
        // or the pre-canonicalized path string without per-item symlink resolution.
        let isRunning = snapshot.contains(bundleID: bundleID, canonicalPath: url.path)

        let baseActions = item.secondaryActions.filter { !runningActionKinds.contains($0.kind) }
        let secondaryActions: [LauncherSecondaryAction]
        if isRunning {
            var actions = baseActions
            if let revealIndex = actions.firstIndex(where: { $0.kind == .revealInFinder }) {
                actions.insert(contentsOf: [.hideApp, .quitApp, .forceQuitApp], at: revealIndex + 1)
            } else {
                actions.append(contentsOf: [.hideApp, .quitApp, .forceQuitApp])
            }
            secondaryActions = actions
        } else {
            secondaryActions = baseActions
        }

        if item.isRunning == isRunning && item.secondaryActions == secondaryActions {
            return item
        }

        return LauncherItem(
            id: item.id,
            category: item.category,
            title: item.title,
            subtitle: item.subtitle,
            searchAliases: item.searchAliases,
            iconPath: item.iconPath,
            symbolName: item.symbolName,
            shortcutHint: item.shortcutHint,
            isRunning: isRunning,
            primaryAction: item.primaryAction,
            secondaryActions: secondaryActions,
            allowInEmptySuggestions: item.allowInEmptySuggestions
        )
    }

    @discardableResult
    static func perform(
        _ kind: LauncherSecondaryActionKind,
        on item: LauncherItem,
        using controller: LauncherRunningAppControlling
    ) -> Bool {
        guard case .openApp(let url, let bundleID) = item.primaryAction else { return false }
        switch kind {
        case .hideApp:
            return controller.hideApp(bundleID: bundleID, bundleURL: url)
        case .quitApp:
            return controller.quitApp(bundleID: bundleID, bundleURL: url)
        case .forceQuitApp:
            return controller.forceQuitApp(bundleID: bundleID, bundleURL: url)
        case .revealInFinder, .copyPath, .copyFile, .quickLook, .copyMenuPath:
            return false
        }
    }
}
