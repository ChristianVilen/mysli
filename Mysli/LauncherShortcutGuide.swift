import Cocoa

/// The Spotlight rows in macOS Keyboard Settings, in order. `mysli` marks the shortcut that shares keys.
private let keyboardSettingsSpotlight: [(name: String, keys: String, mysli: HotkeyShortcut?)] = [
    ("Show Spotlight search", "⌘Space", .openLauncher),
    ("Show Finder search window", "⌥⌘Space", nil)
]

/// Explains how to free macOS's Spotlight shortcut when it conflicts with Launcher's Command + Space.
/// Mysli never changes macOS keyboard preferences itself.
@MainActor
final class LauncherShortcutGuide: NSStackView {
    static let shortcuts = keyboardSettingsSpotlight.compactMap { $0.mysli }

    let keyboardSettings = NSButton(title: "Open Keyboard Settings…", target: nil, action: nil)
    private(set) var rows: [(shortcut: HotkeyShortcut, status: NSTextField, icon: NSImageView)] = []
    private let allReady = NSStackView()
    private let openKeyboardSettings: () -> Void

    var controls: [NSView] { [keyboardSettings] }

    init(openKeyboardSettings: @escaping () -> Void) {
        self.openKeyboardSettings = openKeyboardSettings
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 12
        keyboardSettings.target = self
        keyboardSettings.action = #selector(keyboardSettingsClicked)
        keyboardSettings.bezelStyle = .rounded
        keyboardSettings.setAccessibilityLabel("Open Keyboard Settings for Spotlight")

        let statusRows = keyboardSettingsSpotlight.compactMap { macOS -> NSView? in
            guard let shortcut = macOS.mysli else { return nil }
            let status = SettingsLayout.label("", size: 12)
            let icon = NSImageView()
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
            rows.append((shortcut, status, icon))
            let name = SettingsLayout.label(macOS.name, size: 12)
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            for view in [icon, status] as [NSView] {
                view.setContentHuggingPriority(.required, for: .horizontal)
                view.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            let keys = SettingsShortcuts.keys([shortcut])
            keys.setContentHuggingPriority(.required, for: .horizontal)
            let row = NSStackView(views: [keys, name, icon, status])
            row.alignment = .centerY
            row.spacing = 10
            row.setCustomSpacing(16, after: name)
            row.setCustomSpacing(6, after: icon)
            row.edgeInsets = NSEdgeInsets(top: 3, left: 0, bottom: 3, right: 0)
            return row
        }

        let readyIcon = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)!)
        readyIcon.contentTintColor = .systemGreen
        allReady.setViews([readyIcon, SettingsLayout.label("macOS no longer uses Command + Space. Mysli can use it now.", size: 12)],
                          in: .leading)
        allReady.spacing = 8
        allReady.alignment = .firstBaseline

        let steps = SettingsLayout.label("""
            1. Click Open Keyboard Settings.
            2. Click the Keyboard Shortcuts… button.
            3. In the list on the left, click Spotlight.
            4. Clear the checkbox for “Show Spotlight search”. The picture shows it.
            5. Click Done.
            """, size: 12)

        for view in [
            SettingsLayout.group(statusRows), allReady, steps, SettingsLayout.trailing(keyboardSettings),
            SpotlightShortcutsPicture(),
            SettingsLayout.label("The row above updates a few seconds after you clear the checkbox. You can also bind a different Launcher shortcut below, or turn Spotlight back on in Keyboard Settings at any time.",
                                 size: 11, secondary: true)
        ] {
            SettingsLayout.add(view, to: self)
        }
        show(conflicts: [])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(conflicts: Set<HotkeyShortcut>) {
        for row in rows {
            let taken = conflicts.contains(row.shortcut)
            row.status.stringValue = taken ? "macOS uses this" : "Ready"
            row.icon.image = NSImage(systemSymbolName: taken ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                                     accessibilityDescription: nil)
            row.icon.contentTintColor = taken ? .systemOrange : .systemGreen
        }
        allReady.isHidden = !conflicts.isDisjoint(with: Self.shortcuts)
    }

    @objc private func keyboardSettingsClicked() { openKeyboardSettings() }
}

/// The "macOS shortcut" section of the Launcher page in Settings. Shows while Launcher is on and
/// macOS owns Command + Space, and stays visible while the Launcher page remains selected so the user
/// sees the status flip to Ready.
@MainActor
final class LauncherShortcutSection: NSStackView {
    private static let title = "macOS Spotlight shortcut"

    let guide: LauncherShortcutGuide
    private var conflicts: Set<HotkeyShortcut> = []
    private var pageWasSelected = false

    var controls: [NSView] { isHidden ? [] : guide.controls }

    var searchDestination: SettingsSearchDestination {
        .init(item: .init(page: .launcher, title: Self.title,
                          detail: "Turn off macOS's Spotlight shortcut so Launcher can use Command + Space.",
                          keywords: ["spotlight command space shortcut conflict keyboard settings"]),
              view: self, control: guide.keyboardSettings, isAvailable: { [weak self] in self?.isHidden == false })
    }

    init(openKeyboardSettings: @escaping () -> Void) {
        guide = LauncherShortcutGuide(openKeyboardSettings: openKeyboardSettings)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        SettingsLayout.add(SettingsLayout.sectionTitle(Self.title), to: self)
        SettingsLayout.add(guide, to: self)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Without `conflicts`, keeps the last set. Returns true when visibility changes.
    func update(conflicts: Set<HotkeyShortcut>?, launcherOn: Bool, pageSelected: Bool) -> Bool {
        if let conflicts {
            self.conflicts = conflicts
            guide.show(conflicts: conflicts)
        }
        let keepShown = pageSelected && pageWasSelected
        pageWasSelected = pageSelected
        let shown = launcherOn && (!self.conflicts.isEmpty || (keepShown && !isHidden))
        guard isHidden == shown else { return false }
        isHidden = !shown
        return true
    }
}

/// Drawn diagram of the Spotlight list in macOS Keyboard Settings, matching `ScreenshotShortcutsPicture`.
final class SpotlightShortcutsPicture: NSView {
    private static let sections = ["Mission Control", "Keyboard", "Input Sources", "Screenshots", "Spotlight", "Services"]

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 196) }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Picture of the Spotlight shortcuts in Keyboard Settings. The checkbox for Show Spotlight search is marked to clear.")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        let sheet = bounds.insetBy(dx: 1, dy: 1)
        let outline = NSBezierPath(roundedRect: sheet, xRadius: 12, yRadius: 12)
        NSColor.windowBackgroundColor.setFill()
        outline.fill()
        let sidebar = NSRect(x: sheet.minX, y: sheet.minY, width: min(150, sheet.width * 0.32), height: sheet.height)
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        sidebar.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: sidebar.maxX, y: sheet.minY, width: 1, height: sheet.height).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        outline.stroke()

        for (index, section) in Self.sections.enumerated() {
            let item = NSRect(x: sidebar.minX + 8, y: sheet.minY + 14 + CGFloat(index) * 26, width: sidebar.width - 16, height: 22)
            let selected = section == "Spotlight"
            if selected {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: item, xRadius: 5, yRadius: 5).fill()
            }
            Self.draw(section, in: item.insetBy(dx: 8, dy: 0), color: selected ? .white : .labelColor,
                      weight: selected ? .semibold : .regular)
        }

        let content = NSRect(x: sidebar.maxX + 12, y: sheet.minY + 12, width: sheet.maxX - sidebar.maxX - 24, height: sheet.height - 24)
        for (index, row) in keyboardSettingsSpotlight.enumerated() {
            let line = NSRect(x: content.minX, y: content.minY + CGFloat(index) * 28, width: content.width, height: 26)
            let marked = row.mysli != nil
            if marked {
                NSColor.systemOrange.withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: line, xRadius: 6, yRadius: 6).fill()
            }
            let box = NSRect(x: line.minX + 7, y: line.midY - 7, width: 14, height: 14)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: box, xRadius: 3.5, yRadius: 3.5).fill()
            let check = NSBezierPath()
            check.move(to: NSPoint(x: box.minX + 3.5, y: box.midY))
            check.line(to: NSPoint(x: box.minX + 6, y: box.maxY - 3.5))
            check.line(to: NSPoint(x: box.maxX - 3, y: box.minY + 3.5))
            check.lineWidth = 1.8
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            NSColor.white.setStroke()
            check.stroke()
            let keys = NSRect(x: line.maxX - 66, y: line.minY, width: 60, height: line.height)
            var titleEnd = keys.minX - 6
            if marked {
                let ring = NSBezierPath(roundedRect: box.insetBy(dx: -3, dy: -3), xRadius: 6, yRadius: 6)
                ring.lineWidth = 2
                NSColor.systemOrange.setStroke()
                ring.stroke()
                let tag = NSRect(x: keys.minX - 44, y: line.midY - 8, width: 38, height: 16)
                NSColor.systemOrange.setFill()
                NSBezierPath(roundedRect: tag, xRadius: 8, yRadius: 8).fill()
                Self.draw("Clear", in: tag, size: 9.5, color: .white, weight: .semibold, alignment: .center)
                titleEnd = tag.minX - 6
            }
            let titleStart = box.maxX + 10
            Self.draw(row.name, in: NSRect(x: titleStart, y: line.minY, width: max(0, titleEnd - titleStart), height: line.height),
                      color: .labelColor)
            Self.draw(row.keys, in: keys, color: .secondaryLabelColor, alignment: .right)
        }

        let done = NSRect(x: sheet.maxX - 70, y: sheet.maxY - 32, width: 58, height: 20)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: done, xRadius: 6, yRadius: 6).fill()
        Self.draw("Done", in: done, color: .white, weight: .medium, alignment: .center)
    }

    private static func draw(_ text: String, in rect: NSRect, size: CGFloat = 10.5, color: NSColor,
                             weight: NSFont.Weight = .regular, alignment: NSTextAlignment = .left) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let height = ceil(font.ascender - font.descender)
        let line = NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        (text as NSString).draw(with: line, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
}
