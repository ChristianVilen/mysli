import Cocoa

/// Native AppKit editor for `Settings.meetingAutoLanguages`: shows an ordered list of preferred
/// languages as removable pills (first = highest priority) plus an "Add language…" pull-down menu.
/// Never writes preferences on refresh.
@MainActor
final class MeetingAutoLanguagesView: NSView {
    private let settings: Settings
    private let chipsStack = NSStackView()
    private let emptyLabel = SettingsLayout.label("All languages", size: 12, secondary: true)
    private let addPopUp = NSPopUpButton(frame: .zero, pullsDown: true)

    var onChange: (() -> Void)?

    init(settings: Settings) {
        self.settings = settings
        super.init(frame: .zero)
        build()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refresh() {
        let codes = settings.meetingAutoLanguages
        for view in chipsStack.arrangedSubviews {
            chipsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        emptyLabel.isHidden = !codes.isEmpty
        for (index, code) in codes.enumerated() {
            let title = "\(index + 1). \(WhisperLanguages.displayName(for: code)) ×"
            let button = NSButton(title: title, target: self, action: #selector(removeClicked(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11.5)
            button.identifier = NSUserInterfaceItemIdentifier(code)
            button.toolTip = "Remove \(WhisperLanguages.displayName(for: code)) from preferred languages"
            button.setAccessibilityLabel("Remove \(WhisperLanguages.displayName(for: code))")
            chipsStack.addArrangedSubview(button)
        }
        rebuildAddMenu(excluding: Set(codes))
    }

    private func rebuildAddMenu(excluding selected: Set<String>) {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Add…", action: nil, keyEquivalent: ""))
        for choice in WhisperLanguages.choices where !selected.contains(choice.code) {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = choice.code
            menu.addItem(item)
        }
        addPopUp.menu = menu
        addPopUp.isEnabled = menu.items.count > 1
    }

    private func build() {
        chipsStack.orientation = .horizontal
        chipsStack.spacing = 6
        chipsStack.alignment = .centerY
        chipsStack.detachesHiddenViews = true

        addPopUp.controlSize = .small
        addPopUp.target = self
        addPopUp.action = #selector(languageAdded)
        addPopUp.setAccessibilityLabel("Add preferred language")

        let row = NSStackView(views: [emptyLabel, chipsStack, addPopUp])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @objc private func languageAdded() {
        guard let code = addPopUp.selectedItem?.representedObject as? String else { return }
        var current = settings.meetingAutoLanguages
        current.append(code)
        settings.meetingAutoLanguages = current
        refresh()
        onChange?()
    }

    @objc private func removeClicked(_ sender: NSButton) {
        guard let code = sender.identifier?.rawValue else { return }
        settings.meetingAutoLanguages = settings.meetingAutoLanguages.filter { $0 != code }
        refresh()
        onChange?()
    }
}
