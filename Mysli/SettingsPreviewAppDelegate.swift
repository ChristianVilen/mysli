import Cocoa

@MainActor
final class SettingsPreviewAppDelegate: NSObject, NSApplicationDelegate {
    let statusMenu: StatusMenu
    let settingsWindow: SettingsWindowController
    private let activation: OrdinaryWindowActivation
    private let keepAwake: KeepAwakeController
    private var statusItem: NSStatusItem?

    init(defaults: UserDefaults = UserDefaults(suiteName: "Mysli.TestHost")!,
         present: @escaping @MainActor (NSWindow) -> Void = SettingsWindowController.presentWindow,
         activation: OrdinaryWindowActivation = .shared) {
        self.activation = activation
        let settings = Settings(defaults: defaults, loginItem: DisabledLoginItem())
        keepAwake = KeepAwakeController(wakeManager: WakeManager(preventer: PreviewSleepPreventer()),
                                        keepDisplayAwake: settings.keepDisplayAwake, notifier: PreviewNotifier())
        settingsWindow = SettingsWindowController(
            settings: settings, apiKeys: APIKeys(store: InMemoryAPIKeyStore(), check: { _, _ in }),
            permissionActions: .inert, meetingLanguages: FixedMeetingLanguages.sample, openURL: { _ in },
            present: present, activation: activation)
        statusMenu = StatusMenu(sections: [
            UtilitiesMenuSection(
                screenshots: ScreenshotsMenuSection(settings: settings,
                                                    onDurationChanged: { [weak settingsWindow] in settingsWindow?.refresh() }),
                screenshotsEnabled: { settings.screenshotShortcutsEnabled },
                keepAwake: keepAwake,
                keepAwakeEnabled: { settings.keepAwakeEnabled }
            )
        ])
        super.init()
        let tools = ToolController(settings: settings, applyEffect: { [keepAwake] tool, enabled in
            if tool == .keepAwake && !enabled { keepAwake.deactivate() }
        }, setCalendarReminders: { _ in })
        tools.onChange = { [weak settingsWindow] in settingsWindow?.refresh() }
        settingsWindow.onToolChanged = { tool, enabled in tools.setEnabled(tool, enabled: enabled) }
        statusMenu.onShowSettings = { [weak self] in self?.settingsWindow.show() }
        keepAwake.onDisplayAwakeChanged = { settings.keepDisplayAwake = $0 }
        settingsWindow.onKeepScreenOnChanged = { [keepAwake] in keepAwake.setDisplayAwake($0) }
        settingsWindow.renderPermissions(.init(accessibility: true, screenRecording: false, microphone: .notDetermined,
                                               calendar: .notDetermined, notifications: .notDetermined))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = statusMenu.icon(keepAwakeActive: false, recording: nil, warning: [])
        item.menu = statusMenu.menu
        statusItem = item
        NSApp.mainMenu = statusMenu.applicationMenu()
        settingsWindow.show()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !activation.hasOpenWindows else { return true }
        settingsWindow.show()
        return false
    }
}

private struct DisabledLoginItem: LoginItemManaging {
    var isEnabled: Bool { false }
    func setEnabled(_ enabled: Bool) throws {}
}

private final class PreviewSleepPreventer: SleepPreventing {
    private(set) var isPreventing = false
    func begin(reason: String, keepDisplayAwake: Bool) -> Bool { isPreventing = true; return true }
    func end() { isPreventing = false }
}

private struct PreviewNotifier: Notifying {
    func requestPermission() {}
    func post(title: String, body: String, onClick: NotificationClick?) {}
}
