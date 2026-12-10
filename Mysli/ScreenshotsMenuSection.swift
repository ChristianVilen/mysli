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

    static func customTitle(for duration: Double) -> String {
        "Custom (\(duration) seconds)"
    }
}

@MainActor
final class ScreenshotsMenuSection: NSObject, MenuSection {
    private let settings: Settings
    private let onDurationChanged: () -> Void
    let thumbnailDuration = NSMenuItem(title: "Show thumbnail for", action: nil, keyEquivalent: "")

    init(settings: Settings, onDurationChanged: @escaping () -> Void = {}) {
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
        var options = ThumbnailDurationChoice.presets
        if !options.contains(where: { $0.duration == current }) {
            options.append(ThumbnailDurationChoice(title: ThumbnailDurationChoice.customTitle(for: current),
                                                   duration: current))
        }
        choices.removeAllItems()
        for option in options {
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
