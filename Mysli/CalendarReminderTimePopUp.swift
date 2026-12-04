import Cocoa

/// How long before an event the calendar reminder comes. The Meetings page and setup each make one. It
/// saves nothing itself: `onChoose` gets the user's choice, so that its owner saves it and runs the effects.
@MainActor
final class CalendarReminderTimePopUp: NSPopUpButton {
    var onChoose: ((Int) -> Void)?

    /// The lead time in minutes. A value that is not in the list gets its own item.
    var minutes: Int {
        get { selectedItem?.representedObject as? Int ?? 0 }
        set {
            if !itemArray.contains(where: { $0.representedObject as? Int == newValue }) {
                addItem(withTitle: "\(newValue) minutes before")
                lastItem?.representedObject = newValue
            }
            select(itemArray.first { $0.representedObject as? Int == newValue })
        }
    }

    init() {
        super.init(frame: .zero, pullsDown: false)
        for minutes in [0, 1, 2, 5] {
            addItem(withTitle: minutes == 0 ? "At start" : "\(minutes) \(minutes == 1 ? "minute" : "minutes") before")
            lastItem?.representedObject = minutes
        }
        target = self
        action = #selector(chosen)
        setAccessibilityLabel("Remind me")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func chosen() { onChoose?(minutes) }
}
