import XCTest
@testable import Mysli

final class LauncherSourcesTests: XCTestCase {
    // MARK: - App Index: Filtering, Deduplication, Aliases

    func testAppIndexFiltersCoreServicesHelpersNestedHelpersAndMysli() {
        let records = [
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
                bundleID: "com.apple.finder",
                displayName: "Finder"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/System/Library/CoreServices/Dock.app"),
                bundleID: "com.apple.dock",
                displayName: "Dock"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/System/Library/CoreServices/CoreServicesUIAgent.app"),
                bundleID: "com.apple.coreservices.uiagent",
                displayName: "CoreServicesUIAgent"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/System/Library/CoreServices/Applications/Screen Sharing.app"),
                bundleID: "com.apple.ScreenSharing",
                displayName: "Screen Sharing"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app"),
                bundleID: "com.apple.iphonesimulator",
                displayName: "Simulator"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Applications/Instruments.app"),
                bundleID: "com.apple.dt.Instruments",
                displayName: "Instruments"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Xcode.app/Contents/SharedFrameworks/Foo.framework/Helper.app"),
                bundleID: "com.apple.dt.Helper",
                displayName: "Helper"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Slack.app/Contents/Frameworks/Slack Helper.app"),
                bundleID: "com.tinyspeck.slackmacgap.helper",
                displayName: "Slack Helper"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Mysli.app"),
                bundleID: "io.github.christianvilen.mysli",
                displayName: "Mysli"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Mysli RC.app"),
                bundleID: "io.github.christianvilen.mysli.rc",
                displayName: "Mysli RC"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Users/test/.Trash/OldApp.app"),
                bundleID: "com.example.old",
                displayName: "OldApp"
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/Applications/Readme.txt"),
                bundleID: nil,
                displayName: "Readme"
            ),
        ]

        let items = LauncherAppIndex.buildItems(
            from: records,
            excludedBundleIDs: ["io.github.christianvilen.mysli", "io.github.christianvilen.mysli.rc"],
            canonicalURL: { $0 }
        )

        XCTAssertEqual(items.map(\.title), ["Finder", "Instruments", "Screen Sharing", "Simulator"])
        XCTAssertEqual(items.first(where: { $0.title == "Simulator" })?.subtitle, "Developer Tool")
        XCTAssertEqual(items.first(where: { $0.title == "Finder" })?.subtitle, "System")
    }

    func testAppIndexDeduplicatesByCanonicalURLAndBundleIDPreferringApplications() {
        let symlink = URL(fileURLWithPath: "/Users/test/Desktop/SafariLink.app")
        let canonicalSafari = URL(fileURLWithPath: "/Applications/Safari.app")
        let userCopySafari = URL(fileURLWithPath: "/Users/test/Applications/Safari.app")
        let setappApp = URL(fileURLWithPath: "/Applications/Setapp/CleanShot X.app")

        let records = [
            LauncherAppRecord(url: userCopySafari, bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: symlink, bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: canonicalSafari, bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: setappApp, bundleID: nil, displayName: "CleanShot X"),
            LauncherAppRecord(url: setappApp, bundleID: nil, displayName: "CleanShot X"),
        ]

        let items = LauncherAppIndex.buildItems(
            from: records,
            excludedBundleIDs: [],
            canonicalURL: { url in
                url == symlink ? canonicalSafari : url
            }
        )

        XCTAssertEqual(items.count, 2)
        let safari = try? XCTUnwrap(items.first { $0.id == "com.apple.Safari" })
        XCTAssertEqual(safari?.primaryAction, .openApp(url: canonicalSafari, bundleID: "com.apple.Safari"))
        XCTAssertEqual(safari?.iconPath, canonicalSafari.path)

        let cleanshot = try? XCTUnwrap(items.first { $0.title == "CleanShot X" })
        XCTAssertEqual(cleanshot?.id, setappApp.path)
        XCTAssertEqual(cleanshot?.subtitle, "Setapp")
    }

    func testAppIndexPreservesLocalizedDisplayNameAndBundleNameAliases() throws {
        let records = [
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/System/Applications/System Settings.app"),
                bundleID: "com.apple.systempreferences",
                displayName: "Järjestelmäasetukset.app",
                bundleName: "System Settings",
                alternateNames: ["Settings.app", "System Preferences"]
            ),
            LauncherAppRecord(
                url: URL(fileURLWithPath: "/System/Applications/Calculator.app"),
                bundleID: "com.apple.calculator",
                displayName: "Laskin",
                bundleName: "Calculator",
                alternateNames: ["Calc"]
            ),
        ]

        let items = LauncherAppIndex.buildItems(from: records, excludedBundleIDs: [], canonicalURL: { $0 })

        let settings = try XCTUnwrap(items.first { $0.id == "com.apple.systempreferences" })
        XCTAssertEqual(settings.title, "Järjestelmäasetukset")
        XCTAssertTrue(settings.searchAliases.contains("System Settings"))
        XCTAssertTrue(settings.searchAliases.contains("Settings"))
        XCTAssertTrue(settings.searchAliases.contains("prefs"))
        XCTAssertFalse(settings.searchAliases.contains("Järjestelmäasetukset"))

        let calc = try XCTUnwrap(items.first { $0.id == "com.apple.calculator" })
        XCTAssertEqual(calc.title, "Laskin")
        XCTAssertEqual(calc.searchAliases, ["Calculator", "Calc"])
    }

    @MainActor
    func testAppIndexFallsBackWhenLiveDiscoveryFailsToStartOrReturnsEmpty() {
        let fallbackApp = LauncherAppRecord(
            url: URL(fileURLWithPath: "/Applications/Safari.app"),
            bundleID: "com.apple.Safari",
            displayName: "Safari"
        )
        let liveApp = LauncherAppRecord(
            url: URL(fileURLWithPath: "/Applications/Ghostty.app"),
            bundleID: "com.mitchellh.ghostty",
            displayName: "Ghostty"
        )

        // Case 1: start() returns false -> immediate fallback scan
        let failingDiscoverer = FakeAppDiscoverer(startResult: false, fallbackRecords: [fallbackApp])
        let failingIndex = LauncherAppIndex(discoverer: failingDiscoverer, excludedBundleIDs: [], canonicalURL: { $0 })
        failingIndex.start()
        XCTAssertEqual(failingDiscoverer.fallbackScanCount, 1)
        XCTAssertEqual(failingIndex.items.map(\.title), ["Safari"])

        // Case 2: start() succeeds, Spotlight delivers empty -> fallback scan; later live update replaces it
        let liveDiscoverer = FakeAppDiscoverer(startResult: true, fallbackRecords: [fallbackApp])
        let liveIndex = LauncherAppIndex(discoverer: liveDiscoverer, excludedBundleIDs: [], canonicalURL: { $0 })
        var changeCounts: [Int] = []
        liveIndex.onChange = { changeCounts.append($0.count) }
        liveIndex.start()
        XCTAssertEqual(liveDiscoverer.fallbackScanCount, 0)

        liveDiscoverer.emit([])
        XCTAssertEqual(liveDiscoverer.fallbackScanCount, 1)
        XCTAssertEqual(liveIndex.items.map(\.title), ["Safari"])

        liveDiscoverer.emit([liveApp])
        XCTAssertEqual(liveDiscoverer.fallbackScanCount, 1)
        XCTAssertEqual(liveIndex.items.map(\.title), ["Ghostty"])
        XCTAssertEqual(changeCounts, [1, 1])

        liveIndex.stop()
        XCTAssertTrue(liveDiscoverer.didStop)
    }

    func testFallbackDirectoryScannerFindsAppsAndNestedXcodeTools() throws {
        let root = try makeTemporaryDirectory()
        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        let safariDir = appsDir.appendingPathComponent("Safari.app", isDirectory: true)
        let xcodeSimulatorDir = appsDir
            .appendingPathComponent("Xcode.app/Contents/Developer/Applications/Simulator.app", isDirectory: true)
        let ignoredHelperDir = appsDir
            .appendingPathComponent("Slack.app/Contents/Frameworks/Slack Helper.app", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: safariDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: xcodeSimulatorDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: ignoredHelperDir, withIntermediateDirectories: true)

        let scanned = LauncherAppDirectoryScanner.scan(directories: [appsDir], fileManager: fm)
        let items = LauncherAppIndex.buildItems(from: scanned, excludedBundleIDs: [], canonicalURL: { $0 })

        XCTAssertEqual(items.map(\.title), ["Safari", "Simulator", "Slack", "Xcode"])
    }

    // MARK: - System Settings

    func testSystemSettingsCuratedListHasValidURLsUniqueIDsAndHelpfulAliases() {
        let items = LauncherSystemSettings.items
        XCTAssertGreaterThanOrEqual(items.count, 28)

        let ids = items.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "Every System Settings pane must have a unique id")

        for item in items {
            XCTAssertEqual(item.category, .systemSetting)
            XCTAssertFalse(item.title.isEmpty)
            XCTAssertTrue(item.allowInEmptySuggestions)
            XCTAssertNotNil(item.symbolName)
            guard case .openSystemSetting(let url) = item.primaryAction else {
                return XCTFail("Expected .openSystemSetting primaryAction for \(item.id)")
            }
            XCTAssertEqual(url.scheme, "x-apple.systempreferences", "Invalid URL scheme for \(item.id)")
            XCTAssertFalse(url.absoluteString.replacingOccurrences(of: "x-apple.systempreferences:", with: "").isEmpty)
            XCTAssertTrue(item.searchAliases.contains("prefs"))
        }

        let allAliases = Set(items.flatMap(\.searchAliases))
        for expected in ["dark mode", "shortcuts", "permissions", "wifi", "bluetooth", "screensaver"] {
            XCTAssertTrue(allAliases.contains(expected), "Missing expected alias: \(expected)")
        }
    }

    // MARK: - Dynamic Mysli Actions

    func testDisabledToolsEmitOnlyAlwaysAvailableAppActions() {
        let state = LauncherMysliState(
            enabledTools: [],
            meetingState: .recording,
            keepAwakeActive: true,
            keepAwakeLabel: "1h left",
            hasLastDictation: true
        )

        let actions = actionIDs(for: state)
        XCTAssertEqual(actions, [.openSettings, .openPermissions, .openLogs])
    }

    func testMeetingActionsSwapCleanlyAcrossIdleRecordingAndPausedStates() {
        let idle = actionIDs(for: LauncherMysliState(enabledTools: [.meetings], meetingState: .idle))
        XCTAssertEqual(idle, [.startMeetingRecording, .openMeetings, .openSettings, .openPermissions, .openLogs])

        let recording = actionIDs(for: LauncherMysliState(enabledTools: [.meetings], meetingState: .recording))
        XCTAssertEqual(recording, [
            .pauseMeetingRecording,
            .stopMeetingRecording,
            .writeMeetingNotes,
            .openMeetings,
            .openSettings,
            .openPermissions,
            .openLogs,
        ])

        let paused = actionIDs(for: LauncherMysliState(enabledTools: [.meetings], meetingState: .paused))
        XCTAssertEqual(paused, [
            .resumeMeetingRecording,
            .stopMeetingRecording,
            .writeMeetingNotes,
            .openMeetings,
            .openSettings,
            .openPermissions,
            .openLogs,
        ])
    }

    func testWindowTilingActionsAppearOnlyWhenWindowsToolIsEnabled() {
        let disabled = actionIDs(for: LauncherMysliState(enabledTools: [.screenshots]))
        let tilingActions: [LauncherMysliActionID] = [
            .tileLeft, .tileRight, .tileTop, .tileBottom, .tileMaximize, .tileCenter,
        ]
        for action in tilingActions {
            XCTAssertFalse(disabled.contains(action))
        }

        let enabled = actionIDs(for: LauncherMysliState(enabledTools: [.windows]))
        XCTAssertEqual(Array(enabled.prefix(tilingActions.count)), tilingActions)
    }

    func testKeepAwakeOffAppearsProminentlyOnlyWhenActive() throws {
        let inactive = LauncherMysliActions.items(
            for: LauncherMysliState(enabledTools: [.keepAwake], keepAwakeActive: false)
        )
        let inactiveIDs = inactive.compactMap(extractMysliActionID)
        XCTAssertFalse(inactiveIDs.contains(.keepAwakeOff))
        XCTAssertEqual(
            Array(inactiveIDs.prefix(5)),
            [.keepAwake30m, .keepAwake1h, .keepAwake2h, .keepAwake4h, .keepAwakeIndefinitely]
        )

        let active = LauncherMysliActions.items(
            for: LauncherMysliState(enabledTools: [.keepAwake], keepAwakeActive: true, keepAwakeLabel: "45 min left")
        )
        let first = try XCTUnwrap(active.first)
        XCTAssertEqual(first.primaryAction, .runMysliAction(.keepAwakeOff))
        XCTAssertEqual(first.subtitle, "Keep Awake · 45 min left")
    }

    func testPasteLastDictationRequiresDictationEnabledAndHasLastDictation() {
        let disabledWithDictation = actionIDs(for: LauncherMysliState(enabledTools: [], hasLastDictation: true))
        XCTAssertFalse(disabledWithDictation.contains(.pasteLastDictation))

        let enabledWithoutDictation = actionIDs(for: LauncherMysliState(enabledTools: [.dictation], hasLastDictation: false))
        XCTAssertFalse(enabledWithoutDictation.contains(.pasteLastDictation))

        let enabledWithDictation = actionIDs(for: LauncherMysliState(enabledTools: [.dictation], hasLastDictation: true))
        XCTAssertTrue(enabledWithDictation.contains(.pasteLastDictation))
    }

    func testAppActionsUseInjectedAppName() {
        let items = LauncherMysliActions.items(
            for: LauncherMysliState(enabledTools: []),
            appName: "Mysli RC"
        )
        XCTAssertEqual(items.map(\.title), [
            "Open Mysli RC Settings",
            "Open Mysli RC Permissions",
            "Show Mysli RC Log",
        ])
    }

    // MARK: - Running Apps

    func testRunningAppsEnrichmentAddsControlsOnlyToRunningAppsAndIsIdempotent() throws {
        let safariURL = URL(fileURLWithPath: "/Applications/Safari.app")
        let notesURL = URL(fileURLWithPath: "/System/Applications/Notes.app")
        let safari = LauncherItem(
            id: "com.apple.Safari",
            category: .app,
            title: "Safari",
            subtitle: "Application",
            primaryAction: .openApp(url: safariURL, bundleID: "com.apple.Safari"),
            secondaryActions: [.revealInFinder, .copyPath]
        )
        let notes = LauncherItem(
            id: "com.apple.Notes",
            category: .app,
            title: "Notes",
            subtitle: "Application",
            primaryAction: .openApp(url: notesURL, bundleID: "com.apple.Notes"),
            secondaryActions: [.revealInFinder, .copyPath]
        )
        let setting = try XCTUnwrap(LauncherSystemSettings.items.first)

        let controller = FakeRunningAppController(apps: [
            LauncherRunningApp(processIdentifier: 42, bundleID: "com.apple.Safari", bundleURL: safariURL, localizedName: "Safari"),
        ])

        let enriched = LauncherRunningApps.enrich([safari, notes, setting], using: controller, canonicalURL: { $0 })
        XCTAssertTrue(enriched[0].isRunning)
        XCTAssertEqual(
            enriched[0].secondaryActions.map(\.kind),
            [.revealInFinder, .hideApp, .quitApp, .forceQuitApp, .copyPath]
        )
        XCTAssertFalse(enriched[1].isRunning)
        XCTAssertEqual(enriched[1].secondaryActions.map(\.kind), [.revealInFinder, .copyPath])
        XCTAssertEqual(enriched[2], setting)

        // Re-enriching while still running does not duplicate actions.
        let enrichedAgain = LauncherRunningApps.enrich(enriched, using: controller, canonicalURL: { $0 })
        XCTAssertEqual(enrichedAgain[0].secondaryActions.map(\.kind), [.revealInFinder, .hideApp, .quitApp, .forceQuitApp, .copyPath])

        // Re-enriching after Safari quits strips running controls.
        controller.apps = []
        let afterQuit = LauncherRunningApps.enrich(enrichedAgain, using: controller, canonicalURL: { $0 })
        XCTAssertFalse(afterQuit[0].isRunning)
        XCTAssertEqual(afterQuit[0].secondaryActions.map(\.kind), [.revealInFinder, .copyPath])
    }

    func testRunningAppsPerformDelegatesThroughController() {
        let url = URL(fileURLWithPath: "/Applications/Safari.app")
        let safari = LauncherItem(
            id: "com.apple.Safari",
            category: .app,
            title: "Safari",
            subtitle: "Application",
            primaryAction: .openApp(url: url, bundleID: "com.apple.Safari")
        )
        let controller = FakeRunningAppController(apps: [])

        XCTAssertTrue(LauncherRunningApps.perform(.hideApp, on: safari, using: controller))
        XCTAssertTrue(LauncherRunningApps.perform(.quitApp, on: safari, using: controller))
        XCTAssertTrue(LauncherRunningApps.perform(.forceQuitApp, on: safari, using: controller))
        XCTAssertFalse(LauncherRunningApps.perform(.revealInFinder, on: safari, using: controller))
        XCTAssertEqual(controller.recordedCalls, [
            "hide:com.apple.Safari",
            "quit:com.apple.Safari",
            "forceQuit:com.apple.Safari",
        ])
    }

    // MARK: - Meeting Source

    func testMeetingSourceReadsTitlesFromTemporaryDirectoryAndBlocksEmptySuggestions() throws {
        let root = try makeTemporaryDirectory()
        let first = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 9, 0))
        try first.write("# Transcript", to: .transcript)

        let second = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 10, 30))
        try second.saveDisplayTitle("Q4 Architecture Sync")
        try second.write("# Summary", to: .summary)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let source = LauncherMeetingSource(
            now: { localDate(2026, 12, 8, 15, 0) },
            calendar: calendar,
            locale: Locale(identifier: "en_GB")
        )

        let items = source.items(in: root)
        XCTAssertEqual(items.map(\.title), ["Q4 Architecture Sync", "Meeting on 2026-12-08 at 09:00"])
        XCTAssertEqual(items.map(\.id), [second.url.path, first.url.path])
        for item in items {
            XCTAssertEqual(item.category, .meeting)
            XCTAssertFalse(item.allowInEmptySuggestions, "Meeting titles must never appear in empty-query suggestions")
        }
        XCTAssertEqual(items[0].primaryAction, .openMeeting(folderURL: second.url))
        XCTAssertTrue(items[0].subtitle.contains("Today"))
    }

    func testLauncherItemStructurallyForbidsEmptySuggestionsForMeetings() {
        let item = LauncherItem(
            id: "/tmp/2026-12-08_10-30",
            category: .meeting,
            title: "Confidential Board Sync",
            subtitle: "Meeting",
            primaryAction: .openMeeting(folderURL: URL(fileURLWithPath: "/tmp/2026-12-08_10-30")),
            allowInEmptySuggestions: true
        )
        XCTAssertFalse(item.allowInEmptySuggestions)
    }

    // MARK: - Helpers

    private func actionIDs(for state: LauncherMysliState) -> [LauncherMysliActionID] {
        LauncherMysliActions.items(for: state).compactMap(extractMysliActionID)
    }

    private func extractMysliActionID(_ item: LauncherItem) -> LauncherMysliActionID? {
        guard case .runMysliAction(let id) = item.primaryAction else { return nil }
        return id
    }
}

@MainActor
private final class FakeAppDiscoverer: LauncherAppDiscovering {
    let startResult: Bool
    var fallbackRecords: [LauncherAppRecord]
    private(set) var fallbackScanCount = 0
    private(set) var didStop = false
    private var onUpdate: (@MainActor ([LauncherAppRecord]) -> Void)?

    init(startResult: Bool, fallbackRecords: [LauncherAppRecord]) {
        self.startResult = startResult
        self.fallbackRecords = fallbackRecords
    }

    func start(onUpdate: @escaping @MainActor ([LauncherAppRecord]) -> Void) -> Bool {
        self.onUpdate = onUpdate
        return startResult
    }

    func stop() {
        didStop = true
        onUpdate = nil
    }

    func scanFallbackDirectories() -> [LauncherAppRecord] {
        fallbackScanCount += 1
        return fallbackRecords
    }

    func emit(_ records: [LauncherAppRecord]) {
        onUpdate?(records)
    }
}

private final class FakeRunningAppController: LauncherRunningAppControlling {
    var apps: [LauncherRunningApp]
    private(set) var recordedCalls: [String] = []

    init(apps: [LauncherRunningApp]) {
        self.apps = apps
    }

    func runningApps() -> [LauncherRunningApp] { apps }

    func quitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        recordedCalls.append("quit:\(bundleID ?? bundleURL?.path ?? "")")
        return true
    }

    func hideApp(bundleID: String?, bundleURL: URL?) -> Bool {
        recordedCalls.append("hide:\(bundleID ?? bundleURL?.path ?? "")")
        return true
    }

    func forceQuitApp(bundleID: String?, bundleURL: URL?) -> Bool {
        recordedCalls.append("forceQuit:\(bundleID ?? bundleURL?.path ?? "")")
        return true
    }
}
