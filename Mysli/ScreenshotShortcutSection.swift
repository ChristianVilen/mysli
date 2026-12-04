import Cocoa

/// The "macOS shortcuts" section of the Screenshots page in Settings. It shows while Screenshots is on
/// and macOS uses one of its shortcuts. While its page stays selected, it also stays after the last
/// conflict ends, so that the user sees every row become Ready.
@MainActor
final class ScreenshotShortcutSection: NSStackView {
    private static let title = "macOS shortcuts"

    let guide: ScreenshotShortcutGuide
    private var conflicts: Set<HotkeyShortcut> = []
    private var pageWasSelected = false

    var controls: [NSView] { isHidden ? [] : guide.controls }

    var searchDestination: SettingsSearchDestination {
        .init(item: .init(page: .screenshots, title: Self.title, detail: "Turn off the macOS screenshot shortcuts that Mysli uses.",
                          keywords: ["screenshot shortcuts keyboard conflict system settings"]),
              view: self, control: guide.keyboardSettings, isAvailable: { [weak self] in self?.isHidden == false })
    }

    init(openKeyboardSettings: @escaping () -> Void) {
        guide = ScreenshotShortcutGuide(openKeyboardSettings: openKeyboardSettings)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        SettingsLayout.add(SettingsLayout.sectionTitle(Self.title), to: self)
        SettingsLayout.add(guide, to: self)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Without `conflicts`, it keeps the last ones. Returns true when the section came or went.
    func update(conflicts: Set<HotkeyShortcut>?, screenshotsOn: Bool, pageSelected: Bool) -> Bool {
        if let conflicts {
            self.conflicts = conflicts
            guide.show(conflicts: conflicts)
        }
        let keepShown = pageSelected && pageWasSelected
        pageWasSelected = pageSelected
        let shown = screenshotsOn && (!self.conflicts.isEmpty || keepShown && !isHidden)
        guard isHidden == shown else { return false }
        isHidden = !shown
        return true
    }
}
