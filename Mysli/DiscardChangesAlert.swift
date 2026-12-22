import Cocoa

/// The question before a sheet closes and loses text that the user changed.
@MainActor
enum DiscardChangesAlert {
    /// Calls `answered` with true when the user chooses Discard.
    typealias Ask = @MainActor (NSWindow, _ lost: String, _ answered: @escaping @MainActor (Bool) -> Void) -> Void

    static func make(lost: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Discard your changes?"
        alert.informativeText = lost
        // NSAlert gives Escape only to a button named Cancel. A button has one key, so Return does nothing here.
        alert.addButton(withTitle: "Keep Editing").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Discard").hasDestructiveAction = true
        return alert
    }

    static func show(on window: NSWindow, lost: String, answered: @escaping @MainActor (Bool) -> Void) {
        make(lost: lost).beginSheetModal(for: window) { answered($0 == .alertSecondButtonReturn) }
    }
}
