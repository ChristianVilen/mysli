import Cocoa

/// The Updates section of the General page.
@MainActor
final class SettingsUpdatesView: NSStackView {
    let checkForUpdates = NSButton(title: "Check Now", target: nil, action: nil)
    let installUpdates = NSSwitch()
    private let updates: AppUpdating
    private(set) var searchDestinations: [SettingsSearchDestination] = []

    var controls: [NSView] { [checkForUpdates, installUpdates] }

    init(updates: AppUpdating) {
        self.updates = updates
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        checkForUpdates.bezelStyle = .rounded
        checkForUpdates.target = self
        checkForUpdates.action = #selector(checkForUpdatesClicked)
        installUpdates.target = self
        installUpdates.action = #selector(installUpdatesChanged)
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
        SettingsLayout.add(SettingsLayout.group([
            row(updates.versionText, control: checkForUpdates, keywords: ["updates version upgrade"]),
            row("Install updates automatically", detail: "Mysli checks once a day, downloads an update in the background, and installs it the next time you quit Mysli.",
                control: installUpdates, keywords: ["updates automatic download"])
        ]), to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refreshUpdates() {
        installUpdates.state = updates.installsAutomatically ? .on : .off
    }

    @objc private func checkForUpdatesClicked() { updates.checkForUpdates() }

    @objc private func installUpdatesChanged() {
        updates.installsAutomatically = installUpdates.state == .on
        refreshUpdates()
    }
}
