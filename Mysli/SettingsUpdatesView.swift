import Cocoa

/// The Updates section of the General page.
@MainActor
final class SettingsUpdatesView: NSStackView {
    let checkForUpdates = NSButton(title: "Check Now", target: nil, action: nil)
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
        func row(_ title: String, detail: String? = nil, control: NSControl, keywords: [String]) -> NSView {
            let view = SettingsLayout.row(title, detail: detail, control: control)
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
            row(updates.versionText, control: checkForUpdates, keywords: ["updates version upgrade"]),
            row("Install updates automatically", detail: "Mysli checks once a day, downloads an update in the background, and installs it the next time you quit Mysli.",
                control: installUpdates, keywords: ["updates automatic download"])
        ]), to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refreshUpdates() {
        installUpdates.state = updates.installsAutomatically ? .on : .off
    }

    @objc private func moveClicked() { moveToApplications?() }

    @objc private func checkForUpdatesClicked() { updates.checkForUpdates() }

    @objc private func installUpdatesChanged() {
        updates.installsAutomatically = installUpdates.state == .on
        refreshUpdates()
    }
}
