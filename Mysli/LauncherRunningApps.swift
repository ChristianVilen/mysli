import Cocoa

/// Value snapshot of a currently running macOS application.
struct LauncherRunningApp: Sendable, Equatable {
    let processIdentifier: pid_t
    let bundleID: String?
    let bundleURL: URL?
    let localizedName: String?
    let isHidden: Bool

    init(
        processIdentifier: pid_t,
        bundleID: String? = nil,
        bundleURL: URL? = nil,
        localizedName: String? = nil,
        isHidden: Bool = false
    ) {
        self.processIdentifier = processIdentifier
        self.bundleID = bundleID
        self.bundleURL = bundleURL
        self.localizedName = localizedName
        self.isHidden = isHidden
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
    private let workspace: NSWorkspace
    private let canonicalURL: (URL) -> URL

    init(
        workspace: NSWorkspace = .shared,
        canonicalURL: @escaping (URL) -> URL = LauncherAppIndex.defaultCanonicalURL
    ) {
        self.workspace = workspace
        self.canonicalURL = canonicalURL
    }

    func runningApps() -> [LauncherRunningApp] {
        workspace.runningApplications.compactMap { app in
            guard !app.isTerminated else { return nil }
            return LauncherRunningApp(
                processIdentifier: app.processIdentifier,
                bundleID: app.bundleIdentifier,
                bundleURL: app.bundleURL,
                localizedName: app.localizedName,
                isHidden: app.isHidden
            )
        }
    }

    @discardableResult
    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let targets = matchingApplications(bundleID: bundleID, bundleURL: bundleURL)
        return targets.reduce(false) { succeeded, app in
            app.terminate() || succeeded
        }
    }

    @discardableResult
    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let targets = matchingApplications(bundleID: bundleID, bundleURL: bundleURL)
        return targets.reduce(false) { succeeded, app in
            app.hide() || succeeded
        }
    }

    @discardableResult
    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        let targets = matchingApplications(bundleID: bundleID, bundleURL: bundleURL)
        return targets.reduce(false) { succeeded, app in
            app.forceTerminate() || succeeded
        }
    }

    private func matchingApplications(bundleID: String?, bundleURL: URL?) -> [NSRunningApplication] {
        let targetID = bundleID?.lowercased()
        let targetPath = bundleURL.map { canonicalURL($0).path.lowercased() }

        return workspace.runningApplications.filter { app in
            guard !app.isTerminated else { return false }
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
        var runningBundleIDs: Set<String> = []
        var runningPaths: Set<String> = []
        for app in runningApps {
            if let bundleID = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleID.isEmpty {
                runningBundleIDs.insert(bundleID.lowercased())
            }
            if let bundleURL = app.bundleURL {
                runningPaths.insert(canonicalURL(bundleURL).path.lowercased())
            }
        }

        return items.map { item in
            guard item.category == .app, case .openApp(let url, let bundleID) = item.primaryAction else {
                return item
            }

            let matchesBundleID = bundleID
                .map { runningBundleIDs.contains($0.lowercased()) } ?? false
            let matchesPath = runningPaths.contains(canonicalURL(url).path.lowercased())
            let isRunning = matchesBundleID || matchesPath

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

            return LauncherItem(
                id: item.id,
                category: item.category,
                title: item.title,
                subtitle: item.subtitle,
                searchAliases: item.searchAliases,
                iconPath: item.iconPath,
                symbolName: item.symbolName,
                isRunning: isRunning,
                primaryAction: item.primaryAction,
                secondaryActions: secondaryActions,
                allowInEmptySuggestions: item.allowInEmptySuggestions
            )
        }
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
        case .revealInFinder, .copyPath:
            return false
        }
    }
}
