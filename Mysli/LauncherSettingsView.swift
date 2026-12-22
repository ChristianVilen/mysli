import Cocoa

/// The Launcher-specific body on the Launcher Settings page: enable toggle, default emoji skin tone,
/// history reset, and inline Spotlight shortcut conflict guide. Shortcuts and guides are owned by
/// `SettingsPageRegistry`.
@MainActor
final class LauncherSettingsView: NSStackView {
    private static var launcherDetail: String {
        "Search apps, local files, System Settings, front-app menus, \(Bundle.main.appName) actions, emoji & symbols, and offline calculations from the keyboard."
    }
    private static let skinToneDetail = "Applied to skin-tone-capable emoji in the Emoji & Symbols picker."
    private static let historyDetail = "Clear learned rankings and short-prefix history stored on this Mac."

    let launcherEnabled = NSSwitch()
    let emojiSkinTone = NSPopUpButton()
    let clearLauncherHistory = NSButton(title: "Clear Launcher History", target: nil, action: nil)
    let conflictSection: SystemShortcutConflictSection
    private let launcherRow: NSView
    private let skinToneRow: NSView
    private let historyRow: NSView
    private let settings: Settings

    var onEnabledChanged: ((Bool) -> Void)?
    var onClearHistory: (() -> Void)?

    var controls: [NSView] {
        [launcherEnabled, emojiSkinTone, clearLauncherHistory] + conflictSection.controls
    }

    init(settings: Settings, openKeyboardSettings: @escaping () -> Void) {
        self.settings = settings
        conflictSection = SystemShortcutConflictSection(spec: .spotlight, openKeyboardSettings: openKeyboardSettings)
        launcherRow = SettingsLayout.row("Launcher", detail: Self.launcherDetail, control: launcherEnabled)
        skinToneRow = SettingsLayout.row("Default skin tone", detail: Self.skinToneDetail, control: emojiSkinTone)
        historyRow = SettingsLayout.row("Launcher history", detail: Self.historyDetail, control: clearLauncherHistory)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8

        launcherEnabled.target = self
        launcherEnabled.action = #selector(launcherEnabledChanged)
        launcherEnabled.setAccessibilityLabel("Enable Launcher")

        emojiSkinTone.addItems(LauncherEmojiSkinTone.allCases.map { ("\($0.previewGlyph)  \($0.title)", $0) })
        emojiSkinTone.target = self
        emojiSkinTone.action = #selector(emojiSkinToneChanged)
        emojiSkinTone.setAccessibilityLabel("Default emoji skin tone")

        clearLauncherHistory.bezelStyle = .rounded
        clearLauncherHistory.target = self
        clearLauncherHistory.action = #selector(clearHistoryClicked)
        clearLauncherHistory.setAccessibilityLabel("Clear Launcher History")

        SettingsLayout.add(SettingsLayout.group([launcherRow, skinToneRow, historyRow]), to: self)
        SettingsLayout.add(conflictSection, to: self)
        SettingsLayout.add(SettingsNote("Everything runs offline on this Mac. Local file search excludes your meetings folder by default and asks before opening Desktop, Documents, or Downloads. Direct emoji insertion and Search Menu Items use \(MysliPermission.accessibility.title) when granted, otherwise emoji copies to the clipboard and Menu Search links to \(Bundle.main.appName) Permissions."), to: self)

        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    static func lazySearchDestinations(
        page: @escaping @MainActor () -> LauncherSettingsView,
        conflictAvailable: @escaping @MainActor () -> Bool
    ) -> [SettingsSearchDestination] {
        [
            .init(item: .init(page: .launcher, title: "Launcher", detail: launcherDetail,
                              keywords: ["spotlight app launch search calculator convert quick open", "files", "file search", "quick look"])) {
                let view = page()
                return .init(view: view.launcherRow, control: view.launcherEnabled)
            },
            .init(item: .init(page: .launcher, title: "Default skin tone", detail: skinToneDetail,
                              keywords: ["emoji skin tone yellow light medium dark"])) {
                let view = page()
                return .init(view: view.skinToneRow, control: view.emojiSkinTone)
            },
            .init(item: .init(page: .launcher, title: "Launcher history", detail: historyDetail,
                              keywords: ["frecency clear reset history usage"])) {
                let view = page()
                return .init(view: view.historyRow, control: view.clearLauncherHistory)
            },
            .init(item: SystemShortcutConflictSpec.spotlight.searchItem, isAvailable: conflictAvailable) {
                let view = page()
                return .init(view: view.conflictSection, control: view.conflictSection.guide.keyboardSettings)
            }
        ]
    }

    /// Reads the saved Launcher preferences without writing defaults.
    func refresh() {
        launcherEnabled.state = settings.launcherEnabled ? .on : .off
        emojiSkinTone.select(representedObject: settings.launcherEmojiSkinTone)
    }

    @objc private func launcherEnabledChanged() {
        onEnabledChanged?(launcherEnabled.state == .on)
    }

    @objc private func emojiSkinToneChanged() {
        if let chosen = emojiSkinTone.selectedItem?.representedObject as? LauncherEmojiSkinTone {
            settings.launcherEmojiSkinTone = chosen
        }
    }

    @objc private func clearHistoryClicked() {
        onClearHistory?()
    }
}
