import Cocoa

/// The Launcher page in Settings: enable toggle, history reset, inline Spotlight shortcut conflict
/// guide, customizable Open Launcher shortcut, and usage guide.
@MainActor
final class LauncherSettingsView: NSStackView {
    static let guideItems: [(title: String, text: String)] = [
        ("Launcher shortcuts and calculator", "Press Command + Space to open or close Launcher. Reopening within 10 seconds restores and selects your last query so typing replaces it immediately. Type to fuzzy-search apps, System Settings panes, enabled Mysli actions, and recent meeting titles (meeting titles never appear when the search field is empty). Offline calculations and conversions appear inline in the search bar—for example 15% of 240, 12,5 * 4, 0xff to dec, 100 km/h in mph, 14:00 Helsinki in NYC, or today + 14 days—and pressing Return copies the answer. Press Command + Return to run an item's secondary action (such as Reveal in Finder), or Command + K to open the full action menu (including Hide, Quit, and Force Quit for running apps). Everything runs offline on this Mac and needs no special permissions.")
    ]

    let launcherEnabled = NSSwitch()
    let clearLauncherHistory = NSButton(title: "Clear Launcher History", target: nil, action: nil)
    let openLauncherShortcut: ShortcutRecorderRow
    let conflictSection: SystemShortcutConflictSection
    let guides: SettingsGuides
    private let settings: Settings
    private(set) var searchDestinations: [SettingsSearchDestination] = []

    var onEnabledChanged: ((Bool) -> Void)?
    var onClearHistory: (() -> Void)?
    var onShortcutChanged: (() -> Void)?
    var onShortcutRecordingChanged: ((ShortcutRecorderRow, Bool) -> Void)?

    var controls: [NSView] {
        [launcherEnabled, clearLauncherHistory] + conflictSection.controls + openLauncherShortcut.controls + guides.buttons
    }

    init(settings: Settings, openKeyboardSettings: @escaping () -> Void) {
        self.settings = settings
        openLauncherShortcut = ShortcutRecorderRow(title: "Open Launcher", shortcut: .openLauncher, settings: settings)
        conflictSection = SystemShortcutConflictSection(spec: .spotlight, openKeyboardSettings: openKeyboardSettings)
        guides = SettingsGuides(Self.guideItems)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8

        launcherEnabled.target = self
        launcherEnabled.action = #selector(launcherEnabledChanged)
        launcherEnabled.setAccessibilityLabel("Enable Launcher")

        clearLauncherHistory.bezelStyle = .rounded
        clearLauncherHistory.target = self
        clearLauncherHistory.action = #selector(clearHistoryClicked)
        clearLauncherHistory.setAccessibilityLabel("Clear Launcher History")

        openLauncherShortcut.onChange = { [weak self] in self?.onShortcutChanged?() }
        openLauncherShortcut.onRecordingChanged = { [weak self] row, recording in
            self?.onShortcutRecordingChanged?(row, recording)
        }

        let launcherDetail = "Search apps, System Settings, Mysli actions, and offline calculations from the keyboard."
        let launcherRow = SettingsLayout.row("Launcher", detail: launcherDetail, control: launcherEnabled)
        let historyDetail = "Clear learned app rankings and short-prefix history stored on this Mac."
        let historyRow = SettingsLayout.row("Launcher history", detail: historyDetail, control: clearLauncherHistory)

        let shortcutNames = (HotkeyShortcut.openLauncher.modifierKeycaps + [HotkeyShortcut.openLauncher.keycap]).map(\.name)
        searchDestinations = [
            .init(item: .init(page: .launcher, title: "Launcher", detail: launcherDetail,
                              keywords: ["spotlight app launch search calculator convert quick open"]),
                  view: launcherRow, control: launcherEnabled),
            .init(item: .init(page: .launcher, title: "Launcher history", detail: historyDetail,
                              keywords: ["frecency clear reset history usage"]),
                  view: historyRow, control: clearLauncherHistory),
            .init(item: conflictSection.spec.searchItem,
                  view: conflictSection,
                  control: conflictSection.guide.keyboardSettings,
                  isAvailable: { [weak self] in self?.conflictSection.isHidden == false }),
            .init(item: .init(page: .launcher, title: openLauncherShortcut.rowTitle, keywords: shortcutNames),
                  view: openLauncherShortcut.view, control: openLauncherShortcut.recorder)
        ] + Self.guideItems.enumerated().map { index, guide in
            let (button, body) = guides.guides[index]
            return SettingsSearchDestination(
                item: .init(page: .launcher, title: guide.title, detail: guide.text, kind: .guide),
                view: button,
                control: button,
                reveal: { if body.isHidden { button.performClick(nil) } }
            )
        }

        SettingsLayout.add(SettingsLayout.page(title: SettingsPage.launcher.title, subtitle: SettingsPage.launcher.subtitle), to: self)
        SettingsLayout.add(SettingsLayout.group([launcherRow, historyRow]), to: self)
        SettingsLayout.add(conflictSection, to: self)
        SettingsLayout.add(SettingsNote("Everything runs offline on this Mac and needs no special permissions."), to: self)
        SettingsLayout.add(SettingsLayout.sectionTitle("Shortcuts"), to: self)
        SettingsLayout.add(SettingsLayout.group([openLauncherShortcut.view]), to: self)
        SettingsLayout.add(SettingsLayout.sectionTitle("Guide"), to: self)
        SettingsLayout.add(guides.view, to: self)

        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Reads the saved Launcher preferences and shortcut state without writing defaults.
    func refresh() {
        launcherEnabled.state = settings.launcherEnabled ? .on : .off
        openLauncherShortcut.refresh()
    }

    func cancelShortcutRecording(except active: ShortcutRecorderRow? = nil) {
        if openLauncherShortcut !== active {
            openLauncherShortcut.cancelRecording()
        }
    }

    @objc private func launcherEnabledChanged() {
        onEnabledChanged?(launcherEnabled.state == .on)
    }

    @objc private func clearHistoryClicked() {
        onClearHistory?()
    }
}
