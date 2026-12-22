import Cocoa

struct PermissionActions {
    let accessibility: () -> Void
    let screenRecording: () -> Void
    let microphone: () -> Void
    let calendar: () -> Void
    let notifications: () -> Void
    let keyboardSettings: () -> Void
    var inputMonitoring: () -> Void = {}
    var filesAndFolders: () -> Void = {}

    static let inert = Self(accessibility: {}, screenRecording: {}, microphone: {}, calendar: {}, notifications: {}, keyboardSettings: {})

    /// What an Allow click for `permission` runs, on a permission row and in the menu.
    func allow(_ permission: MysliPermission) {
        switch permission {
        case .accessibility: accessibility()
        case .screenRecording: screenRecording()
        case .microphone: microphone()
        case .calendar: calendar()
        case .notifications: notifications()
        case .inputMonitoring: inputMonitoring()
        case .filesAndFolders: filesAndFolders()
        }
    }
}

final class PermissionRowView: NSView {
    let grantButton = NSButton(title: "Allow", target: nil, action: nil)
    private let statusIcon = NSImageView()
    private let someAppsNote = SettingsLayout.label("Allowed for only some apps. \(Bundle.main.appName) needs your entire Mac.")
    private let name: String
    private let grant: () -> Void
    private var shownStatus: PermissionSnapshot.Status?
    private var pictures: [CALayer] = []
    private let explanationLabel: NSTextField
    var showsExplanation: Bool {
        get { !explanationLabel.isHidden }
        set { explanationLabel.isHidden = !newValue }
    }

    init(title: String, explanation: String, grant: @escaping () -> Void) {
        name = title
        self.grant = grant
        explanationLabel = SettingsLayout.label(explanation, size: 12, secondary: true)
        super.init(frame: .zero)
        let copy = SettingsLayout.stack(spacing: 4)
        let heading = SettingsLayout.label(title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        SettingsLayout.add(heading, to: copy)
        someAppsNote.font = .systemFont(ofSize: 12, weight: .medium)
        someAppsNote.textColor = ReadableColor.text(.systemOrange, onFillAlpha: 0)
        SettingsLayout.add(someAppsNote, to: copy)
        SettingsLayout.add(explanationLabel, to: copy)
        copy.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copy.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        statusIcon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        grantButton.target = self
        grantButton.action = #selector(grantClicked)
        grantButton.bezelStyle = .rounded
        grantButton.controlSize = .small
        grantButton.setContentHuggingPriority(.required, for: .horizontal)
        grantButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        grantButton.widthAnchor.constraint(equalToConstant: 84).isActive = true
        grantButton.setAccessibilityLabel("Allow \(title)")
        let row = NSView()
        for child in [statusIcon, copy, grantButton] {
            child.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(child)
        }
        NSLayoutConstraint.activate([
            statusIcon.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            statusIcon.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            copy.leadingAnchor.constraint(equalTo: statusIcon.trailingAnchor, constant: 12),
            copy.topAnchor.constraint(equalTo: row.topAnchor, constant: 4),
            copy.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -4),
            copy.trailingAnchor.constraint(equalTo: grantButton.leadingAnchor, constant: -16),
            grantButton.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            grantButton.firstBaselineAnchor.constraint(equalTo: heading.firstBaselineAnchor)
        ])
        SettingsLayout.fill(row, in: self)
        setStatus(.missing)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setStatus(_ status: PermissionSnapshot.Status) {
        guard status != shownStatus else { return }
        let becomesAllowed = status == .granted && shownStatus != nil && window?.isVisible == true
            && !isHiddenOrHasHiddenAncestor
        for picture in pictures { picture.removeFromSuperlayer() }
        let oldMark = becomesAllowed ? statusIcon.coveringPicture() : nil
        let oldButton = becomesAllowed ? grantButton.coveringPicture() : nil
        pictures = [oldMark, oldButton].compactMap { $0 }
        shownStatus = status
        let text: String
        let symbol: String
        switch status {
        case .granted:
            symbol = "checkmark.circle.fill"
            statusIcon.contentTintColor = .systemGreen
            text = "Allowed"
        case .someApps:
            symbol = "circle.lefthalf.filled"
            statusIcon.contentTintColor = .systemOrange
            text = "Allowed for only some apps"
        case .denied:
            symbol = "xmark.circle"
            statusIcon.contentTintColor = .systemRed
            text = "Turned off in System Settings"
        case .missing, .notAsked:
            symbol = "minus.circle"
            statusIcon.contentTintColor = .secondaryLabelColor
            text = "Not allowed yet"
        }
        statusIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "\(name): \(text)")
        statusIcon.toolTip = text
        someAppsNote.isHidden = status != .someApps
        grantButton.isEnabled = status != .granted
        grantButton.isHidden = status == .granted
        guard becomesAllowed else { return }
        let still = Motion.isReduced
        let duration = still ? Motion.quick : 0.2
        oldMark?.fadeAway(duration: duration)
        oldButton?.fadeAway(duration: Motion.quick)
        guard let mark = statusIcon.layer else { return }
        mark.animate("opacity", from: 0, duration: duration)
        if !still { mark.animate("transform", from: mark.scaledAboutCenter(0.9, size: mark.bounds.size), duration: duration) }
    }

    @objc private func grantClicked() { grant() }
}

@MainActor
final class PermissionListView: NSView {
    let rows: [(permission: MysliPermission, view: PermissionRowView)]
    /// The separator above each row. The first row has none.
    private let separators: [NSBox?]
    var controls: [NSButton] { rows.filter { !$0.view.isHidden }.map { $0.view.grantButton } }

    /// `inGlass` false leaves out the glass group, for a list on a background that is glass already.
    init(actions: PermissionActions, spacing: CGFloat = 6, inset: CGFloat = SettingsLayout.groupInset, inGlass: Bool = true) {
        rows = MysliPermission.allCases.map { permission in
            (permission, PermissionRowView(title: permission.title, explanation: permission.explanation,
                                           grant: { actions.allow(permission) }))
        }
        separators = rows.indices.map { index in
            guard index > 0 else { return nil }
            let separator = NSBox()
            separator.boxType = .separator
            return separator
        }
        super.init(frame: .zero)
        let stack = SettingsLayout.stack(spacing: spacing)
        for (row, separator) in zip(rows, separators) {
            if let separator { SettingsLayout.add(separator, to: stack) }
            SettingsLayout.add(row.view, to: stack)
        }
        if inGlass {
            let glass = SettingsGlass()
            SettingsLayout.fill(stack, in: glass.content, inset: inset)
            SettingsLayout.fill(glass, in: self)
        } else {
            SettingsLayout.fill(stack, in: self, inset: inset)
        }
        render(.init(accessibility: false, screenRecording: false, microphone: .notDetermined,
                     calendar: .notDetermined, notifications: .notDetermined))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// With `explained`, only that row shows its explanation. With nil, every row does.
    func show(_ permissions: [MysliPermission], explainingOnly explained: MysliPermission? = nil) {
        var shownAbove = false
        for (row, separator) in zip(rows, separators) {
            let shown = permissions.contains(row.permission)
            row.view.isHidden = !shown
            row.view.showsExplanation = explained == nil || explained == row.permission
            separator?.isHidden = !(shown && shownAbove)
            shownAbove = shownAbove || shown
        }
        isHidden = permissions.isEmpty
    }

    func render(_ snapshot: PermissionSnapshot) {
        for row in rows { row.view.setStatus(snapshot.status(for: row.permission)) }
    }
}
