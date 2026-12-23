import Cocoa

extension NSStatusItem {
    /// Where the button is, in screen coordinates. This can be a place outside the menu bar: on macOS 27.3, an icon
    /// without room there is still `isVisible` with a visible window, but the window is below the screen. An icon that
    /// is not `isVisible` keeps its old frame and a visible window, so all of these checks are necessary.
    var buttonScreenFrame: CGRect? {
        guard isVisible, let button, let window = button.window, window.occlusionState.contains(.visible) else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }
}
