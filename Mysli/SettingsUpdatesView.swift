import Cocoa

/// The Updates section of the General page.
@MainActor
final class SettingsUpdatesView: NSStackView {
    let checkForUpdates = NSButton(title: "Check Now", target: nil, action: nil)
    let versionStatus = SettingsLayout.label("", size: 11, secondary: true)
    let installUpdates = NSSwitch()
    let move = NSButton(title: "Move…", target: nil, action: nil)
    private let updates: AppUpdating
    private let moveToApplications: (() -> Void)?
    private(set) var searchDestinations: [SettingsSearchDestination] = []

    var controls: [NSView] { (moveToApplications == nil ? [] : [move]) + [checkForUpdates, installUpdates] }

    /// `moveToApplications` is nil while Mysli runs from an Applications folder, where updates work.
    init(updates: AppUpdating, moveToApplications: (() -> Void)? = nil) {
        self.updates = updates
        self.moveToApplications = moveToApplications
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        checkForUpdates.bezelStyle = .rounded
        checkForUpdates.target = self
        checkForUpdates.action = #selector(checkForUpdatesClicked)
        installUpdates.target = self
        installUpdates.action = #selector(installUpdatesChanged)
        move.target = self
        move.action = #selector(moveClicked)
        checkForUpdates.setAccessibilityLabel("Check for updates now")
        move.setAccessibilityLabel("Move \(Bundle.main.appName) to the Applications folder")
        installUpdates.setAccessibilityLabel("Install updates automatically")
        checkForUpdates.isEnabled = updates.isAvailable
        installUpdates.isEnabled = updates.isAvailable
        refreshUpdates()
        func row(_ title: String, detail: String? = nil, secondLine: NSTextField? = nil,
                 control: NSControl, keywords: [String]) -> NSView {
            let view = secondLine.map { SettingsLayout.row(title, secondLine: $0, control: control) }
                ?? SettingsLayout.row(title, detail: detail, control: control)
            let keywords = ((control as? NSButton).map { [$0.title] } ?? []) + keywords
            searchDestinations.append(.init(item: .init(page: .general, title: title, detail: detail ?? "", keywords: keywords),
                                            view: view, control: control))
            return view
        }
        SettingsLayout.add(SettingsLayout.sectionTitle("Updates"), to: self)
        let moveRow = moveToApplications.map { _ in
            row("⚠️ \(Bundle.main.appName) is not in the Applications folder",
                detail: "Updates can fail in this folder. Move \(Bundle.main.appName) to the Applications folder to fix it.",
                control: move, keywords: ["updates fail location install"])
        }
        SettingsLayout.add(SettingsLayout.group([moveRow].compactMap { $0 } + [
            row(updates.versionText, secondLine: versionStatus, control: checkForUpdates,
                keywords: ["updates version upgrade restart"]),
            row("Install updates automatically",
                detail: "\(Bundle.main.appName) checks once a day, downloads updates in the background, and offers Restart to Update. It never restarts by itself.",
                control: installUpdates, keywords: ["updates automatic download"])
        ]), to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refreshUpdates() {
        installUpdates.state = updates.installsAutomatically ? .on : .off
        let appName = Bundle.main.appName
        switch updates.readyUpdate {
        case nil:
            versionStatus.stringValue = ""
            versionStatus.isHidden = true
            checkForUpdates.title = "Check Now"
            checkForUpdates.isEnabled = updates.isAvailable
            checkForUpdates.setAccessibilityLabel("Check for updates now")
        case .ready(let version):
            versionStatus.stringValue = "\(appName) \(version) is ready to install"
            versionStatus.isHidden = false
            checkForUpdates.title = "Restart to Update"
            checkForUpdates.isEnabled = true
            checkForUpdates.setAccessibilityLabel("Restart to update to \(version)")
        case .waitingForIdle(let version):
            versionStatus.stringValue = "Restarting to install \(appName) \(version) when idle"
            versionStatus.isHidden = false
            checkForUpdates.title = "Restarting When Idle…"
            checkForUpdates.isEnabled = false
            checkForUpdates.setAccessibilityLabel("Restarting to update to \(version) when idle")
        }
    }

    @objc private func moveClicked() { moveToApplications?() }

    @objc private func checkForUpdatesClicked() {
        if updates.readyUpdate != nil {
            updates.restartToInstallUpdate()
        } else {
            updates.checkForUpdates()
        }
    }

    @objc private func installUpdatesChanged() {
        updates.installsAutomatically = installUpdates.state == .on
        refreshUpdates()
    }
}
