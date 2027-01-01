import XCTest
@testable import Mysli

@MainActor
final class SettingsWindowControllerTests: XCTestCase {
    // TEST_RUNNER_MYSLI_SETTINGS_SEARCH_SNAPSHOTS=<folder> xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/SettingsWindowControllerTests/testWritesSearchPictures
    func testWritesSearchPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_SETTINGS_SEARCH_SNAPSHOTS"] else {
            throw XCTSkip("Set MYSLI_SETTINGS_SEARCH_SNAPSHOTS to write native renders.")
        }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let window = try XCTUnwrap(sut.window)
        window.orderFront(nil)
        for (name, query, opensResult) in [("pages", "", false), ("setting", "teams speak", true),
                                          ("alias", "sleep", false), ("empty", "no-such-setting-xyz", false),
                                          ("guide", "combining screenshots", true)] {
            for size in [NSSize(width: 760, height: 700), NSSize(width: 640, height: 420)] {
                for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    window.setContentSize(size)
                    window.appearance = NSAppearance(named: appearance)
                    sut.show()
                    sut.sidebar.searchField.stringValue = query
                    fire(sut.sidebar.searchField)
                    if opensResult { fire(sut.sidebar.tableView) }
                    sut.applyDisplayOptions(.init(reduceTransparency: true, increaseContrast: false))
                    let view = try XCTUnwrap(window.contentView)
                    view.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appendingPathComponent("search-\(name)-\(Int(size.width))-\(theme).png"))
                }
            }
        }
    }

    // TEST_RUNNER_MYSLI_AI_SETTINGS_SNAPSHOTS=<folder> xcodebuild -project Mysli.xcodeproj -scheme Mysli test -only-testing:MysliTests/SettingsWindowControllerTests/testWritesAISettingsPictures
    func testWritesAISettingsPictures() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_AI_SETTINGS_SNAPSHOTS"] else {
            throw XCTSkip("Set MYSLI_AI_SETTINGS_SNAPSHOTS to write native renders.")
        }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let keys = APIKeys(store: InMemoryAPIKeyStore([.anthropic: "sk-ant-demo", .google: "AIza-gem-demo"]), check: { _, _ in })
        await keys.load()
        let ollama = FakeOllamaTransport(tags: #"{"models":[{"name":"llama3.1:8b"},{"name":"qwen3:4b"}]}"#)
        let ollamaModels = OllamaModels(transport: ollama, port: { [settings] in settings!.ollamaPort })
        let controller = SettingsWindowController(
            settings: settings, apiKeys: keys, ollamaModels: ollamaModels,
            microphones: microphones, meetingLanguages: FixedMeetingLanguages.sample,
            onDeviceAvailable: { true },
            chooseFolder: { _, _, completion in completion(nil) },
            chooseContext: { _, _, completion in completion(nil) },
            present: { _ in },
            activation: .fake()
        )
        let window = try XCTUnwrap(controller.window)
        window.orderFront(nil)
        let cases: [(String, SummaryTool, DictationPolishTool?, Bool)] = [
            ("claude-api-unified", .claudeAPI, .claudeAPI, false),
            ("claude-api-other-keys-expanded", .claudeAPI, .claudeAPI, true),
            ("claude-code-unified", .claude, .claudeCode, false),
            ("antigravity-local-dictation", .antigravity, .localOnly, false),
            ("automatic-default", .automatic, nil, false),
            ("compatible", .compatible, .localOnly, false),
            ("ollama-model-chosen", .ollama, .localOnly, false),
            ("ollama-long-model-name", .ollama, .localOnly, false),
            ("ollama-not-running", .ollama, .localOnly, false),
            ("ollama-invalid-port", .ollama, .localOnly, false)
        ]
        for (name, summary, polish, expandOther) in cases {
            settings.summaryTool = summary
            settings.dictationPolishTool = polish
            settings.ollamaModel = name == "ollama-long-model-name" ? Self.longModelName : "llama3.1:8b"
            controller.show(.ai)
            if name == "ollama-not-running" { ollama.fail("/api/version", with: URLError(.cannotConnectToHost)) }
            if summary == .ollama { await ollamaModels.refresh().value }
            if name == "ollama-invalid-port" {
                controller.aiPage.ollamaSection.port.stringValue = "114340"
                fire(controller.aiPage.ollamaSection.port)
            }
            if controller.aiPage.otherSavedKeysDisclosure.isAccessibilityExpanded() != expandOther,
               !controller.aiPage.otherSavedKeysSection.isHidden {
                controller.aiPage.otherSavedKeysDisclosure.performClick(nil)
            }
            for size in [NSSize(width: 760, height: 700), NSSize(width: 640, height: 420)] {
                window.setContentSize(size)
                for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    window.appearance = NSAppearance(named: appearance)
                    controller.applyDisplayOptions(.init(reduceTransparency: true, increaseContrast: false))
                    let view = try XCTUnwrap(window.contentView)
                    view.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appendingPathComponent("ai-\(name)-\(Int(size.width))-\(theme).png"))
                }
            }
        }
    }

    // Set TEST_RUNNER_MYSLI_DICTATION_SNAPSHOTS for synthetic native Settings renders.
    func testWritesDictationSettingsPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_DICTATION_SNAPSHOTS"] else {
            throw XCTSkip("Set MYSLI_DICTATION_SNAPSHOTS to write native renders.")
        }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let window = try XCTUnwrap(sut.window)
        window.orderFront(nil)
        for page in [SettingsPage.general, .dictation] {
            sut.show(page)
            for size in [NSSize(width: 760, height: 700), NSSize(width: 640, height: 420)] {
                window.setContentSize(size)
                for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    window.appearance = NSAppearance(named: appearance)
                    sut.applyDisplayOptions(.init(reduceTransparency: true, increaseContrast: false))
                    let view = try XCTUnwrap(window.contentView)
                    view.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    let prefix = page == .general ? "settings-general" : "settings"
                    try data.write(to: folder.appendingPathComponent("\(prefix)-\(Int(size.width))-\(theme).png"))
                }
            }
        }
    }

    // Set TEST_RUNNER_MYSLI_SETTINGS_SNAPSHOTS for the General and Keep Awake pages, and the meeting audio on the Meetings page.
    func testWritesSettingsPictures() async throws {
        let folder = try pictureFolder("MYSLI_SETTINGS_SNAPSHOTS",
                                       skipMessage: "Set MYSLI_SETTINGS_SNAPSHOTS to write native renders.")
        settings.keepAwakeEnabled = true
        let window = try XCTUnwrap(sut.window)
        window.orderFront(nil)
        let meetings = (0..<41).map {
            MeetingAudioUsage.Meeting(folder: MeetingFolder(url: settings.meetingsFolder.appendingPathComponent("\($0)")), bytes: 290_000_000)
        }
        let usage = MeetingAudioUsage(root: settings.meetingsFolder, totalBytes: 12_400_000_000, cleanable: meetings)
        audioUsage = usage
        let question = MeetingAudioAlert.make(for: usage)
        question.layout()
        try writePictures(of: try XCTUnwrap(question.window.contentView), named: "meetings-audio-question", in: folder)
        for (name, page) in [("general", SettingsPage.general), ("keep-awake", .keepAwake),
                             ("meetings", .meetings), ("meetings-audio-left", .meetings)] {
            sut.show(page)
            if name == "meetings-audio-left" {
                sut.meetingAudioRow.button.performClick(nil)
                await waitUntil { !sut.meetingAudioRow.note.isHidden && sut.meetingAudioRow.button.isEnabled }
            }
            for size in [NSSize(width: 760, height: 700), NSSize(width: 640, height: 420)] {
                window.setContentSize(size)
                for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    window.appearance = NSAppearance(named: appearance)
                    sut.applyDisplayOptions(.init(reduceTransparency: true, increaseContrast: false))
                    let view = try XCTUnwrap(window.contentView)
                    view.layoutSubtreeIfNeeded()
                    if page == .meetings {
                        sut.meetingAudioRow.scrollToVisible(sut.meetingAudioRow.bounds.insetBy(dx: 0, dy: -60))
                    }
                    window.displayIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appendingPathComponent("\(name)-\(Int(size.width))-\(theme).png"))
                }
            }
        }
        let readyUpdater = FakeAppUpdater(
            version: "1.2.0",
            isAvailable: true,
            installsAutomatically: true,
            readyUpdate: .ready(version: "1.3.0")
        )
        let readySettings = SettingsWindowController(
            settings: settings,
            apiKeys: apiKeys,
            ollamaModels: ollamaModels,
            microphones: microphones,
            meetingLanguages: FixedMeetingLanguages.sample,
            updates: readyUpdater,
            present: { _ in },
            activation: .fake()
        )
        defer { readySettings.close() }
        let readyWindow = try XCTUnwrap(readySettings.window)
        readyWindow.orderFront(nil)
        readySettings.show(.general)
        for size in [NSSize(width: 760, height: 700), NSSize(width: 640, height: 420)] {
            readyWindow.setContentSize(size)
            for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                readyWindow.appearance = NSAppearance(named: appearance)
                readySettings.applyDisplayOptions(.init(reduceTransparency: true, increaseContrast: false))
                let view = try XCTUnwrap(readyWindow.contentView)
                view.layoutSubtreeIfNeeded()
                readyWindow.displayIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: folder.appendingPathComponent("general-update-ready-\(Int(size.width))-\(theme).png"))
            }
        }
    }

    // Set TEST_RUNNER_MYSLI_PERMISSIONS_SNAPSHOTS for the Permissions page and the Teams row that needs a permission.
    func testWritesPermissionsPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["MYSLI_PERMISSIONS_SNAPSHOTS"] else {
            throw XCTSkip("Set MYSLI_PERMISSIONS_SNAPSHOTS to write native renders.")
        }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        settings.teamsSpeakerNamesEnabled = true
        let window = try XCTUnwrap(sut.window)
        window.orderFront(nil)
        for (name, page, trust) in [("off", SettingsPage.permissions, AccessibilityTrust.off),
                                    ("some-apps", .permissions, .someApps), ("whole-mac", .permissions, .wholeMac),
                                    ("teams-row", .meetings, .someApps)] {
            sut.show(page)
            sut.renderPermissions(.init(accessibilityTrust: trust, screenRecording: true, microphone: .granted,
                                        calendar: .notDetermined, notifications: .denied, inputMonitoring: false,
                                        filesAndFolders: .notDetermined))
            for size in [NSSize(width: 760, height: 700), NSSize(width: 640, height: 420)] {
                window.setContentSize(size)
                for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    window.appearance = NSAppearance(named: appearance)
                    sut.applyDisplayOptions(.init(reduceTransparency: true, increaseContrast: false))
                    let view = try XCTUnwrap(window.contentView)
                    view.layoutSubtreeIfNeeded()
                    if page == .meetings { sut.allowTeamsNames.scrollToVisible(sut.allowTeamsNames.bounds.insetBy(dx: 0, dy: -60)) }
                    window.displayIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appendingPathComponent("permissions-\(name)-\(Int(size.width))-\(theme).png"))
                }
            }
        }
    }

    private var defaults: UserDefaults!
    private var settings: Settings!
    private var apiKeys: APIKeys!
    private var login: FakeLoginItem!
    private var sut: SettingsWindowController!
    private var picked: URL?
    private var policies: [NSApplication.ActivationPolicy] = []
    private var activations = 0
    private var tools: ToolController!
    private var toolEffects: [Bool] = []
    private var microphones: TestMicrophones!
    private var audioUsage: MeetingAudioUsage?
    private static let longModelName = "hf.co/bartowski/a-long-model-name-with-many-words-Instruct-GGUF:Q4_K_M"
    private var ollama: FakeOllamaTransport!
    private var ollamaModels: OllamaModels!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "SettingsWindowControllerTests")!
        defaults.removePersistentDomain(forName: "SettingsWindowControllerTests")
        login = FakeLoginItem()
        settings = Settings(defaults: defaults, loginItem: login)
        settings.meetingsFolder = URL(fileURLWithPath: "/Users/example/Meetings")
        policies = []
        activations = 0
        microphones = TestMicrophones()
        apiKeys = APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in })
        let meetingAudio = MeetingAudioServices(
            count: { [weak self] deliver in
                deliver(self?.audioUsage)
                return nil
            },
            cleanUp: { _ in MeetingAudioCleanupResult(moved: 38, skipped: 2, failed: 1) },
            ask: { _, _, answered in
                answered(true)
                return {}
            })
        ollama = FakeOllamaTransport(tags: #"{"models":[{"name":"llama3.1:8b"},{"name":"\#(Self.longModelName)"}]}"#)
        ollamaModels = OllamaModels(transport: ollama, port: { [settings] in settings!.ollamaPort })
        sut = SettingsWindowController(settings: settings, apiKeys: apiKeys, ollamaModels: ollamaModels,
                                       microphones: microphones, meetingLanguages: FixedMeetingLanguages.sample,
                                       meetingAudio: meetingAudio,
            chooseFolder: { [unowned self] _, _, completion in completion(picked) },
            chooseContext: { [unowned self] _, _, completion in completion(picked) },
            present: { _ in },
            activation: .fake(setPolicy: { [unowned self] in policies.append($0) },
                              activateApp: { [unowned self] in activations += 1 }))
        toolEffects = []
        tools = ToolController(settings: settings, applyEffect: { [unowned self] _, enabled in toolEffects.append(enabled) },
                               setCalendarReminders: { _ in })
        tools.onChange = { [unowned self] in sut.refresh() }
        sut.onToolChanged = { [unowned self] in tools.setEnabled($0, enabled: $1) }
    }

    override func tearDown() {
        sut.close()
        sut = nil
        tools = nil
        defaults.removePersistentDomain(forName: "SettingsWindowControllerTests")
        super.tearDown()
    }

    func testEveryPageUsesOneMysliWindowWithoutChangingPreferences() throws {
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        let window = sut.window
        sut.show()
        XCTAssertEqual(sut.sidebar.row(of: .general), 0)
        XCTAssertFalse(sut.sidebar.isDrawerExpanded, "inactive utilities start collapsed in the drawer")
        XCTAssertNil(sut.sidebar.row(of: .screenshots))
        sut.sidebar.setDrawerExpanded(true)
        for page in SettingsPage.allCases {
            sut.sidebar.tableView.selectRowIndexes(IndexSet(integer: try XCTUnwrap(sut.sidebar.row(of: page))), byExtendingSelection: false)
            XCTAssertEqual(sut.selectedPage, page)
            XCTAssertTrue(sut.window === window)
        }
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)
    }

    func testSidebarDrawerHidesDisabledToolsAndAutoExpandsWhenSelectedOrSearched() throws {
        sut.show()
        XCTAssertFalse(sut.sidebar.isDrawerExpanded)
        XCTAssertNotNil(sut.sidebar.row(of: .meetings))
        XCTAssertNotNil(sut.sidebar.row(of: .knowledgeBases))
        XCTAssertNotNil(sut.sidebar.row(of: .dictation))
        XCTAssertNil(sut.sidebar.row(of: .clipboard))
        let toggleRow = try XCTUnwrap(sut.sidebar.drawerToggleRow)
        XCTAssertFalse(sut.sidebar.tableView(sut.sidebar.tableView, shouldSelectRow: toggleRow))
        XCTAssertTrue(sut.sidebar.isDrawerExpanded)
        XCTAssertNotNil(sut.sidebar.row(of: .clipboard))

        // Collapsing hides disabled tools again; selecting one via show() or Search auto-expands.
        sut.sidebar.setDrawerExpanded(false)
        XCTAssertNil(sut.sidebar.row(of: .clipboard))
        sut.show(.clipboard)
        XCTAssertTrue(sut.sidebar.isDrawerExpanded)
        XCTAssertEqual(sut.selectedPage, .clipboard)

        // Enabling Clipboard promotes it out of the drawer; collapsing keeps it visible in Utilities.
        sut.clipboardHistory.performClick(nil)
        XCTAssertTrue(settings.clipboardHistoryEnabled)
        sut.sidebar.setDrawerExpanded(false)
        XCTAssertNotNil(sut.sidebar.row(of: .clipboard))
        XCTAssertNil(sut.sidebar.row(of: .screenshots))
    }

    func testSwitchesSavePreferencesAndApplyTypedEffects() {
        var effects: [Bool] = []
        var calendar: [Bool] = []
        sut.onKeepScreenOnChanged = { effects.append($0) }
        sut.onCalendarRemindersChanged = { calendar.append($0) }
        sut.show()
        for control in [sut.launchAtLogin, sut.screenshotShortcuts, sut.windowTiling, sut.clipboardHistory,
                        sut.keepScreenOn, sut.calendarReminders, sut.teamsSpeakerNames] {
            control.performClick(nil)
        }
        XCTAssertTrue(settings.launchAtLogin)
        XCTAssertTrue(settings.screenshotShortcutsEnabled)
        XCTAssertTrue(settings.windowTilingEnabled)
        XCTAssertTrue(settings.clipboardHistoryEnabled)
        XCTAssertFalse(settings.keepDisplayAwake)
        XCTAssertTrue(settings.teamsSpeakerNamesEnabled)
        XCTAssertEqual(toolEffects, [true, true, true])
        XCTAssertEqual(effects, [false])
        XCTAssertEqual(calendar, [true])
        XCTAssertNil(defaults.object(forKey: "calendarRecordingRemindersEnabled"),
                     "only CalendarReminderController.setEnabled saves the calendar choice")
    }

    func testToolSwitchesSaveAndReportChoicesAndMeetingsControlsReminders() {
        sut.show()
        sut.keepAwakeEnabled.performClick(nil)
        sut.meetingsEnabled.performClick(nil)
        XCTAssertTrue(settings.keepAwakeEnabled)
        XCTAssertFalse(settings.meetingsEnabled)
        XCTAssertEqual(toolEffects, [true, false])
        XCTAssertFalse(sut.calendarReminders.isEnabled)
        sut.meetingsEnabled.performClick(nil)
        XCTAssertTrue(sut.calendarReminders.isEnabled)
    }

    func testCalendarStatusSaysWhatTheUserMustDoAndShowsTheSavedChoice() {
        sut.show()
        let shown: [(CalendarReminderController.Status, Bool)] = [
            (.off, false), (.ready, false), (.requestingAccess, true),
            (.calendarAccessRequired, true), (.notificationsRequired, true), (.readFailed, true),
            (.notificationFailed, true)
        ]
        var texts: Set<String> = []
        for (status, isShown) in shown {
            sut.showCalendarStatus(status)
            XCTAssertEqual(sut.calendarStatus.isHidden, !isShown, "\(status)")
            XCTAssertEqual(sut.calendarStatus.stringValue.isEmpty, !isShown, "\(status)")
            if isShown { texts.insert(sut.calendarStatus.stringValue) }
        }
        XCTAssertEqual(texts.count, 5, "each status that needs the user says its own thing")
        XCTAssertEqual(sut.calendarReminders.state, .off)
        settings.calendarRecordingRemindersEnabled = true
        sut.showCalendarStatus(.ready)
        XCTAssertEqual(sut.calendarReminders.state, .on)
    }

    func testReminderRulesSaveUnderTheirDefaultsKeysAndAskForARefresh() {
        var refreshes = 0
        sut.onCalendarReminderRulesChanged = { refreshes += 1 }
        settings.calendarRecordingRemindersEnabled = true
        sut.show()
        XCTAssertEqual(sut.calendarReminderTime.selectedItem?.representedObject as? Int, 0)
        XCTAssertEqual(sut.calendarReminderEvents.selectedItem?.representedObject as? Bool, false)
        let fiveMinutes = sut.calendarReminderTime.itemArray.firstIndex { $0.representedObject as? Int == 5 } ?? -1
        sut.calendarReminderTime.selectItem(at: fiveMinutes)
        sut.calendarReminderTime.sendAction(sut.calendarReminderTime.action, to: sut.calendarReminderTime.target)
        sut.calendarReminderEvents.selectItem(at: 1)
        sut.calendarReminderEvents.sendAction(sut.calendarReminderEvents.action, to: sut.calendarReminderEvents.target)
        XCTAssertEqual(defaults.integer(forKey: "calendarReminderLeadMinutes"), 5)
        XCTAssertTrue(defaults.bool(forKey: "calendarRemindersNeedVideoLink"))
        XCTAssertEqual(refreshes, 2)
        settings.calendarRecordingRemindersEnabled = false
        sut.refresh()
        XCTAssertFalse(sut.calendarReminderTime.isEnabled)
        XCTAssertFalse(sut.calendarReminderEvents.isEnabled)
    }

    func testChooseCancelClearAndFolderCallback() {
        var folders: [URL] = []
        var autoHideChanges = 0
        sut.onMeetingsFolderChanged = { folders.append($0) }
        sut.onAutoHidePillWhenSharingChanged = { autoHideChanges += 1 }
        sut.show()
        XCTAssertEqual(sut.autoHidePillWhenSharing.state, .on)
        XCTAssertFalse(sut.createBackground.isHidden)
        XCTAssertTrue(sut.updateBackground.isHidden)
        XCTAssertTrue(sut.editBackground.isHidden)

        sut.autoHidePillWhenSharing.performClick(nil)
        XCTAssertFalse(settings.autoHidePillWhenSharing)
        XCTAssertEqual(autoHideChanges, 1)

        picked = URL(fileURLWithPath: "/Users/example/Notes")
        sut.chooseMeetingsFolder.performClick(nil)
        XCTAssertEqual(settings.meetingsFolder.path, "/Users/example/Notes")
        XCTAssertEqual(folders.map(\.path), ["/Users/example/Notes"])
        picked = URL(fileURLWithPath: "/Users/example/background.md")
        sut.chooseBackground.performClick(nil)
        XCTAssertEqual(settings.meetingContextFile?.path, "/Users/example/background.md")
        XCTAssertTrue(sut.createBackground.isHidden)
        XCTAssertFalse(sut.updateBackground.isHidden)
        XCTAssertFalse(sut.editBackground.isHidden)
        picked = nil
        sut.chooseBackground.performClick(nil)
        sut.chooseMeetingsFolder.performClick(nil)
        XCTAssertEqual(settings.meetingContextFile?.path, "/Users/example/background.md")
        XCTAssertEqual(folders.count, 1)
        sut.clearBackground.performClick(nil)
        XCTAssertNil(defaults.object(forKey: "meetingContextFile"))
        XCTAssertFalse(sut.createBackground.isHidden)
        XCTAssertTrue(sut.updateBackground.isHidden)
        XCTAssertTrue(sut.editBackground.isHidden)
    }

    func testReopeningRefreshesWithoutWritingAndKeepsCustomDuration() {
        defaults.set(7.5, forKey: "thumbnailDuration")
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        let window = sut.window
        sut.show()
        sut.close()
        settings.windowTilingEnabled = false
        settings.teamsSpeakerNamesEnabled = true
        sut.show()
        XCTAssertTrue(sut.window === window)
        XCTAssertEqual(sut.windowTiling.state, .off)
        XCTAssertEqual(sut.teamsSpeakerNames.state, .on)
        XCTAssertEqual(settings.thumbnailDuration, 7.5)
        XCTAssertEqual(sut.thumbnailDuration.selectedItem?.representedObject as? Double, 7.5)
        fire(sut.thumbnailDuration)
        XCTAssertEqual(settings.thumbnailDuration, 7.5)
        defaults.removeObject(forKey: "windowTilingEnabled")
        defaults.removeObject(forKey: "teamsSpeakerNamesEnabled")
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)
        XCTAssertEqual(login.setCalls, [])
    }

    func testMicrophoneRowReadsDevicesOnItsPageSavesTheChoiceAndShowsAnUnpluggedOneWithoutWriting() throws {
        let usb = MicrophoneDevice(uid: "usb", name: "USB Mic")
        settings.microphone = usb
        let saved = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        sut.show(.dictation)
        XCTAssertEqual(microphones.reads, 0, "the list is read when the General page is shown")
        sut.sidebar.searchField.stringValue = "headset"
        fire(sut.sidebar.searchField)
        fire(sut.sidebar.tableView)
        XCTAssertEqual(sut.selectedPage, .general)
        XCTAssertTrue(sut.window?.firstResponder === sut.microphone)
        XCTAssertEqual(microphones.reads, 1)
        let unplugged = try XCTUnwrap(sut.microphone.selectedItem)
        XCTAssertEqual(MicrophoneOption(menuItem: unplugged)?.device, usb)
        XCTAssertFalse(unplugged.isEnabled)
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, saved)

        func index(of device: MicrophoneDevice) -> Int? {
            sut.microphone.itemArray.firstIndex { MicrophoneOption(menuItem: $0)?.device == device }
        }
        sut.microphone.selectItem(at: try XCTUnwrap(index(of: TestMicrophones.desk)))
        fire(sut.microphone)
        XCTAssertEqual(settings.microphone, TestMicrophones.desk)
        XCTAssertNil(index(of: usb))
        sut.microphone.selectItem(at: 0)
        fire(sut.microphone)
        XCTAssertNil(settings.microphone)
    }

    func testReopeningAfterExternalLoginApprovalClearsPreviousError() {
        login.errorToThrow = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Registration refused"])
        sut.show()
        sut.launchAtLogin.performClick(nil)
        XCTAssertEqual(sut.launchAtLogin.state, .off)
        XCTAssertFalse(sut.loginError.isHidden)
        XCTAssertTrue(sut.loginError.stringValue.contains("Registration refused"))
        sut.close()
        login.isEnabled = true
        sut.show()
        XCTAssertEqual(sut.launchAtLogin.state, .on)
        XCTAssertTrue(sut.loginError.isHidden)
        XCTAssertEqual(sut.loginError.stringValue, "")
    }

    /// The error sends the user to System Settings, so the switch must be right when the user comes back.
    func testReturningToTheWindowShowsALoginApprovalFromSystemSettings() {
        let becameKey = Notification(name: NSWindow.didBecomeKeyNotification, object: sut.window)
        login.errorToThrow = NSError(domain: "test", code: 1)
        sut.show()
        sut.launchAtLogin.performClick(nil)
        sut.windowDidBecomeKey(becameKey)
        XCTAssertFalse(sut.loginError.isHidden, "nothing changed, so the error stays")
        login.isEnabled = true
        sut.windowDidBecomeKey(becameKey)
        XCTAssertEqual(sut.launchAtLogin.state, .on)
        XCTAssertTrue(sut.loginError.isHidden)
        login.isEnabled = false
        sut.hostedDidBecomeKey()
        XCTAssertEqual(sut.launchAtLogin.state, .off)
    }

    func testTheUpdatesSectionOffersTheMoveOnlyOutsideTheApplicationsFolder() {
        XCTAssertFalse(sut.updatesSection.controls.contains(sut.updatesSection.move))
        XCTAssertFalse(sut.updatesSection.move.isDescendant(of: sut.updatesSection))
        var moves = 0
        let section = SettingsUpdatesView(updates: UpdatesOff(), moveToApplications: { moves += 1 })
        XCTAssertTrue(section.controls.first === section.move)
        XCTAssertTrue(section.move.isDescendant(of: section))
        section.move.performClick(nil)
        XCTAssertEqual(moves, 1)
    }

    func testTheUpdatesSectionSwitchesToRestartToUpdateAndWaitingForIdle() {
        let updater = FakeAppUpdater(version: "1.2.0", isAvailable: true, installsAutomatically: true)
        let section = SettingsUpdatesView(updates: updater)

        XCTAssertTrue(section.versionStatus.isHidden)
        XCTAssertEqual(section.checkForUpdates.title, "Check Now")
        XCTAssertTrue(section.checkForUpdates.isEnabled)
        section.checkForUpdates.performClick(nil)
        XCTAssertEqual(updater.checks, 1)
        XCTAssertEqual(updater.restarts, 0)

        updater.readyUpdate = .ready(version: "1.3.0")
        section.refreshUpdates()
        XCTAssertFalse(section.versionStatus.isHidden)
        XCTAssertEqual(section.versionStatus.stringValue, "\(Bundle.main.appName) 1.3.0 is ready to install")
        XCTAssertEqual(section.checkForUpdates.title, "Restart to Update")
        XCTAssertTrue(section.checkForUpdates.isEnabled)
        XCTAssertEqual(section.checkForUpdates.accessibilityLabel(), "Restart to update to 1.3.0")
        section.checkForUpdates.performClick(nil)
        XCTAssertEqual(updater.checks, 1)
        XCTAssertEqual(updater.restarts, 1)

        updater.readyUpdate = .waitingForIdle(version: "1.3.0")
        section.refreshUpdates()
        XCTAssertFalse(section.versionStatus.isHidden)
        XCTAssertEqual(section.versionStatus.stringValue, "Restarting to install \(Bundle.main.appName) 1.3.0 when idle")
        XCTAssertEqual(section.checkForUpdates.title, "Restarting When Idle…")
        XCTAssertFalse(section.checkForUpdates.isEnabled)
        XCTAssertEqual(section.checkForUpdates.accessibilityLabel(), "Restarting to update to 1.3.0 when idle")

        updater.readyUpdate = nil
        section.refreshUpdates()
        XCTAssertTrue(section.versionStatus.isHidden)
        XCTAssertEqual(section.checkForUpdates.title, "Check Now")
        XCTAssertTrue(section.checkForUpdates.isEnabled)
    }

    func testEveryPermanentThumbnailAndSummaryChoiceSavesThroughNativeActions() {
        sut.show()
        XCTAssertEqual(sut.thumbnailDuration.itemTitles, ["3 seconds", "5 seconds", "15 seconds", "Forever"])
        for (title, duration) in [("3 seconds", 3.0), ("5 seconds", 5), ("15 seconds", 15), ("Forever", 0)] {
            sut.thumbnailDuration.selectItem(withTitle: title)
            fire(sut.thumbnailDuration)
            XCTAssertEqual(settings.thumbnailDuration, Double(duration))
        }
        let summaryTool = sut.aiPage.summaryTool
        for tool in SummaryTool.allCases where tool.isOffered(onDeviceAvailable: false) {
            summaryTool.selectItem(withTitle: tool.title)
            fire(summaryTool)
            XCTAssertEqual(settings.summaryTool, tool)
        }
        for style in SummaryStyle.allCases {
            sut.summaryStyle.selectItem(withTitle: style.title)
            fire(sut.summaryStyle)
            XCTAssertEqual(settings.summaryStyle, style)
        }
    }

    func testTheSummaryModelListsTheModelsOfTheChosenAPIAndOnlyAUserChoiceSavesOne() {
        settings.summaryTool = .claudeAPI
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        sut.show(.ai)
        let summaryTool = sut.aiPage.summaryTool, summaryModel = sut.aiPage.summaryModel
        XCTAssertFalse(summaryModel.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(summaryModel.itemTitles, AnthropicModel.allCases.map(\.title))
        XCTAssertEqual(summaryModel.titleOfSelectedItem, settings.summaryModel(for: .anthropic).title)
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)

        summaryModel.selectItem(withTitle: AnthropicModel.opus.title)
        fire(summaryModel)
        XCTAssertEqual(defaults.string(forKey: "summaryModelAnthropic"), AnthropicModel.opus.rawValue)

        summaryTool.selectItem(withTitle: SummaryTool.geminiAPI.title)
        fire(summaryTool)
        XCTAssertEqual(summaryModel.itemTitles, GeminiModel.allCases.map(\.title))
        XCTAssertNil(defaults.object(forKey: "summaryModelGoogle"))
        summaryModel.selectItem(withTitle: GeminiModel.carbon.title)
        fire(summaryModel)
        XCTAssertEqual(defaults.string(forKey: "summaryModelGoogle"), GeminiModel.carbon.rawValue)

        summaryTool.selectItem(withTitle: SummaryTool.automatic.title)
        fire(summaryTool)
        XCTAssertTrue(summaryModel.isHiddenOrHasHiddenAncestor)
    }

    func testThePolishToolAndModelPickersSwitchProvidersAndSaveOnlyOnUserChoice() {
        var toolChanges = 0
        sut.onDictationPolishToolChanged = { toolChanges += 1 }
        sut.show(.ai)
        let polishTool = sut.aiPage.dictationPolishTool, polishModel = sut.aiPage.dictationModel
        XCTAssertEqual(polishTool.titleOfSelectedItem, DictationPolishTool.claudeCode.title)
        XCTAssertTrue(polishModel.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(defaults.object(forKey: "dictationPolishTool"))

        polishTool.selectItem(withTitle: DictationPolishTool.geminiAPI.title)
        fire(polishTool)
        XCTAssertEqual(settings.dictationPolishTool, .geminiAPI)
        XCTAssertEqual(toolChanges, 1)
        XCTAssertFalse(polishModel.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(polishModel.itemTitles, GeminiModel.dictationChoices.map(\.title))
        polishModel.selectItem(withTitle: GeminiModel.hydrogen.title)
        fire(polishModel)
        XCTAssertEqual(defaults.string(forKey: "dictationModelGoogle"), GeminiModel.hydrogen.rawValue)

        polishTool.selectItem(withTitle: DictationPolishTool.claudeAPI.title)
        fire(polishTool)
        XCTAssertEqual(settings.dictationPolishTool, .claudeAPI)
        XCTAssertEqual(toolChanges, 2)
        XCTAssertEqual(polishModel.itemTitles, AnthropicModel.dictationChoices.map(\.title))
        polishModel.selectItem(withTitle: AnthropicModel.sonnet.title)
        fire(polishModel)
        XCTAssertEqual(defaults.string(forKey: "dictationModel"), AnthropicModel.sonnet.rawValue)

        polishTool.selectItem(withTitle: DictationPolishTool.localOnly.title)
        fire(polishTool)
        XCTAssertEqual(settings.dictationPolishTool, .localOnly)
        XCTAssertEqual(toolChanges, 3)
        XCTAssertTrue(polishModel.isHiddenOrHasHiddenAncestor)
    }

    func testTheDictationLanguagePickerShowsAutomaticAndWhisperLanguagesAndPersistsChoices() throws {
        sut.show(.dictation)
        XCTAssertNil(defaults.object(forKey: "dictationLanguage"))
        XCTAssertEqual(sut.dictationLanguage.selectedItem?.representedObject as? DictationLanguage, .language("en"))
        let finnish = try XCTUnwrap(sut.dictationLanguage.itemArray.first {
            $0.representedObject as? DictationLanguage == .language("fi")
        })
        sut.dictationLanguage.select(finnish)
        fire(sut.dictationLanguage)
        XCTAssertEqual(settings.dictationLanguage, .language("fi"))
        XCTAssertEqual(defaults.string(forKey: "dictationLanguage"), "fi")
    }

    func testTheMeetingLanguagePickerShowsAutomaticAndWhisperLanguagesWithLiveTranscriptNote() throws {
        var languageChanges = 0
        sut.onMeetingLanguageChanged = { languageChanges += 1 }

        sut.show(.meetings)
        sut.meetingLanguage.applySupportedAppleLocales(FixedMeetingLanguages.sample.languages)
        XCTAssertNil(defaults.object(forKey: "meetingLocale"))
        XCTAssertEqual(sut.meetingLanguage.selectedItem?.title, "English")
        XCTAssertTrue(sut.meetingLanguage.noteLabel.isHidden)

        let finnish = try XCTUnwrap(sut.meetingLanguage.itemArray.first {
            $0.representedObject as? MeetingLanguage == .locale(Locale(identifier: "fi"))
        })
        sut.meetingLanguage.select(finnish)
        fire(sut.meetingLanguage)
        XCTAssertEqual(settings.meetingLanguage, .locale(Locale(identifier: "fi")))
        XCTAssertEqual(defaults.string(forKey: "meetingLocale"), "fi")
        XCTAssertEqual(languageChanges, 1)
        XCTAssertFalse(sut.meetingLanguage.noteLabel.isHidden)
        XCTAssertTrue(sut.meetingLanguage.noteLabel.stringValue.contains("Finnish"))
        XCTAssertTrue(sut.meetingLanguage.noteLabel.stringValue.contains("Whisper"))

        let automatic = try XCTUnwrap(sut.meetingLanguage.itemArray.first {
            $0.representedObject as? MeetingLanguage == .automatic
        })
        sut.meetingLanguage.select(automatic)
        fire(sut.meetingLanguage)
        XCTAssertEqual(settings.meetingLanguage, .automatic)
        XCTAssertEqual(defaults.string(forKey: "meetingLocale"), "auto")
        XCTAssertEqual(languageChanges, 2)
        XCTAssertFalse(sut.meetingLanguage.noteLabel.isHidden)
        XCTAssertTrue(sut.meetingLanguage.noteLabel.stringValue.contains("Automatic"))
        XCTAssertTrue(sut.meetingLanguage.noteLabel.stringValue.contains("Whisper"))

        let german = try XCTUnwrap(sut.meetingLanguage.itemArray.first {
            $0.representedObject as? MeetingLanguage == .locale(Locale(identifier: "de"))
        })
        sut.meetingLanguage.select(german)
        fire(sut.meetingLanguage)
        XCTAssertEqual(defaults.string(forKey: "meetingLocale"), "de")
        XCTAssertTrue(sut.meetingLanguage.noteLabel.isHidden)

        XCTAssertNil(MeetingLanguagePopUp.liveTranscriptNote(for: .locale(Locale(identifier: "eo")),
                                                             appleSupported: FixedMeetingLanguages.sample.languages))
    }

    func testMeetingLanguagePickerPreservesSavedRegionalTagWithoutWritingOnRefresh() {
        defaults.set("fi-FI", forKey: "meetingLocale")
        sut.show(.meetings)
        XCTAssertEqual(sut.meetingLanguage.selectedItem?.title, "Finnish")
        XCTAssertEqual(defaults.string(forKey: "meetingLocale"), "fi-FI")
    }

    func testLongPathsStayWithinTheFormAndExposeFullAccessibleValues() throws {
        let path = "/Users/example/" + String(repeating: "a long folder name/", count: 12) + "background.md"
        settings.meetingsFolder = URL(fileURLWithPath: path).deletingLastPathComponent()
        settings.meetingContextFile = URL(fileURLWithPath: path)
        sut.show(.meetings)
        sut.window?.contentView?.layoutSubtreeIfNeeded()
        let scroll = sut.pages.scrollView(for: .meetings)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(sut.window?.contentView?.bounds.width, 760)
        XCTAssertTrue(try XCTUnwrap(scroll.documentView).isFlipped)
        let labels = descendants(try XCTUnwrap(scroll.documentView)).compactMap { $0 as? NSTextField }
        let background = try XCTUnwrap(labels.first { $0.accessibilityLabel() == "Background file" })
        XCTAssertEqual(background.accessibilityValue(), path)
        XCTAssertEqual(background.toolTip, path)
        XCTAssertLessThan(background.frame.width, scroll.contentView.bounds.width)
        sut.window?.setContentSize(NSSize(width: 640, height: 420))
        sut.window?.contentView?.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.height, scroll.contentView.bounds.height)
    }

    func testShowOpensAndCloseClosesTheOrdinaryWindow() {
        sut.show()
        sut.show()
        XCTAssertEqual(policies, [.regular])
        XCTAssertEqual(activations, 2, "every show brings Mysli to the front")
        sut.close()
        XCTAssertEqual(policies, [.regular, .accessory])
    }

    func testNativeSidebarSelectionSwitchesPagesAndShowReturnsToGeneral() throws {
        sut.show()
        sut.sidebar.tableView.selectRowIndexes(IndexSet(integer: try XCTUnwrap(sut.sidebar.row(of: .meetings))), byExtendingSelection: false)
        XCTAssertEqual(sut.selectedPage, .meetings)
        XCTAssertEqual(sut.pages.scrollView(for: .meetings).isHidden, false)
        XCTAssertEqual(sut.pages.scrollView(for: .general).isHidden, true)
        sut.close()
        sut.show()
        XCTAssertEqual(sut.selectedPage, .general)
        XCTAssertEqual(sut.pages.scrollView(for: .meetings).isHidden, true)
        XCTAssertEqual(sut.sidebar.tableView.selectedRow, sut.sidebar.row(of: .general))
    }

    func testSearchRevealsAndFocusesTheChosenSettingWithoutWritingPreferences() throws {
        sut.show()
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        sut.sidebar.searchField.stringValue = "teams speak"
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.selectedPage, .general, "typing does not navigate")
        XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Teams speaker names")
        fire(sut.sidebar.tableView)
        XCTAssertEqual(sut.selectedPage, .meetings)
        XCTAssertTrue(sut.window?.firstResponder === sut.teamsSpeakerNames)
        let scroll = sut.pages.scrollView(for: .meetings)
        scroll.layoutSubtreeIfNeeded()
        let target = sut.teamsSpeakerNames.convert(sut.teamsSpeakerNames.bounds, to: scroll.documentView)
        XCTAssertTrue(try XCTUnwrap(scroll.documentView).visibleRect.intersects(target))
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)
        sut.sidebar.searchField.stringValue = ""
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.sidebar.tableView.numberOfRows,
                       SettingsSidebarRow.navigation(enabledTools: settings.enabledTools, drawerExpanded: sut.sidebar.isDrawerExpanded).count)
        XCTAssertEqual(sut.sidebar.tableView.selectedRow, sut.sidebar.row(of: .meetings))
    }

    func testSearchNoResultsAndReopeningRestoreNavigation() {
        sut.show(.dictation)
        sut.sidebar.searchField.stringValue = "no-such-setting-xyz"
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.sidebar.tableView.numberOfRows, 0)
        fire(sut.sidebar.tableView)
        XCTAssertEqual(sut.selectedPage, .dictation)
        sut.close()
        sut.show()
        XCTAssertEqual(sut.sidebar.searchField.stringValue, "")
        XCTAssertEqual(sut.sidebar.tableView.numberOfRows,
                       SettingsSidebarRow.navigation(enabledTools: settings.enabledTools, drawerExpanded: sut.sidebar.isDrawerExpanded).count)
        XCTAssertEqual(sut.selectedPage, .general)
    }

    func testTheCommandFMenuItemFocusesSearch() throws {
        sut.show(.general)
        sut.window?.makeFirstResponder(sut.microphone)
        let find = try XCTUnwrap(StatusMenu(sections: []).applicationMenu().items
            .compactMap(\.submenu).flatMap(\.items).first { $0.keyEquivalent == "f" })
        XCTAssertTrue(try XCTUnwrap(sut.window).tryToPerform(try XCTUnwrap(find.action), with: find))
        XCTAssertNotNil(sut.sidebar.searchField.currentEditor())
    }

    func testSearchOpensGuideTextAndKeepsTheQueryAvailable() throws {
        sut.show()
        sut.sidebar.searchField.stringValue = "combining screenshots"
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Combining screenshots")
        fire(sut.sidebar.tableView)
        let guide = try XCTUnwrap(sut.pages.guides(for: .screenshots)?.guides.last)
        XCTAssertEqual(sut.selectedPage, .screenshots)
        XCTAssertFalse(guide.body.isHidden)
        XCTAssertTrue(sut.window?.firstResponder === guide.button)
        XCTAssertEqual(sut.sidebar.searchField.stringValue, "combining screenshots")
    }

    func testSearchResultRowsKeepBothTextLinesInsideTheirBounds() throws {
        sut.show()
        sut.sidebar.searchField.stringValue = "teams speak"
        fire(sut.sidebar.searchField)
        sut.window?.contentView?.layoutSubtreeIfNeeded()
        let table = sut.sidebar.tableView
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        cell.layoutSubtreeIfNeeded()
        let labels = descendants(cell).compactMap { $0 as? NSTextField }
        XCTAssertEqual(labels.count, 2)
        for label in labels {
            let frame = label.convert(label.bounds, to: cell)
            XCTAssertGreaterThanOrEqual(frame.minY, 0)
            XCTAssertLessThanOrEqual(frame.maxY, cell.bounds.height)
        }
    }

    func testSearchUsesCommonWordsForSettings() {
        for (query, title) in [
            ("startup", "Launch at login"), ("sleep", "Keep Awake"),
            ("ai provider", "Summary tool"), ("fn key", "Hold to dictate"),
            ("save location", "Meetings folder"), ("voice", "Dictation"), ("clean up recordings", "Meeting audio"),
            ("paste", "Clipboard history"), ("bug", "Something went wrong"),
            ("feedback", "Share an idea")
        ] {
            sut.sidebar.searchField.stringValue = query
            fire(sut.sidebar.searchField)
            XCTAssertEqual(sut.sidebar.resultItems.first?.title, title, query)
        }
    }

    func testSearchFindsKeyboardSetupAndItsInstructionsWithoutOpeningSystemSettings() {
        var opened = 0
        sut.onDictationKeyboardSettings = { opened += 1 }
        for query in ["keyboard settings", "do nothing", "keyboard settings fn"] {
            sut.show()
            sut.sidebar.searchField.stringValue = query
            fire(sut.sidebar.searchField)
            XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Open Keyboard Settings…", query)
            fire(sut.sidebar.tableView)
            XCTAssertEqual(sut.selectedPage, .dictation, query)
            XCTAssertTrue(sut.window?.firstResponder === sut.dictationKeyboard, query)
        }
        XCTAssertEqual(opened, 0, "search reveals the action without performing it")
    }

    func testSearchKeyboardSelectionReturnAndEscape() {
        sut.show()
        sut.sidebar.searchField.stringValue = "calendar"
        fire(sut.sidebar.searchField)
        let editor = NSTextView()
        XCTAssertTrue(sut.sidebar.control(sut.sidebar.searchField, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertEqual(sut.sidebar.tableView.selectedRow, 1)
        XCTAssertTrue(sut.sidebar.control(sut.sidebar.searchField, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))))
        XCTAssertEqual(sut.sidebar.tableView.selectedRow, 0)
        XCTAssertTrue(sut.sidebar.control(sut.sidebar.searchField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(sut.selectedPage, .meetings)
        sut.window?.firstResponder?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(sut.sidebar.searchField.stringValue, "")
        XCTAssertEqual(sut.selectedPage, .meetings)
        XCTAssertTrue(sut.window?.firstResponder === sut.sidebar.searchField.currentEditor())
        for control in [sut.sidebar.searchField, sut.sidebar.tableView] as [NSView] {
            sut.sidebar.searchField.stringValue = "teams speak"
            fire(sut.sidebar.searchField)
            sut.window?.makeFirstResponder(control)
            sut.window?.firstResponder?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            XCTAssertEqual(sut.sidebar.searchField.stringValue, "")
            XCTAssertEqual(sut.selectedPage, .meetings)
        }
    }

    func testSearchOmitsHiddenPermissionRowsAndRefreshesTheirAvailability() {
        sut.show()
        sut.sidebar.searchField.stringValue = "calendar"
        fire(sut.sidebar.searchField)
        XCTAssertFalse(sut.sidebar.resultItems.contains { $0.title == "Calendar" })
        settings.calendarRecordingRemindersEnabled = true
        sut.refresh()
        XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Calendar")
        sut.sidebar.searchField.stringValue = "screenshot shortcuts"
        fire(sut.sidebar.searchField)
        XCTAssertFalse(sut.sidebar.resultItems.contains { $0.title == "macOS shortcuts" })
        settings.screenshotShortcutsEnabled = true
        sut.refresh()
        sut.showScreenshotConflicts([.captureArea])
        XCTAssertTrue(sut.sidebar.resultItems.contains { $0.title == "macOS shortcuts" })
        settings.screenshotShortcutsEnabled = false
        sut.refresh()
        XCTAssertFalse(sut.sidebar.resultItems.contains { $0.title == "macOS shortcuts" })
    }

    func testEachPageCyclesTheKeyboardThroughNavigationAndItsLabelledControls() throws {
        let guides = { [unowned self] (page: SettingsPage) in sut.pages.guides(for: page)?.buttons ?? [] }
        let shortcuts = { [unowned self] (page: SettingsPage) in sut.pages.shortcutControls(for: page) }
        for page in SettingsPage.allCases {
            sut.show(page)
            let expected: [NSView] = switch page {
            case .general: [sut.launchAtLogin, sut.microphone, sut.restartSetup, sut.showWhatsNew] + sut.updatesSection.controls
            case .screenshots: [sut.screenshotShortcuts, sut.thumbnailDuration] + shortcuts(.screenshots) + guides(.screenshots)
            case .clipboard: [sut.clipboardHistory] + shortcuts(.clipboard) + guides(.clipboard)
            case .windows: [sut.windowTiling] + shortcuts(.windows) + guides(.windows)
            case .keepAwake: [sut.keepAwakeEnabled, sut.keepScreenOn] + guides(.keepAwake)
            case .meetings: [sut.meetingsEnabled, sut.chooseMeetingsFolder, sut.meetingAudioRow.button, sut.meetingLanguage, sut.teamsSpeakerNames,
                             sut.liveTranslation, sut.autoHidePillWhenSharing,
                             sut.calendarReminders, sut.calendarReminderTime, sut.calendarReminderEvents,
                             sut.summaryStyle, sut.summaryLanguage, sut.createBackground, sut.chooseBackground, sut.clearBackground,
                             sut.openKnowledgeBases, sut.changeSummaryTool, sut.actionItemsView] + guides(.meetings)
            case .permissions: sut.permissionsPage.controls + guides(.permissions)
            case .dictation: [sut.dictationEnabled, sut.changePolishTool, sut.dictationKey, sut.dictationLanguage,
                              sut.dictationNearbyText, sut.dictationKeyboard] + shortcuts(.dictation) + guides(.dictation)
            case .launcher: sut.launcherPage.controls + shortcuts(.launcher) + guides(.launcher)
            case .ai: sut.aiPage.controls
            case .knowledgeBases: sut.knowledgeBasesPage.controls
            case .help: sut.helpPage.controls
            }
            assertKeyViewCycle([sut.sidebar.searchField, sut.sidebar.tableView] + expected)
            for control in expected {
                XCTAssertFalse(control.accessibilityLabel()?.isEmpty ?? true, "\(page): \(control) has no VoiceOver label")
            }
        }
        sut.show(.ai)
        for (summary, polish) in [(SummaryTool.claudeAPI, DictationPolishTool.claudeAPI),
                                  (.claude, .claudeCode),
                                  (.antigravity, .geminiAPI),
                                  (.ollama, .localOnly)] {
            settings.summaryTool = summary
            settings.dictationPolishTool = polish
            sut.refresh()
            assertKeyViewCycle([sut.sidebar.searchField, sut.sidebar.tableView] + sut.aiPage.controls)
            for control in sut.aiPage.controls {
                XCTAssertFalse(control.accessibilityLabel()?.isEmpty ?? true, "\(summary): \(control) has no VoiceOver label")
            }
        }
    }

    /// `OllamaSettingsViewTests` checks the requests and the list that comes back.
    func testOpeningTheAIPageLoadsTheOllamaModelsAndWritesNothing() {
        settings.summaryTool = .ollama
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        XCTAssertEqual(ollamaModels.state, .idle)

        sut.show(.ai)

        XCTAssertEqual(ollamaModels.state, .loading(last: nil))
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)
    }

    /// `OllamaSettingsViewTests` checks that a choice in the pop-up saves the model and calls `onChange`.
    func testTheMeetingsPageWarnsUntilAnOllamaModelIsChosen() throws {
        settings.summaryTool = .ollama
        sut.refresh()
        let warning = try XCTUnwrap(descendants(sut.pages.scrollView(for: .meetings)).compactMap { $0 as? SettingsNote }
            .first { $0.stringValue.contains("No Ollama model is chosen") })
        XCTAssertFalse(warning.isHidden)

        settings.ollamaModel = "llama3.1:8b"
        XCTAssertFalse(warning.isHidden)
        sut.aiPage.onChange?()
        XCTAssertTrue(warning.isHidden)
    }

    func testEveryPageKeepsItsControlsInsideTheCompactViewport() async throws {
        let window = try XCTUnwrap(sut.window)
        window.setContentSize(NSSize(width: 640, height: 420))
        let root = try XCTUnwrap(window.contentView)
        func assertControlsInside(_ page: SettingsPage, _ context: String) throws {
            root.layoutSubtreeIfNeeded()
            // A control that cannot shrink makes the window and the page wider, and then it is still inside.
            XCTAssertEqual(root.bounds.width, 640, accuracy: 1, context)
            let document = try XCTUnwrap(sut.pages.scrollView(for: page).documentView)
            for control in descendants(document).compactMap({ $0 as? NSControl }) where !control.isHiddenOrHasHiddenAncestor {
                let rect = control.convert(control.bounds, to: document)
                XCTAssertGreaterThanOrEqual(rect.minX, -1, "\(context): \(control)")
                XCTAssertLessThanOrEqual(rect.maxX, document.bounds.width + 1, "\(context): \(control)")
            }
        }
        for hasBackground in [false, true] {
            settings.meetingContextFile = hasBackground ? URL(fileURLWithPath: "/Users/example/background.md") : nil
            for page in SettingsPage.allCases {
                sut.show(page)
                try assertControlsInside(page, "\(page)")
            }
        }
        sut.show(.ai)
        for (summary, polish) in [(SummaryTool.claudeAPI, DictationPolishTool.claudeAPI),
                                  (.claude, .claudeCode),
                                  (.antigravity, .geminiAPI)] {
            settings.summaryTool = summary
            settings.dictationPolishTool = polish
            sut.refresh()
            try assertControlsInside(.ai, "ai/\(summary)/\(polish)")
        }
        settings.summaryTool = .ollama
        settings.ollamaModel = Self.longModelName
        await ollamaModels.refresh().value
        sut.refresh()
        XCTAssertEqual(sut.aiPage.ollamaSection.model.titleOfSelectedItem, Self.longModelName)
        try assertControlsInside(.ai, "ai/ollama")
    }

    func testGuidesExpandAndCollapseWithTheirVoiceOverState() {
        let all = SettingsPage.allCases.flatMap { sut.pages.guides(for: $0)?.guides ?? [] }
        for (button, body) in all {
            XCTAssertTrue(body.isHidden)
            button.performClick(nil)
            XCTAssertFalse(body.isHidden, button.title)
            XCTAssertTrue(button.isAccessibilityExpanded(), button.title)
            button.performClick(nil)
            XCTAssertTrue(body.isHidden, button.title)
            XCTAssertFalse(button.isAccessibilityExpanded(), button.title)
        }
    }

    func testToolPagesShowEveryRegisteredShortcutWithSpokenKeyNames() {
        let shortcutPages = SettingsPage.allCases.filter { !$0.shortcuts.isEmpty }
        let rows = shortcutPages.flatMap(\.shortcuts)
        XCTAssertEqual(Set(rows.flatMap(\.shortcuts)), Set(HotkeyShortcut.allCases))
        for page in shortcutPages { _ = sut.pages.scrollView(for: page) }
        let recorderButtons = shortcutPages.flatMap { sut.pages.shortcutRows(for: $0).map(\.recorder) }
        let staticKeys = shortcutPages.flatMap { page in
            descendants(sut.pages.scrollView(for: page)).filter { $0.isAccessibilityElement() && $0.accessibilityRole() == .group }
        }
        let customizableCount = HotkeyShortcut.allCases.filter(\.isCustomizable).count
        let fixedCount = HotkeyShortcut.allCases.count - customizableCount
        XCTAssertEqual(recorderButtons.count, customizableCount)
        XCTAssertEqual(staticKeys.count, fixedCount + sut.screenshotSection.guide.rows.count + sut.launcherSection.guide.rows.count,
                       "the fixed shortcut rows and the rows of the macOS shortcut guides")
        XCTAssertTrue(recorderButtons.allSatisfy { !($0.accessibilityLabel() ?? "").isEmpty }, "every recorder has a spoken name")
        XCTAssertTrue(staticKeys.allSatisfy { !($0.accessibilityLabel() ?? "").isEmpty }, "every keycap row has a spoken name")
    }

    func testLauncherPageToggleClearHistoryAndSpotlightConflictSearchAvailability() {
        var cleared = 0
        sut.onClearLauncherHistory = { cleared += 1 }
        sut.show(.launcher)

        XCTAssertFalse(settings.launcherEnabled)
        XCTAssertEqual(sut.launcherPage.launcherEnabled.state, .off)
        sut.launcherPage.launcherEnabled.performClick(nil)
        XCTAssertTrue(settings.launcherEnabled)
        XCTAssertEqual(toolEffects, [true])

        sut.launcherPage.clearLauncherHistory.performClick(nil)
        XCTAssertEqual(cleared, 1)

        sut.sidebar.searchField.stringValue = "spotlight shortcut"
        fire(sut.sidebar.searchField)
        XCTAssertFalse(sut.sidebar.resultItems.contains { $0.title == "macOS Spotlight shortcut" })

        sut.showLauncherConflicts([.openLauncher])
        XCTAssertTrue(sut.sidebar.resultItems.contains { $0.title == "macOS Spotlight shortcut" })

        sut.launcherPage.launcherEnabled.performClick(nil)
        XCTAssertFalse(settings.launcherEnabled)
        XCTAssertFalse(sut.sidebar.resultItems.contains { $0.title == "macOS Spotlight shortcut" })
    }

    func testLauncherEmojiSkinToneAndShortcutControlsAndSearchWithoutWritingDefaults() throws {
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        XCTAssertEqual(settings.launcherEmojiSkinTone, .default)
        XCTAssertNil(defaults.object(forKey: "launcherEmojiSkinTone"))

        sut.show()
        // An unrelated search builds the catalog without eagerly constructing the Launcher page.
        sut.sidebar.searchField.stringValue = "teams speak"
        fire(sut.sidebar.searchField)
        XCTAssertNil(sut.pages.built[.launcher])

        sut.sidebar.searchField.stringValue = "open emoji"
        fire(sut.sidebar.searchField)
        XCTAssertTrue(sut.sidebar.resultItems.contains { $0.title == "Open Emoji & Symbols" })

        sut.sidebar.searchField.stringValue = "default skin tone"
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Default skin tone")
        fire(sut.sidebar.tableView)
        XCTAssertEqual(sut.selectedPage, .launcher)

        let page = sut.launcherPage
        XCTAssertTrue(sut.window?.firstResponder === page.emojiSkinTone)
        XCTAssertTrue(page.controls.contains { $0 === page.emojiSkinTone })
        let emojiRow = try XCTUnwrap(sut.pages.shortcutRows(for: .launcher).first { $0.shortcut == .openEmojiPicker })
        XCTAssertTrue(sut.pages.shortcutControls(for: .launcher).contains { $0 === emojiRow.recorder })
        XCTAssertEqual(page.emojiSkinTone.selectedItem?.representedObject as? LauncherEmojiSkinTone, .default)

        sut.refresh()
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)

        let mediumDark = try XCTUnwrap(page.emojiSkinTone.itemArray.first {
            $0.representedObject as? LauncherEmojiSkinTone == .mediumDark
        })
        page.emojiSkinTone.select(mediumDark)
        fire(page.emojiSkinTone)
        XCTAssertEqual(defaults.string(forKey: "launcherEmojiSkinTone"), LauncherEmojiSkinTone.mediumDark.rawValue)
        XCTAssertEqual(settings.launcherEmojiSkinTone, .mediumDark)

        sut.refresh()
        XCTAssertEqual(page.emojiSkinTone.selectedItem?.representedObject as? LauncherEmojiSkinTone, .mediumDark)
    }

    func testLauncherMenuSearchShortcutStartsUnboundInControlsAndSearchWithoutWritingDefaults() throws {
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        sut.show(.launcher)

        sut.sidebar.searchField.stringValue = "open search menu items"
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Open Search Menu Items")
        fire(sut.sidebar.tableView)
        XCTAssertEqual(sut.selectedPage, .launcher)

        let menuRow = try XCTUnwrap(sut.pages.shortcutRows(for: .launcher).first { $0.shortcut == .openMenuSearch })
        XCTAssertTrue(sut.window?.firstResponder === menuRow.recorder)
        XCTAssertTrue(sut.pages.shortcutControls(for: .launcher).contains { $0 === menuRow.recorder })
        XCTAssertEqual(menuRow.recorder.title, "Not set")
        XCTAssertFalse(menuRow.clearButton.isEnabled)
        XCTAssertFalse(menuRow.resetButton.isEnabled)

        sut.sidebar.searchField.stringValue = "launcher shortcuts and calculator"
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Launcher shortcuts and calculator")
        fire(sut.sidebar.tableView)
        let guide = try XCTUnwrap(sut.pages.guides(for: .launcher)?.guides.first)
        XCTAssertFalse(guide.body.isHidden)
        XCTAssertTrue(sut.window?.firstResponder === guide.button)

        sut.refresh()
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)
    }

    func testLauncherFileSearchShortcutStartsUnboundInControlsAndSearchWithoutWritingDefaults() throws {
        let before = defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary
        sut.show(.launcher)

        sut.sidebar.searchField.stringValue = "quick look"
        fire(sut.sidebar.searchField)
        XCTAssertTrue(sut.sidebar.resultItems.contains { $0.title == "Launcher" })

        sut.sidebar.searchField.stringValue = "open file search"
        fire(sut.sidebar.searchField)
        XCTAssertEqual(sut.sidebar.resultItems.first?.title, "Open File Search")
        fire(sut.sidebar.tableView)
        XCTAssertEqual(sut.selectedPage, .launcher)

        let fileRow = try XCTUnwrap(sut.pages.shortcutRows(for: .launcher).first { $0.shortcut == .openFileSearch })
        XCTAssertTrue(sut.window?.firstResponder === fileRow.recorder)
        XCTAssertTrue(sut.pages.shortcutControls(for: .launcher).contains { $0 === fileRow.recorder })
        XCTAssertEqual(fileRow.recorder.title, "Not set")
        XCTAssertFalse(fileRow.clearButton.isEnabled)
        XCTAssertFalse(fileRow.resetButton.isEnabled)

        sut.refresh()
        XCTAssertEqual(defaults.persistentDomain(forName: "SettingsWindowControllerTests")! as NSDictionary, before)
    }

    func testReduceTransparencyUsesSolidBackgroundsAndIncreaseContrastStrengthensBorders() throws {
        sut.show(.general)
        let root = try XCTUnwrap(sut.pages.scrollView(for: .general).superview as? SettingsBackground)
        let groups = descendants(root).compactMap { $0 as? SettingsGlass }
        XCTAssertFalse(groups.isEmpty)
        sut.applyDisplayOptions(SettingsDisplayOptions(reduceTransparency: true, increaseContrast: true))
        XCTAssertNotNil(root.layer?.backgroundColor)
        for group in groups {
            XCTAssertNotNil(group.layer?.backgroundColor)
            XCTAssertEqual(group.layer?.borderWidth, 1.5)
            XCTAssertTrue(group.content.superview === group, "the content leaves the hidden glass")
        }
        sut.applyDisplayOptions(SettingsDisplayOptions(reduceTransparency: false, increaseContrast: false))
        XCTAssertNil(root.layer?.backgroundColor)
        for group in groups {
            XCTAssertNil(group.layer?.backgroundColor)
            XCTAssertEqual(group.layer?.borderWidth, 0.5)
            XCTAssertFalse(group.content.superview === group)
        }
    }

    func testSpotlightSuppressesSheetsAndFindDismissesOnNavigationAndRestoresAccessibilityAndLoop() throws {
        sut.show(.general)
        let spotlight = try XCTUnwrap(FeatureSpotlight.spotlight(for: .teamsSpeakerNames))
        sut.presentSpotlight(spotlight, canRemindLater: true, onPrimaryAction: {}, onRemindOrDismiss: {}, onDismissPermanently: {})
        let overlay = try XCTUnwrap(sut.spotlightOverlay)

        sut.showFind(nil)
        XCTAssertFalse(sut.window?.firstResponder === sut.sidebar.searchField)

        fire(sut.createBackground)
        XCTAssertNil(sut.backgroundSheet)

        sut.dismissSpotlight(animated: false, restoreFocus: true)
        XCTAssertNil(sut.spotlightOverlay)
        let restoredChildren = sut.window?.contentView?.accessibilityChildren() as? [NSView] ?? []
        XCTAssertFalse(restoredChildren.contains { $0 === overlay })
        XCTAssertTrue(sut.sidebar.searchField.nextKeyView === sut.sidebar.tableView)

        sut.presentSpotlight(spotlight, canRemindLater: true, onPrimaryAction: {}, onRemindOrDismiss: {}, onDismissPermanently: {})
        sut.show(.permissions)
        XCTAssertNil(sut.spotlightOverlay)
        XCTAssertEqual(sut.selectedPage, .permissions)

        sut.presentSpotlight(spotlight, canRemindLater: true, onPrimaryAction: {}, onRemindOrDismiss: {}, onDismissPermanently: {})
        sut.show(.general)
        XCTAssertNil(sut.spotlightOverlay)
        XCTAssertEqual(sut.selectedPage, .general)
    }

    func testRestartingOnboardingDismissesOpenSpotlight() throws {
        let spotlight = try XCTUnwrap(FeatureSpotlight.spotlight(for: .teamsSpeakerNames))
        let onboarding = Onboarding(settings: settings, defaults: defaults, screenshotConflicts: { [] })
        onboarding.skip()
        let withOnboarding = SettingsWindowController(
            settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            onboarding: onboarding, permissionActions: .inert, meetingLanguages: FixedMeetingLanguages(),
            openURL: { _ in }, chooseFolder: { _, _, completion in completion(nil) },
            chooseContext: { _, _, completion in completion(nil) }, present: { _ in },
            activation: OrdinaryWindowActivation(setPolicy: { _ in }, activateApp: {}, nextTurn: { $0() }),
            isWindowVisible: { _ in false }
        )
        defer { withOnboarding.close() }
        withOnboarding.show(.general)
        withOnboarding.presentSpotlight(spotlight, canRemindLater: true, onPrimaryAction: {}, onRemindOrDismiss: {}, onDismissPermanently: {})
        XCTAssertNotNil(withOnboarding.spotlightOverlay)
        fire(withOnboarding.restartSetup)
        XCTAssertNil(withOnboarding.spotlightOverlay)
        XCTAssertFalse(onboarding.isFinished)
    }
    private func assertKeyViewCycle(_ views: [NSView], file: StaticString = #filePath, line: UInt = #line) {
        for (view, next) in zip(views, views.dropFirst() + [views[0]]) {
            XCTAssertTrue(view.nextKeyView === next, "\(view) → \(next)", file: file, line: line)
        }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func fire(_ control: NSControl) {
        _ = control.sendAction(control.action, to: control.target)
    }
}

@MainActor
private final class FakeAppUpdater: AppUpdating {
    let version: String
    var isAvailable: Bool
    var installsAutomatically: Bool
    var readyUpdate: ReadyUpdate?
    var onReadyUpdateChange: (() -> Void)?
    private(set) var checks = 0
    private(set) var restarts = 0

    init(version: String = "1.2.0", isAvailable: Bool = true, installsAutomatically: Bool = true, readyUpdate: ReadyUpdate? = nil) {
        self.version = version
        self.isAvailable = isAvailable
        self.installsAutomatically = installsAutomatically
        self.readyUpdate = readyUpdate
    }

    func checkForUpdates() { checks += 1 }
    func restartToInstallUpdate() { restarts += 1 }
}
