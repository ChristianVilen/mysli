import Cocoa

final class SettingsHelpView: NSStackView {
    let reportBug = NSButton(title: "Report a bug…", target: nil, action: nil)
    let sendFeedback = NSButton(title: "Send feedback…", target: nil, action: nil)
    private let openURL: (URL) -> Void
    private let onReportProblem: () -> Void
    private(set) var searchDestinations: [SettingsSearchDestination] = []

    var controls: [NSView] { [reportBug, sendFeedback] }

    init(openURL: @escaping (URL) -> Void, onReportProblem: @escaping () -> Void) {
        self.openURL = openURL
        self.onReportProblem = onReportProblem
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 16
        SettingsLayout.add(SettingsLayout.page(title: "Help", subtitle: "Report a problem or suggest a way to improve Mysli."), to: self)
        for button in [reportBug, sendFeedback] {
            button.bezelStyle = .rounded
            button.target = self
        }
        reportBug.action = #selector(reportBugClicked)
        sendFeedback.action = #selector(sendFeedbackClicked)
        func row(_ title: String, detail: String? = nil, control: NSButton) -> NSView {
            let view = SettingsLayout.row(title, detail: detail, control: control)
            searchDestinations.append(.init(item: .init(page: .help, title: title, detail: detail ?? "", keywords: [control.title]),
                                            view: view, control: control))
            return view
        }
        SettingsLayout.add(SettingsLayout.group([
            row("Something went wrong", detail: "Tell us what happened and what you expected.", control: reportBug),
            row("Share an idea", detail: "Suggest a feature or tell us what could work better.", control: sendFeedback)
        ]), to: self)
        SettingsLayout.add(SettingsNote("Report a bug opens a report window with recent logs so you can review everything and send it from your mail app. Send feedback opens GitHub in your browser and requires a GitHub account."), to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func reportBugClicked() {
        onReportProblem()
    }

    @objc private func sendFeedbackClicked() {
        openURL(URL(string: "https://github.com/ChristianVilen/mysli/issues/new?labels=enhancement")!)
    }
}
