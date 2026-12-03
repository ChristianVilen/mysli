import Cocoa

@MainActor
struct SettingsSearchDestination {
    let item: SettingsSearchItem
    let view: NSView
    var control: NSView?
    /// Gets the focus while `control` is hidden.
    var otherControl: NSView?
    var reveal: (() -> Void)?
    var isAvailable: () -> Bool = { true }
}
