import Cocoa

/// Data describing one macOS Keyboard Settings shortcut section that can conflict with Mysli.
/// Owns the sidebar rows, shortcut rows, steps, footer note, and Settings search metadata so
/// `SystemShortcutConflictGuide`, `SystemShortcutConflictSection`, and Settings search share one source of truth.
struct SystemShortcutConflictSpec {
    struct Row {
        let name: String
        let keys: String
        let mysli: HotkeyShortcut?
    }

    let sectionTitle: String
    let sidebarSections: [String]
    let selectedSection: String
    let rows: [Row]
    let allReadyText: String
    let stepsText: String
    let footerNote: String
    let buttonAccessibilityLabel: String?
    let pictureName: String
    let pictureRowSpacing: CGFloat
    let pictureKeysWidth: CGFloat
    let searchItem: SettingsSearchItem

    var shortcuts: [HotkeyShortcut] { rows.compactMap(\.mysli) }

    static let screenshots = SystemShortcutConflictSpec(
        sectionTitle: "macOS shortcuts",
        sidebarSections: ["Mission Control", "Keyboard", "Input Sources", "Screenshots", "Presenter Overlay", "Services"],
        selectedSection: "Screenshots",
        rows: [
            Row(name: "Save picture of screen as a file", keys: "⇧⌘3", mysli: .captureFullScreen),
            Row(name: "Copy picture of screen to the clipboard", keys: "⌃⇧⌘3", mysli: nil),
            Row(name: "Save picture of selected area as a file", keys: "⇧⌘4", mysli: .captureArea),
            Row(name: "Copy picture of selected area to the clipboard", keys: "⌃⇧⌘4", mysli: nil),
            Row(name: "Screenshot and recording options", keys: "⇧⌘5", mysli: nil)
        ],
        allReadyText: "macOS no longer uses these shortcuts. Mysli can use them now.",
        stepsText: """
            1. Click Open Keyboard Settings.
            2. Click the Keyboard Shortcuts… button.
            3. In the list on the left, click Screenshots.
            4. Clear the checkbox of each shortcut that macOS uses. The picture marks the ones that are on now.
            5. Click Done.
            """,
        footerNote: "The rows above change a few seconds after you clear a checkbox. If you quit Mysli, turn these shortcuts on again to use the macOS screenshot tool.",
        buttonAccessibilityLabel: nil,
        pictureName: "Picture of the Screenshots shortcuts in Keyboard Settings.",
        pictureRowSpacing: 26,
        pictureKeysWidth: 44,
        searchItem: SettingsSearchItem(
            page: .screenshots,
            title: "macOS shortcuts",
            detail: "Turn off the macOS screenshot shortcuts that Mysli uses.",
            keywords: ["screenshot shortcuts keyboard conflict system settings"]
        )
    )

    static let spotlight = SystemShortcutConflictSpec(
        sectionTitle: "macOS Spotlight shortcut",
        sidebarSections: ["Mission Control", "Keyboard", "Input Sources", "Screenshots", "Spotlight", "Services"],
        selectedSection: "Spotlight",
        rows: [
            Row(name: "Show Spotlight search", keys: "⌘Space", mysli: .openLauncher),
            Row(name: "Show Finder search window", keys: "⌥⌘Space", mysli: nil)
        ],
        allReadyText: "macOS no longer uses Command + Space. Mysli can use it now.",
        stepsText: """
            1. Click Open Keyboard Settings.
            2. Click the Keyboard Shortcuts… button.
            3. In the list on the left, click Spotlight.
            4. Clear the checkbox for “Show Spotlight search”. The picture marks it while it is on.
            5. Click Done.
            """,
        footerNote: "The row above updates a few seconds after you clear the checkbox. You can also bind a different Launcher shortcut below, or turn Spotlight back on in Keyboard Settings at any time.",
        buttonAccessibilityLabel: "Open Keyboard Settings for Spotlight",
        pictureName: "Picture of the Spotlight shortcuts in Keyboard Settings.",
        pictureRowSpacing: 28,
        pictureKeysWidth: 60,
        searchItem: SettingsSearchItem(
            page: .launcher,
            title: "macOS Spotlight shortcut",
            detail: "Turn off macOS's Spotlight shortcut so Launcher can use Command + Space.",
            keywords: ["spotlight command space shortcut conflict keyboard settings"]
        )
    )
}

/// How to turn off macOS shortcuts that Mysli also uses, with one live row per conflicting shortcut.
/// Mysli never changes macOS keyboard preferences itself.
@MainActor
final class SystemShortcutConflictGuide: NSStackView {
    let spec: SystemShortcutConflictSpec
    let keyboardSettings = NSButton(title: "Open Keyboard Settings…", target: nil, action: nil)
    private(set) var rows: [(shortcut: HotkeyShortcut, status: NSTextField, icon: NSImageView)] = []
    let picture: KeyboardSettingsShortcutsPicture
    private let allReady = NSStackView()
    private let openKeyboardSettings: () -> Void

    var controls: [NSView] { [keyboardSettings] }

    init(spec: SystemShortcutConflictSpec, openKeyboardSettings: @escaping () -> Void) {
        self.spec = spec
        self.openKeyboardSettings = openKeyboardSettings
        picture = KeyboardSettingsShortcutsPicture(spec: spec)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 12
        keyboardSettings.target = self
        keyboardSettings.action = #selector(keyboardSettingsClicked)
        keyboardSettings.bezelStyle = .rounded
        if let label = spec.buttonAccessibilityLabel {
            keyboardSettings.setAccessibilityLabel(label)
        }
        let statusRows = spec.rows.compactMap { macOS -> NSView? in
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
        allReady.setViews([readyIcon, SettingsLayout.label(spec.allReadyText, size: 12)], in: .leading)
        allReady.spacing = 8
        allReady.alignment = .firstBaseline
        let steps = SettingsLayout.label(spec.stepsText, size: 12)
        for view in [
            SettingsLayout.group(statusRows), allReady, steps, SettingsLayout.trailing(keyboardSettings),
            picture,
            SettingsLayout.label(spec.footerNote, size: 11, secondary: true)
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
        picture.conflicts = conflicts
        allReady.isHidden = !conflicts.isDisjoint(with: spec.shortcuts)
    }

    @objc private func keyboardSettingsClicked() { openKeyboardSettings() }
}

/// Inline Settings section showing a `SystemShortcutConflictGuide`. It shows while its tool is on
/// and macOS uses a conflicting shortcut, and stays visible while its page stays selected after the
/// conflict clears so the user sees every row turn Ready.
@MainActor
final class SystemShortcutConflictSection: NSView {
    let spec: SystemShortcutConflictSpec
    let guide: SystemShortcutConflictGuide
    private var conflicts: Set<HotkeyShortcut> = []
    private var pageWasSelected = false

    var controls: [NSView] { isHidden ? [] : guide.controls }

    init(spec: SystemShortcutConflictSpec, openKeyboardSettings: @escaping () -> Void) {
        self.spec = spec
        guide = SystemShortcutConflictGuide(spec: spec, openKeyboardSettings: openKeyboardSettings)
        super.init(frame: .zero)
        let stack = SettingsLayout.stack(spacing: 8)
        SettingsLayout.add(SettingsLayout.sectionTitle(spec.sectionTitle), to: stack)
        SettingsLayout.add(guide, to: stack)
        SettingsLayout.fill(stack, in: self)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Without `conflicts`, keeps the last set. Returns true when visibility changes.
    func update(conflicts: Set<HotkeyShortcut>?, toolOn: Bool, pageSelected: Bool) -> Bool {
        if let conflicts {
            self.conflicts = conflicts
            guide.show(conflicts: conflicts)
        }
        let keepShown = pageSelected && pageWasSelected
        pageWasSelected = pageSelected
        let shown = toolOn && (!self.conflicts.isEmpty || (keepShown && !isHidden))
        guard isHidden == shown else { return false }
        isHidden = !shown
        return true
    }
}

/// Drawn diagram of a Keyboard Shortcuts pane in macOS System Settings with conflicting checkboxes
/// highlighted. System colours follow light and dark mode; VoiceOver reads it as one picture.
final class KeyboardSettingsShortcutsPicture: NSView {
    private let spec: SystemShortcutConflictSpec
    /// The shortcuts that macOS uses now. Only their rows show a checkbox, because Mysli does not know the state
    /// of the others.
    var conflicts: Set<HotkeyShortcut> = [] {
        didSet {
            let names = markedRows.map(\.name)
            setAccessibilityLabel(([spec.pictureName] + names.map { "The checkbox of \($0) is marked to clear." })
                .joined(separator: " "))
            needsDisplay = true
        }
    }
    var markedRows: [SystemShortcutConflictSpec.Row] {
        spec.rows.filter { $0.mysli.map(conflicts.contains) ?? false }
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 196) }

    init(spec: SystemShortcutConflictSpec) {
        self.spec = spec
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(spec.pictureName)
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

        for (index, section) in spec.sidebarSections.enumerated() {
            let item = NSRect(x: sidebar.minX + 8, y: sheet.minY + 14 + CGFloat(index) * 26, width: sidebar.width - 16, height: 22)
            let selected = section == spec.selectedSection
            if selected {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: item, xRadius: 5, yRadius: 5).fill()
            }
            Self.draw(section, in: item.insetBy(dx: 8, dy: 0), color: selected ? .white : .labelColor,
                      weight: selected ? .semibold : .regular)
        }

        let content = NSRect(x: sidebar.maxX + 12, y: sheet.minY + 12, width: sheet.maxX - sidebar.maxX - 24, height: sheet.height - 24)
        for (index, row) in spec.rows.enumerated() {
            let line = NSRect(x: content.minX, y: content.minY + CGFloat(index) * spec.pictureRowSpacing,
                              width: content.width, height: 26)
            let marked = row.mysli.map(conflicts.contains) ?? false
            let box = NSRect(x: line.minX + 7, y: line.midY - 7, width: 14, height: 14)
            let keys = NSRect(x: line.maxX - (spec.pictureKeysWidth + 6), y: line.minY,
                              width: spec.pictureKeysWidth, height: line.height)
            var titleEnd = keys.minX - 6
            if marked {
                NSColor.systemOrange.withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: line, xRadius: 6, yRadius: 6).fill()
                Self.drawCheckedBox(box)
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
                      color: marked ? .labelColor : .tertiaryLabelColor)
            Self.draw(row.keys, in: keys, color: marked ? .secondaryLabelColor : .tertiaryLabelColor, alignment: .right)
        }

        let done = NSRect(x: sheet.maxX - 70, y: sheet.maxY - 32, width: 58, height: 20)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: done, xRadius: 6, yRadius: 6).fill()
        Self.draw("Done", in: done, color: .white, weight: .medium, alignment: .center)
    }

    private static func drawCheckedBox(_ box: NSRect) {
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
