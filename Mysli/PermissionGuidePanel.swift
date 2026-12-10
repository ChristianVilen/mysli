import Cocoa

/// The floating panel of the permission guide. `PermissionGuideController` decides what it shows and where.
@MainActor
final class PermissionGuidePanel: FloatingPanel {
    let guideView: PermissionGuideView

    init(actions: PermissionActions, onClose: @escaping () -> Void) {
        guideView = PermissionGuideView(actions: actions, onClose: onClose)
        super.init(contentRect: NSRect(origin: .zero, size: guideView.frame.size))
        // An NSPanel hides when its app deactivates, and Mysli is not the active app while the guide shows.
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        // The guide view reports a drag on the background, and the controller moves the panel.
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        setAccessibilityTitle("Permission guide")
        contentView = guideView
    }
}

/// The content of the permission guide: the app icon to drag, the instruction, and the checklist.
/// It uses no system service, so a preview can show it without the panel.
@MainActor
final class PermissionGuideView: PanelDragView {
    private enum Layout {
        static let width: CGFloat = 360
        static let inset: CGFloat = 20
        static let closeInset: CGFloat = 10
        static let cornerRadius: CGFloat = 20
        // Room for the glow of the icon, so that the panel edge does not cut it and it stays off the text.
        static let aboveIcon: CGFloat = 28
        static let belowIcon: CGFloat = 22
        static let belowText: CGFloat = 18
        static let initialHeight: CGFloat = 320
    }

    private let list: PermissionListView
    private let appName: String
    private let icon: PermissionGuideIconView
    private let headline = SettingsLayout.label("")
    private let detail = SettingsLayout.label("", size: 12, secondary: true)
    private let background = SettingsGlass(radius: Layout.cornerRadius)
    private let onClose: () -> Void
    private var displayObserver: NSObjectProtocol?

    init(actions: PermissionActions, onClose: @escaping () -> Void) {
        list = PermissionListView(actions: actions, inset: 0, inGlass: false)
        let appName = Bundle.main.appName
        self.appName = appName
        icon = PermissionGuideIconView(appURL: Bundle.main.bundleURL, appName: appName)
        self.onClose = onClose
        super.init(frame: NSRect(x: 0, y: 0, width: Layout.width, height: Layout.initialHeight))
        buildContent()
        displayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.background.apply(.current)
                self?.icon.updateGlow()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        if let displayObserver { NSWorkspace.shared.notificationCenter.removeObserver(displayObserver) }
    }

    func show(_ guide: PermissionGuide) {
        list.show(guide.shown)
        headline.stringValue = guide.instruction?.headline(appName: appName) ?? ""
        let detailText = guide.instruction?.detail(appName: appName)
        detail.stringValue = detailText ?? ""
        detail.isHidden = detailText == nil
        icon.isHidden = !guide.canDrag
        icon.isDragEnabled = guide.canDrag
    }

    func render(_ snapshot: PermissionSnapshot) {
        list.render(snapshot)
    }

    /// The size for what the guide shows now.
    func measuredSize() -> NSSize {
        // A wrapping label measures its height at the width it got in the last layout.
        layoutSubtreeIfNeeded()
        return fittingSize
    }

    /// Labels and image views are controls too, but only an editable one keeps its press.
    override func keepsItsOwnPress(_ view: NSView) -> Bool {
        switch view {
        case is PermissionGuideIconView: true
        case let field as NSTextField: field.isEditable
        case let image as NSImageView: image.isEditable
        case is NSControl: true
        default: false
        }
    }

    private func buildContent() {
        let symbol = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close permission guide")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
        let close = NSButton(image: symbol ?? NSImage(), target: self, action: #selector(closeClicked))
        close.isBordered = false
        close.contentTintColor = .secondaryLabelColor
        close.toolTip = "Close"
        close.setAccessibilityLabel("Close permission guide")

        headline.font = .systemFont(ofSize: 15, weight: .semibold)
        headline.alignment = .center
        detail.alignment = .center
        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .centerX
        text.spacing = 4
        SettingsLayout.add(headline, to: text)
        SettingsLayout.add(detail, to: text)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.addArrangedSubview(icon)
        SettingsLayout.add(text, to: stack)
        SettingsLayout.add(list, to: stack)
        stack.setCustomSpacing(Layout.belowIcon, after: icon)
        stack.setCustomSpacing(Layout.belowText, after: text)

        let content = background.content
        for view in [stack, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        SettingsLayout.fill(background, in: self)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Layout.width),
            close.topAnchor.constraint(equalTo: content.topAnchor, constant: Layout.closeInset),
            close.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Layout.closeInset),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: Layout.aboveIcon),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Layout.inset),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Layout.inset),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Layout.inset)
        ])
    }

    @objc private func closeClicked() { onClose() }
}

private extension PermissionGuide.Instruction {
    func headline(appName: String) -> String {
        switch self {
        case .dragIntoList: "Drag this icon into the list in System Settings"
        case .switchOn: "Set the \(appName) switch on in System Settings"
        case .notifications: "Allow notifications for \(appName) in System Settings"
        }
    }

    func detail(appName: String) -> String? {
        switch self {
        case .dragIntoList:
            "If \(appName) is already in the list, set its switch on. You can also click + and select \(appName)."
        case .switchOn: nil
        case .notifications:
            "Select \(appName) in the Notifications list and turn on Allow notifications."
        }
    }
}
