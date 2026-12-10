import Cocoa

struct ThumbnailDurationChoice: Equatable {
    let title: String
    let duration: Double

    static let presets: [Self] = [
        Self(title: "3 seconds", duration: 3),
        Self(title: "5 seconds", duration: 5),
        Self(title: "15 seconds", duration: 15),
        Self(title: "Forever", duration: 0)
    ]

    /// The preset choices, plus a custom entry when `current` is a saved value outside `presets`.
    static func choices(including current: Double) -> [Self] {
        guard !presets.contains(where: { $0.duration == current }) else { return presets }
        return presets + [Self(title: "Custom (\(current) seconds)", duration: current)]
    }
}

@MainActor
final class ScreenshotsMenuSection: NSObject, MenuSection {
    private let settings: Settings
    private let onDurationChanged: () -> Void
    let thumbnailDuration = NSMenuItem(title: "Show thumbnail for", action: nil, keyEquivalent: "")

    init(settings: Settings, onDurationChanged: @escaping () -> Void) {
        self.settings = settings
        self.onDurationChanged = onDurationChanged
    }

    func buildMenuSection(into menu: NSMenu) {
        menu.addItem(.toolHeader(.screenshots))
        let choices = NSMenu(title: thumbnailDuration.title)
        thumbnailDuration.submenu = choices
        menu.addItem(thumbnailDuration)
        menu.addItem(.separator())
        showDurations()
    }

    func menuWillOpen() {
        showDurations()
    }

    func menuTick() {}

    private func showDurations() {
        guard let choices = thumbnailDuration.submenu else { return }
        let current = settings.thumbnailDuration
        choices.removeAllItems()
        for option in ThumbnailDurationChoice.choices(including: current) {
            let item = NSMenuItem(title: option.title, action: #selector(chooseDuration), keyEquivalent: "")
            item.target = self
            item.representedObject = option.duration
            item.state = option.duration == current ? .on : .off
            choices.addItem(item)
        }
    }

    @objc private func chooseDuration(_ item: NSMenuItem) {
        guard let duration = item.representedObject as? Double else { return }
        settings.thumbnailDuration = duration
        onDurationChanged()
    }
}
