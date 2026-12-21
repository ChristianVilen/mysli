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

    func testAppIndexDeduplicatesByCanonicalURLAndBundleIDPreferringApplications() throws {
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
        let safari = try XCTUnwrap(items.first { $0.id == "com.apple.Safari" })
        XCTAssertEqual(safari.primaryAction, .openApp(url: canonicalSafari, bundleID: "com.apple.Safari"))
        XCTAssertEqual(safari.iconPath, canonicalSafari.path)

        let cleanshot = try XCTUnwrap(items.first { $0.title == "CleanShot X" })
        XCTAssertEqual(cleanshot.id, setappApp.path)
        XCTAssertEqual(cleanshot.subtitle, "Setapp")
    }

    func testAppIndexIncludesCryptexScopesDeduplicatesCryptexSafariAndStripsDataVolumePrefix() throws {
        let scopes = SpotlightAppDiscoverer.defaultSearchScopes().map(\.path)
        XCTAssertTrue(scopes.contains("/System/Cryptexes/App/System/Applications"))
        XCTAssertTrue(scopes.contains("/System/Volumes/Preboot/Cryptexes/App/System/Applications"))

        let cryptexSafari = URL(fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app")
        let userCopySafari = URL(fileURLWithPath: "/Users/test/Applications/Safari.app")
        let dataVolumeApp = URL(fileURLWithPath: "/System/Volumes/Data/Applications/Ghostty.app")

        let records = [
            LauncherAppRecord(url: userCopySafari, bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: cryptexSafari, bundleID: "com.apple.Safari", displayName: "Safari"),
            LauncherAppRecord(url: dataVolumeApp, bundleID: nil, displayName: "Ghostty"),
        ]

        let items = LauncherAppIndex.buildItems(
            from: records,
            excludedBundleIDs: [],
            canonicalURL: LauncherAppIndex.defaultCanonicalURL
        )

        let safari = try XCTUnwrap(items.first { $0.id == "com.apple.Safari" })
        XCTAssertEqual(safari.primaryAction, .openApp(url: cryptexSafari, bundleID: "com.apple.Safari"))
        XCTAssertEqual(safari.subtitle, "Application")

        let ghostty = try XCTUnwrap(items.first { $0.title == "Ghostty" })
        let expectedCleanURL = URL(fileURLWithPath: "/Applications/Ghostty.app")
        XCTAssertEqual(ghostty.id, "/Applications/Ghostty.app")
        XCTAssertEqual(ghostty.iconPath, "/Applications/Ghostty.app")
        XCTAssertEqual(ghostty.primaryAction, .openApp(url: expectedCleanURL, bundleID: nil))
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
    func testAppIndexFallsBackOnStartFailureAndMergesDirectoryScanWithLiveUpdates() throws {
        let directoryOnlyApp = LauncherAppRecord(
            url: URL(fileURLWithPath: "/Applications/Xcode.app"),
            bundleID: "com.apple.dt.Xcode",
            displayName: "Xcode"
        )
        let directoryGhostty = LauncherAppRecord(
            url: URL(fileURLWithPath: "/Applications/Ghostty.app"),
            bundleID: "com.mitchellh.ghostty",
            displayName: "Ghostty"
        )
        let liveGhostty = LauncherAppRecord(
            url: URL(fileURLWithPath: "/Applications/Ghostty.app"),
            bundleID: "com.mitchellh.ghostty",
            displayName: "Ghostty",
            alternateNames: ["Terminal Emulator"]
        )

        // Case 1: start() returns false -> immediate directory scan
        let failingDiscoverer = FakeAppDiscoverer(startResult: false, fallbackRecords: [directoryOnlyApp])
        let failingIndex = LauncherAppIndex(
            discoverer: failingDiscoverer,
            excludedBundleIDs: [],
            canonicalURL: { $0 },
            runWork: LauncherAppIndex.runSynchronously
        )
        failingIndex.start()
        failingIndex.start() // idempotent
        XCTAssertTrue(failingIndex.isStarted)
        XCTAssertEqual(failingDiscoverer.startCount, 1)
        XCTAssertEqual(failingDiscoverer.fallbackScanCount, 1)
        XCTAssertEqual(failingIndex.items.map(\.title), ["Xcode"])

        // Case 2: start() succeeds, Spotlight delivers empty -> directory scan; non-empty Spotlight
        // update still merges apps missing from Spotlight while preferring Spotlight's richer metadata.
        let liveDiscoverer = FakeAppDiscoverer(startResult: true, fallbackRecords: [directoryOnlyApp, directoryGhostty])
        let liveIndex = LauncherAppIndex(
            discoverer: liveDiscoverer,
            excludedBundleIDs: [],
            canonicalURL: { $0 },
            runWork: LauncherAppIndex.runSynchronously
        )
        var changeCounts: [Int] = []
        liveIndex.onChange = { changeCounts.append($0.count) }
        liveIndex.start()
        XCTAssertEqual(liveDiscoverer.fallbackScanCount, 0)

        liveDiscoverer.emit([])
        XCTAssertEqual(liveDiscoverer.fallbackScanCount, 1)
        XCTAssertEqual(liveIndex.items.map(\.title), ["Ghostty", "Xcode"])

        liveDiscoverer.emit([liveGhostty])
        XCTAssertEqual(liveDiscoverer.fallbackScanCount, 2)
        XCTAssertEqual(liveIndex.items.map(\.title), ["Ghostty", "Xcode"])
        let ghostty = try XCTUnwrap(liveIndex.items.first { $0.title == "Ghostty" })
        XCTAssertTrue(ghostty.searchAliases.contains("Terminal Emulator"))
        XCTAssertEqual(changeCounts, [2, 2])

        liveIndex.stop()
        liveIndex.stop() // idempotent
        XCTAssertFalse(liveIndex.isStarted)
        XCTAssertEqual(liveDiscoverer.stopCount, 1)
    }

    @MainActor
    func testAppIndexRunsBuildOffMainAndCancelsOnStop() async {
        let app = LauncherAppRecord(
            url: URL(fileURLWithPath: "/Applications/Ghostty.app"),
            bundleID: "com.mitchellh.ghostty",
            displayName: "Ghostty"
        )
        let discoverer = FakeAppDiscoverer(startResult: true, fallbackRecords: [app])
        let index = LauncherAppIndex(discoverer: discoverer, excludedBundleIDs: [], canonicalURL: { $0 })
        index.start()
        discoverer.emit([app])
        await index.waitForPendingWork()
        XCTAssertEqual(index.items.map(\.title), ["Ghostty"])

        // Emitting and immediately stopping cancels in-flight build without applying stale results.
        let stale = LauncherAppRecord(
            url: URL(fileURLWithPath: "/Applications/Stale.app"),
            bundleID: "com.example.stale",
            displayName: "Stale"
        )
        discoverer.emit([stale])
        index.stop()
        await index.waitForPendingWork()
        XCTAssertEqual(index.items.map(\.title), ["Ghostty"])
    }

    func testFallbackDirectoryScannerFindsAppsNestedSubfoldersAndXcodeTools() throws {
        let root = try makeTemporaryDirectory()
        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        let safariDir = appsDir.appendingPathComponent("Safari.app", isDirectory: true)
        let ciscoAppDir = appsDir
            .appendingPathComponent("Cisco/Cisco AnyConnect Secure Mobility Client.app", isDirectory: true)
        let localizedAppDir = appsDir
            .appendingPathComponent("Chrome Apps.localized/WebApp.app", isDirectory: true)
        let nestedTooDeepDir = appsDir
            .appendingPathComponent("One/Two/Three/TooDeep.app", isDirectory: true)
        let ignoredBundleDir = appsDir
            .appendingPathComponent("Utilities/Driver Installer.bundle/Inner.app", isDirectory: true)
        let xcodeSimulatorDir = appsDir
            .appendingPathComponent("Xcode.app/Contents/Developer/Applications/Simulator.app", isDirectory: true)
        let ignoredHelperDir = appsDir
            .appendingPathComponent("Slack.app/Contents/Frameworks/Slack Helper.app", isDirectory: true)
        let fm = FileManager.default
        for dir in [safariDir, ciscoAppDir, localizedAppDir, nestedTooDeepDir, ignoredBundleDir, xcodeSimulatorDir, ignoredHelperDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let scanned = LauncherAppDirectoryScanner.scan(directories: [appsDir], fileManager: fm)
        let items = LauncherAppIndex.buildItems(from: scanned, excludedBundleIDs: [], canonicalURL: { $0 })

        XCTAssertEqual(items.map(\.title), [
            "Cisco AnyConnect Secure Mobility Client",
            "Safari",
            "Simulator",
            "Slack",
            "WebApp",
            "Xcode"
        ])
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
        XCTAssertEqual(actions, [.openHome, .openSettings, .openPermissions, .openLogs])
    }

    func testMeetingActionsSwapCleanlyAcrossIdleStartingRecordingAndPausedStates() {
        let idle = actionIDs(for: LauncherMysliState(enabledTools: [.meetings], meetingState: .idle))
        XCTAssertEqual(idle, [.startMeetingRecording, .openMeetings, .openHome, .openSettings, .openPermissions, .openLogs])

        XCTAssertEqual(MeetingRecordingState(phase: .starting), .starting)
        let starting = actionIDs(for: LauncherMysliState(enabledTools: [.meetings], meetingState: .starting))
        XCTAssertEqual(starting, [.openMeetings, .openHome, .openSettings, .openPermissions, .openLogs])

        let recording = actionIDs(for: LauncherMysliState(enabledTools: [.meetings], meetingState: .recording))
        XCTAssertEqual(recording, [
            .pauseMeetingRecording,
            .stopMeetingRecording,
            .writeMeetingNotes,
            .hideMeetingControls,
            .openMeetings,
            .openHome,
            .openSettings,
            .openPermissions,
            .openLogs,
        ])

        let recordingHidden = actionIDs(for: LauncherMysliState(
            enabledTools: [.meetings],
            meetingState: .recording,
            meetingControlsHidden: true
        ))
        XCTAssertEqual(recordingHidden, [
            .pauseMeetingRecording,
            .stopMeetingRecording,
            .writeMeetingNotes,
            .showMeetingControls,
            .openMeetings,
            .openHome,
            .openSettings,
            .openPermissions,
            .openLogs,
        ])

        let paused = actionIDs(for: LauncherMysliState(enabledTools: [.meetings], meetingState: .paused))
        XCTAssertEqual(paused, [
            .resumeMeetingRecording,
            .stopMeetingRecording,
            .writeMeetingNotes,
            .hideMeetingControls,
            .openMeetings,
            .openHome,
            .openSettings,
            .openPermissions,
            .openLogs,
        ])

        let pausedHidden = actionIDs(for: LauncherMysliState(
            enabledTools: [.meetings],
            meetingState: .paused,
            meetingControlsHidden: true
        ))
        XCTAssertEqual(pausedHidden, [
            .resumeMeetingRecording,
            .stopMeetingRecording,
            .writeMeetingNotes,
            .showMeetingControls,
            .openMeetings,
            .openHome,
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
            "Open Mysli RC",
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
            LauncherRunningApp(bundleID: "com.apple.Safari", bundleURL: safariURL),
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

    func testWorkspaceRunningAppControllerExcludesCurrentProcessPID() {
        let currentApp = NSRunningApplication.current
        let selfExcluded = WorkspaceRunningAppController(
            runningApplications: { [currentApp] },
            canonicalURL: { $0 },
            currentPID: currentApp.processIdentifier
        )
        XCTAssertTrue(selfExcluded.runningApps().isEmpty)
        XCTAssertFalse(selfExcluded.hideApp(bundleID: currentApp.bundleIdentifier, bundleURL: currentApp.bundleURL))
        XCTAssertFalse(selfExcluded.quitApp(bundleID: currentApp.bundleIdentifier, bundleURL: currentApp.bundleURL))
        XCTAssertFalse(selfExcluded.forceQuitApp(bundleID: currentApp.bundleIdentifier, bundleURL: currentApp.bundleURL))

        let otherPID = WorkspaceRunningAppController(
            runningApplications: { [currentApp] },
            canonicalURL: { $0 },
            currentPID: currentApp.processIdentifier + 1
        )
        XCTAssertEqual(otherPID.runningApps().count, 1)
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
            recording: { second },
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
        XCTAssertTrue(items[0].subtitle.hasPrefix("Recording · Today"))
        for item in items {
            XCTAssertFalse(item.searchAliases.contains { $0.caseInsensitiveCompare("meeting") == .orderedSame })
        }
    }

    func testGenericMeetQueryMatchesMeetingActionsWithoutExposingTitledMeetings() throws {
        let root = try makeTemporaryDirectory()
        let first = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 9, 0))
        try first.saveDisplayTitle("Q4 Compensation Review")
        try first.write("# Summary", to: .summary)

        let second = try MeetingFolder.create(in: root, startingAt: localDate(2026, 12, 8, 10, 30))
        try second.saveDisplayTitle("Confidential Board Sync")
        try second.write("# Summary", to: .summary)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let source = LauncherMeetingSource(
            now: { localDate(2026, 12, 8, 15, 0) },
            calendar: calendar,
            locale: Locale(identifier: "en_GB")
        )
        let meetingEntries = source.items(in: root).map(LauncherRanker.IndexedEntry.init)
        let mysliEntries = LauncherMysliActions.items(
            for: LauncherMysliState(enabledTools: [.meetings], meetingState: .idle),
            appName: "Mysli"
        ).map(LauncherRanker.IndexedEntry.init)

        for query in ["meet", "meeting"] {
            let rows = LauncherRanker.searchRows(
                for: query,
                apps: [],
                mysli: mysliEntries,
                systemSettings: [],
                meetings: meetingEntries,
                appName: "Mysli",
                frecencyBoost: { _, _ in 0 }
            )
            let matchedItems = rows.compactMap { $0.matchedItem?.item }
            XCTAssertFalse(matchedItems.contains { $0.category == .meeting })
            XCTAssertTrue(matchedItems.contains { $0.primaryAction == .runMysliAction(.startMeetingRecording) })
            XCTAssertTrue(matchedItems.contains { $0.primaryAction == .runMysliAction(.openMeetings) })
        }

        // Specific title words still match the target meeting directly.
        let specificRows = LauncherRanker.searchRows(
            for: "compensation",
            apps: [],
            mysli: mysliEntries,
            systemSettings: [],
            meetings: meetingEntries,
            appName: "Mysli",
            frecencyBoost: { _, _ in 0 }
        )
        XCTAssertEqual(specificRows.compactMap { $0.matchedItem?.item.title }, ["Q4 Compensation Review"])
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
