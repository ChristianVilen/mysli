import Cocoa

final class SettingsHelpView: NSStackView {
    let reportBug = NSButton(title: "Report a bug…", target: nil, action: nil)
    let sendFeedback = NSButton(title: "Send feedback…", target: nil, action: nil)
    let restartSetup = NSButton(title: "Show Setup Again", target: nil, action: nil)
    let checkForUpdates = NSButton(title: "Check Now", target: nil, action: nil)
    let installUpdates = NSSwitch()
    private let openURL: (URL) -> Void
    private let updates: AppUpdating
    private(set) var searchDestinations: [SettingsSearchDestination] = []
    var onRestartSetup: (() -> Void)?

    var controls: [NSView] { [reportBug, sendFeedback, restartSetup, checkForUpdates, installUpdates] }

    init(openURL: @escaping (URL) -> Void, updates: AppUpdating) {
        self.openURL = openURL
        self.updates = updates
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 16
        SettingsLayout.add(SettingsLayout.page(title: "Help", subtitle: "Report a problem or suggest a way to improve Mysli."), to: self)
        for button in [reportBug, sendFeedback, restartSetup, checkForUpdates] {
            button.bezelStyle = .rounded
            button.target = self
        }
        reportBug.action = #selector(reportBugClicked)
        sendFeedback.action = #selector(sendFeedbackClicked)
        restartSetup.action = #selector(restartSetupClicked)
        checkForUpdates.action = #selector(checkForUpdatesClicked)
        installUpdates.target = self
        installUpdates.action = #selector(installUpdatesChanged)
        installUpdates.setAccessibilityLabel("Install updates automatically")
        checkForUpdates.isEnabled = updates.isAvailable
        installUpdates.isEnabled = updates.isAvailable
        refreshUpdates()
        func row(_ title: String, detail: String? = nil, control: NSControl, keywords: [String] = []) -> NSView {
            let view = SettingsLayout.row(title, detail: detail, control: control)
            let keywords = ((control as? NSButton).map { [$0.title] } ?? []) + keywords
            searchDestinations.append(.init(item: .init(page: .help, title: title, detail: detail ?? "", keywords: keywords),
                                            view: view, control: control))
            return view
        }
        SettingsLayout.add(SettingsLayout.group([
            row("Something went wrong", detail: "Tell us what happened and what you expected.", control: reportBug),
            row("Share an idea", detail: "Suggest a feature or tell us what could work better.", control: sendFeedback)
        ]), to: self)
        SettingsLayout.add(SettingsNote("These buttons open GitHub in your browser. You can review your message before you send it. A GitHub account is required."), to: self)
        SettingsLayout.add(SettingsLayout.group([
            row("Setup guide", detail: "Go through the first-launch setup again. Your settings stay as they are until you change them.", control: restartSetup)
        ]), to: self)
        SettingsLayout.add(SettingsLayout.sectionTitle("Updates"), to: self)
        SettingsLayout.add(SettingsLayout.group([
            row(updates.versionText, control: checkForUpdates, keywords: ["updates version upgrade"]),
            row("Install updates automatically", detail: "Mysli checks once a day, downloads an update in the background, and installs it the next time you quit Mysli.",
                control: installUpdates, keywords: ["updates automatic download"])
        ]), to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows the saved choice. Sparkle's own update window can also change it.
    func refreshUpdates() {
        installUpdates.state = updates.installsAutomatically ? .on : .off
    }

    @objc private func checkForUpdatesClicked() { updates.checkForUpdates() }

    @objc private func installUpdatesChanged() {
        updates.installsAutomatically = installUpdates.state == .on
        refreshUpdates()
    }

    @objc private func reportBugClicked() {
        openURL(URL(string: "https://github.com/ChristianVilen/mysli/issues/new?labels=bug")!)
    }

    @objc private func restartSetupClicked() { onRestartSetup?() }

    @objc private func sendFeedbackClicked() {
        openURL(URL(string: "https://github.com/ChristianVilen/mysli/issues/new?labels=enhancement")!)
    }
}
