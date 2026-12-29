import Cocoa

/// The problems behind the status icon's warning mark. The menu gives the details.
struct StatusWarning: OptionSet {
    let rawValue: Int

    static let shortcutsUnavailable = StatusWarning(rawValue: 1 << 0)
    static let accessibilityMissing = StatusWarning(rawValue: 1 << 1)
    static let screenRecordingMissing = StatusWarning(rawValue: 1 << 2)

    init(rawValue: Int) { self.rawValue = rawValue }

    init(health: HotkeyHealth, screenRecordingMissing: Bool) {
        self = []
        if !health.issues.isEmpty { insert(.shortcutsUnavailable) }
        if health.accessibilityMissing { insert(.accessibilityMissing) }
        if screenRecordingMissing { insert(.screenRecordingMissing) }
    }

    fileprivate var names: [String] {
        [(StatusWarning.shortcutsUnavailable, "shortcuts unavailable"),
         (.accessibilityMissing, "\(MysliPermission.accessibility.title) permission missing"),
         (.screenRecordingMissing, "Screen Recording permission missing")]
            .filter { contains($0.0) }.map(\.1)
    }
}

enum RecordingMark {
    case recording
    case paused
}

/// The status item's VoiceOver label and tooltip. They name the app, so that Mysli RC and Mysli
/// differ, and say what the marks on the icon show.
struct StatusItemDescription {
    let accessibilityLabel: String
    let toolTip: String

    init(appName: String, phase: RecorderPhase, dictationListening: Bool, warning: StatusWarning, keepAwakeActive: Bool = false) {
        let spoken = [keepAwakeActive ? "keep awake" : nil, phase.statusDescription,
                      dictationListening ? "dictation listening" : nil].compactMap { $0 }
            + warning.names
        let shown = [keepAwakeActive ? "keep awake" : nil, phase.statusDescription].compactMap { $0 } + warning.names
        accessibilityLabel = ([appName] + spoken).joined(separator: ", ")
        toolTip = shown.isEmpty ? appName : appName + ": " + shown.joined(separator: ", ")
    }
}

/// A window controller with a Find. The Edit menu's Find… item has no target, so the responder
/// chain sends it to the key window, and the item is off for a window without a Find.
@MainActor @objc protocol WindowFinding {
    func showFind(_ sender: Any?)
}

/// A window or panel that handles Launcher key equivalents via the responder chain.
@MainActor @objc protocol LauncherCommandHandling {
    func toggleLauncherActions(_ sender: Any?)
    func runLauncherSecondaryAction(_ sender: Any?)
    func toggleLauncherQuickLook(_ sender: Any?)
}

/// A feature's own group of menu items. `StatusMenu` puts the separator after it, so a section adds only its items.
@MainActor
protocol MenuSection: AnyObject {
    func buildMenuSection(into menu: NSMenu)
    func menuWillOpen()
    /// Called once a second while the menu is open, so keep it cheap.
    func menuTick()
    func menuDidClose()
}

extension MenuSection {
    func menuDidClose() {}
}

@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private(set) var isOpen = false
    var onOpenHome: (() -> Void)?
    var onShowSettings: (() -> Void)?
    var onShowWhatsNew: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onRestartToUpdate: (() -> Void)?
    var onShowLog: (() -> Void)?
    var onAllowPermission: ((MysliPermission) -> Void)?
    var onReportProblem: (() -> Void)?
    var onOpenKeyboardSettings: (() -> Void)?
    var onShowScreenshotShortcuts: (() -> Void)?
    var onShowLauncherShortcuts: (() -> Void)?
    /// Fired every time the menu opens, before it is shown.
    var onMenuWillOpen: (() -> Void)?
    var onMenuDidClose: (() -> Void)?

    private let sections: [MenuSection]
    private var refreshTimer: Timer?
    private var hotkeyWarningItems: [NSMenuItem] = []
    private var renderedHealth: HotkeyHealth?
    private var permissionItems: [NSMenuItem] = []
    private var renderedPermissions: [MysliPermission] = []
    private let whatsNewItem = NSMenuItem(title: "What’s New…", action: #selector(showWhatsNew), keyEquivalent: "")
    private let updateReadyItem = NSMenuItem(title: "", action: #selector(restartToUpdate), keyEquivalent: "")

    init(sections: [MenuSection]) {
        self.sections = sections
        super.init()
        build()
    }

    /// Separate corners let all four marks show at once. Recording and pause have different
    /// shapes, and so do the two warning marks, so no state relies on colour alone. The recording mark covers
    /// the berry in `MenuBarIcon.svg`, so keep the berry inside the mark's rectangle.
    func icon(keepAwakeActive: Bool, recording: RecordingMark?, warning: StatusWarning, dictationListening: Bool = false) -> NSImage {
        guard let base = NSImage(named: "MenuBarIcon") else {
            return NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: Bundle.main.appName) ?? NSImage()
        }
        let size = NSSize(width: 18, height: 18)

        guard keepAwakeActive || recording != nil || !warning.isEmpty || dictationListening else {
            let icon = (base.copy() as? NSImage) ?? base
            icon.size = size
            icon.isTemplate = true
            return icon
        }

        let badged = NSImage(size: size, flipped: false) { rect in
            // The marks keep their colours, so this image is no template, and a template drawn
            // into it stays black. Paint the bowl in the menu bar's text colour instead.
            base.draw(in: rect)
            NSColor.labelColor.set()
            rect.fill(using: .sourceAtop)
            func drawDot(_ dot: NSRect, color: NSColor) {
                let ring = dot.insetBy(dx: -1.5, dy: -1.5)
                NSColor.white.setFill()
                NSBezierPath(ovalIn: ring).fill()
                color.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            if keepAwakeActive {
                drawDot(NSRect(x: rect.maxX - 8, y: rect.minY + 1, width: 7, height: 7), color: .systemBlue)
            }
            if let recording {
                let mark = NSRect(x: rect.maxX - 8, y: rect.maxY - 8, width: 7, height: 7)
                drawDot(mark, color: .systemRed)
                NSColor.white.setFill()
                switch recording {
                case .recording:
                    NSBezierPath(ovalIn: mark.insetBy(dx: 2.25, dy: 2.25)).fill()
                case .paused:
                    let bar = NSRect(x: mark.minX + 2, y: mark.minY + 1.75, width: 1, height: 3.5)
                    NSBezierPath(rect: bar).fill()
                    NSBezierPath(rect: bar.offsetBy(dx: 2, dy: 0)).fill()
                }
            }
            if dictationListening {
                let mark = NSRect(x: rect.minX + 1, y: rect.maxY - 8, width: 6, height: 7)
                NSColor.white.setFill()
                NSBezierPath(roundedRect: mark.insetBy(dx: -1, dy: -1), xRadius: 2, yRadius: 2).fill()
                NSColor.systemIndigo.setFill()
                NSBezierPath(roundedRect: mark, xRadius: 1, yRadius: 1).fill()
            }
            let corner = NSRect(x: rect.minX + 1, y: rect.minY + 1, width: 7, height: 7)
            if warning.contains(.shortcutsUnavailable) {
                drawDot(corner, color: .systemRed)
                NSColor.white.setFill()
                NSBezierPath(rect: NSRect(x: corner.minX + 1.5, y: corner.midY - 1,
                                          width: corner.width - 3, height: 2)).fill()
            } else if !warning.isEmpty {
                let triangle = NSBezierPath()
                triangle.move(to: NSPoint(x: corner.minX, y: corner.minY))
                triangle.line(to: NSPoint(x: corner.maxX, y: corner.minY))
                triangle.line(to: NSPoint(x: corner.midX, y: corner.maxY))
                triangle.close()
                // Half of the stroke lies outside the fill: the same 1.5-point edge as a dot's ring.
                NSColor.white.setStroke()
                triangle.lineWidth = 3
                triangle.lineJoinStyle = .round
                triangle.stroke()
                NSColor.systemOrange.setFill()
                triangle.fill()
            }
            return true
        }
        badged.isTemplate = false
        return badged
    }

    /// One line at the top of the menu for each permission. Nothing shows while the list is empty.
    func showMissingPermissions(_ permissions: [MysliPermission]) {
        guard permissions != renderedPermissions else { return }
        renderedPermissions = permissions
        for item in permissionItems { menu.removeItem(item) }
        permissionItems = []
        guard !permissions.isEmpty else { return }
        let lines = permissions.map { permission in
            let item = NSMenuItem(title: "Allow \(permission.title)…", action: #selector(allowPermission), keyEquivalent: "")
            item.target = self
            item.representedObject = permission
            return item
        }
        permissionItems = [.sectionHeader(title: "Missing Permissions")] + lines + [.separator()]
        for (index, item) in permissionItems.enumerated() { menu.insertItem(item, at: index) }
    }

    @objc private func allowPermission(_ sender: NSMenuItem) {
        guard let permission = sender.representedObject as? MysliPermission else { return }
        onAllowPermission?(permission)
    }

    /// Rebuild warnings so recovery removes only the resolved problems.
    func updateHotkeyHealth(_ health: HotkeyHealth) {
        guard health != renderedHealth else { return }
        renderedHealth = health
        for item in hotkeyWarningItems { menu.removeItem(item) }
        hotkeyWarningItems = []

        func addLine(_ title: String, indented: Bool = false) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.indentationLevel = indented ? 1 : 0
            hotkeyWarningItems.append(item)
        }
        for issue in health.issues {
            switch issue.failure {
            case .systemConflict where issue.shortcut.isScreenshot && issue.isDefaultSystemConflict:
                let item = NSMenuItem(title: "⚠️ \(issue.label) is used by macOS",
                                      action: #selector(showScreenshotShortcuts), keyEquivalent: "")
                item.target = self
                hotkeyWarningItems.append(item)
            case .systemConflict where issue.isDefaultSpotlightConflict:
                let item = NSMenuItem(title: "⚠️ \(issue.label) is used by macOS",
                                      action: #selector(showLauncherShortcuts), keyEquivalent: "")
                item.target = self
                hotkeyWarningItems.append(item)
            case .systemConflict:
                addLine("⚠️ \(issue.label) is used by macOS")
            case .systemLookupFailed:
                addLine("⚠️ \(issue.label) could not be checked")
            case .registrationFailed:
                addLine("⚠️ \(issue.label) could not be registered")
            case .releaseFailed:
                addLine("⚠️ \(issue.label) could not be released")
            }
        }
        let conflicts = health.issues.filter { $0.failure == .systemConflict }
        if !conflicts.isEmpty {
            addLine("Keyboard Settings → Keyboard Shortcuts", indented: true)
            let isDefaultScreenshotConflict: (HotkeyRegistrationIssue) -> Bool = {
                $0.shortcut.isScreenshot && $0.isDefaultSystemConflict
            }
            let isDefaultLauncherConflict: (HotkeyRegistrationIssue) -> Bool = {
                $0.isDefaultSpotlightConflict
            }
            if conflicts.contains(where: isDefaultScreenshotConflict) {
                addLine("In Screenshots, turn off the matching macOS shortcut", indented: true)
            }
            if conflicts.contains(where: isDefaultLauncherConflict) {
                addLine("In Spotlight, turn off the matching macOS shortcut", indented: true)
            }
            if conflicts.contains(where: { !isDefaultScreenshotConflict($0) && !isDefaultLauncherConflict($0) }) {
                addLine("Turn off or change the matching macOS shortcut", indented: true)
            }
            let settings = NSMenuItem(title: "Open Keyboard Settings…", action: #selector(openKeyboardSettings), keyEquivalent: "")
            settings.target = self
            hotkeyWarningItems.append(settings)
        }
        if health.issues.contains(where: { $0.failure != .systemConflict }) {
            addLine("\(Bundle.main.appName) will retry automatically", indented: true)
        }
        guard !hotkeyWarningItems.isEmpty else { return }
        hotkeyWarningItems.append(.separator())
        for (index, item) in hotkeyWarningItems.enumerated() {
            menu.insertItem(item, at: permissionItems.count + index)
        }
    }

    @objc private func openKeyboardSettings() { onOpenKeyboardSettings?() }
    @objc private func showScreenshotShortcuts() { onShowScreenshotShortcuts?() }
    @objc private func showLauncherShortcuts() { onShowLauncherShortcuts?() }

    /// The menu bar while an ordinary window makes Mysli a regular app. Without these items,
    /// Command-W, Command-Q, and copy and paste do nothing in Mysli's windows.
    func applicationMenu() -> NSMenu {
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        let appName = Bundle.main.appName
        let menus: [(title: String, items: [NSMenuItem])] = [
            (appName, [settingsItem(), .separator(),
                       NSMenuItem(title: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")]),
            ("File", [NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")]),
            ("Edit", [NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"), redo, .separator(),
                      NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                      NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                      NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                      NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"), .separator(),
                      NSMenuItem(title: "Find…", action: #selector(WindowFinding.showFind(_:)), keyEquivalent: "f"), .separator(),
                      NSMenuItem(title: "Show Actions",
                                 action: #selector(LauncherCommandHandling.toggleLauncherActions(_:)),
                                 keyEquivalent: "k"),
                      NSMenuItem(title: "Run Secondary Action",
                                 action: #selector(LauncherCommandHandling.runLauncherSecondaryAction(_:)),
                                 keyEquivalent: "\r"),
                      NSMenuItem(title: "Quick Look",
                                 action: #selector(LauncherCommandHandling.toggleLauncherQuickLook(_:)),
                                 keyEquivalent: "y")])
        ]
        let mainMenu = NSMenu()
        for (title, items) in menus {
            let submenu = NSMenu(title: title)
            items.forEach(submenu.addItem)
            mainMenu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
        }
        return mainMenu
    }

    private func settingsItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        item.target = self
        return item
    }

    private func build() {
        for section in sections {
            section.buildMenuSection(into: menu)
            menu.addItem(.separator())
        }

        updateReadyItem.target = self
        updateReadyItem.isHidden = true
        menu.addItem(updateReadyItem)
        menu.addItem(.separator())

        let openHomeItem = NSMenuItem(title: "Open \(Bundle.main.appName)", action: #selector(openHome), keyEquivalent: "")
        openHomeItem.target = self
        menu.addItem(openHomeItem)

        menu.addItem(settingsItem())

        let help = NSMenu(title: "Help")
        whatsNewItem.isHidden = true
        for item in [whatsNewItem,
                     NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: ""),
                     NSMenuItem(title: "Show Log…", action: #selector(showLog), keyEquivalent: ""),
                     NSMenuItem(title: "Report a Problem…", action: #selector(reportProblem), keyEquivalent: "")] {
            item.target = self
            help.addItem(item)
        }
        menu.addItem(withTitle: help.title, action: nil, keyEquivalent: "").submenu = help

        let quitItem = NSMenuItem(title: "Quit \(Bundle.main.appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        menu.delegate = self
        updateSeparators()
        // A section can show or hide an item at any time while the menu is open.
        NotificationCenter.default.addObserver(self, selector: #selector(updateSeparators),
                                               name: NSMenu.didChangeItemNotification, object: menu)
    }

    /// Shows a separator only after a group with a visible item. The last group, with Quit, is always visible.
    @objc private func updateSeparators() {
        var groupIsVisible = false
        for item in menu.items {
            if item.isSeparatorItem {
                if item.isHidden == groupIsVisible { item.isHidden = !groupIsVisible }
                groupIsVisible = false
            } else if !item.isHidden {
                groupIsVisible = true
            }
        }
    }

    @objc private func openHome() { onOpenHome?() }

    func setWhatsNewVisible(_ visible: Bool) { whatsNewItem.isHidden = !visible }
    func showReadyUpdate(_ update: ReadyUpdate?) {
        switch update {
        case nil:
            updateReadyItem.isHidden = true
        case .ready(let version):
            updateReadyItem.title = "Restart to Update (\(version))"
            updateReadyItem.isEnabled = true
            updateReadyItem.isHidden = false
        case .waitingForIdle(let version):
            updateReadyItem.title = "Restarting to Update (\(version)) When Idle…"
            updateReadyItem.isEnabled = false
            updateReadyItem.isHidden = false
        }
        updateSeparators()
    }
    @objc private func restartToUpdate() { onRestartToUpdate?() }
    @objc private func showSettings() { onShowSettings?() }
    @objc private func showWhatsNew() { onShowWhatsNew?() }
    @objc private func checkForUpdates() { onCheckForUpdates?() }
    @objc private func showLog() { onShowLog?() }
    @objc private func reportProblem() { onReportProblem?() }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        onMenuWillOpen?()
        for section in sections { section.menuWillOpen() }
        updateSeparators()
        refreshTimer?.invalidate()
        // .common mode: menu tracking runs the run loop in a mode where
        // default-mode timers do not fire.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func tick() {
        for section in sections { section.menuTick() }
        updateSeparators()
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        refreshTimer?.invalidate()
        refreshTimer = nil
        for section in sections { section.menuDidClose() }
        onMenuDidClose?()
    }
}
