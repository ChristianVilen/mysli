import Cocoa

@MainActor
struct SettingsSearchDestination {
    let item: SettingsSearchItem
    let isAvailable: () -> Bool
    /// Search calls it only after it showed the page of `item`, so that a row can wait for its page.
    let target: () -> SettingsSearchTarget

    init(item: SettingsSearchItem, isAvailable: @escaping () -> Bool = { true }, target: @escaping () -> SettingsSearchTarget) {
        self.item = item
        self.isAvailable = isAvailable
        self.target = target
    }

    init(item: SettingsSearchItem, view: NSView, control: NSView? = nil, otherControl: NSView? = nil,
         reveal: (() -> Void)? = nil, isAvailable: @escaping () -> Bool = { true }) {
        self.init(item: item, isAvailable: isAvailable) {
            SettingsSearchTarget(view: view, control: control, otherControl: otherControl, reveal: reveal)
        }
    }
}

@MainActor
struct SettingsSearchTarget {
    let view: NSView
    var control: NSView?
    /// Gets the focus while `control` is hidden or off.
    var otherControl: NSView?
    var reveal: (() -> Void)?
}
