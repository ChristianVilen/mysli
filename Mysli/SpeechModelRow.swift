import Cocoa

/// The optional download of the speech models on the AI step of onboarding. Only a click on its button starts one.
@MainActor
final class SpeechModelRow: NSStackView {
    let downloadButton = NSButton(title: "Download Now", target: nil, action: nil)
    /// Runs after the state changes, when the button can come or go.
    var onChange: (() -> Void)?
    private let detail = SettingsLayout.label("", size: 11, secondary: true)
    private let statusIcon = NSImageView()
    private let progress = NSProgressIndicator()
    private let models: any SpeechModelDownloading
    private var needs = SpeechModelNeeds(meetingLocale: nil, dictation: false)

    var controls: [NSView] { downloadButton.isHidden ? [] : [downloadButton] }

    init(models: any SpeechModelDownloading) {
        self.models = models
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        downloadButton.target = self
        downloadButton.action = #selector(downloadClicked)
        downloadButton.bezelStyle = .rounded
        downloadButton.setAccessibilityLabel("Download the speech models now")
        statusIcon.imageScaling = .scaleProportionallyDown
        statusIcon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        progress.style = .bar
        progress.isIndeterminate = true
        progress.setAccessibilityLabel("Downloading the speech models")
        let control = NSStackView(views: [statusIcon, downloadButton])
        control.spacing = 8
        let row = SettingsLayout.row("Status", secondLine: detail, control: control)
        let content = SettingsLayout.stack(spacing: 8)
        SettingsLayout.add(row, to: content)
        SettingsLayout.add(progress, to: content)
        SettingsLayout.add(SettingsLayout.sectionTitle("Speech models"), to: self)
        SettingsLayout.add(SettingsLayout.group([content]), to: self)
        models.onChange = { [weak self] in
            self?.render()
            self?.onChange?()
        }
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Looks again at what `needs` lacks. Downloads nothing.
    func check(_ needs: SpeechModelNeeds) {
        self.needs = needs
        models.check(needs)
        render()
    }

    private func render() {
        let state = models.state
        detail.stringValue = switch state {
        case .checking: "Mysli is checking which speech models are on this Mac."
        case .missing: "Mysli downloads the speech models the first time you need them. Download them now to have them ready. You can continue setup while they download."
        case .downloading: "Downloading the speech models. You can continue and finish setup. The download goes on after setup closes."
        case .ready: "Speech models are ready."
        case .failed(let message): "The download did not finish. \(message)"
        case .unsupported(let message): "\(message) Go back to choose another meeting language."
        }
        downloadButton.title = if case .failed = state { "Try Again" } else { "Download Now" }
        downloadButton.isHidden = switch state {
        case .missing, .failed: false
        case .checking, .downloading, .ready, .unsupported: true
        }
        let symbol: (name: String, color: NSColor, description: String)? = switch state {
        case .ready: ("checkmark.circle.fill", .systemGreen, "Ready")
        case .failed: ("exclamationmark.triangle.fill", .systemOrange, "Failed")
        case .unsupported: ("exclamationmark.triangle.fill", .systemOrange, "Not supported")
        case .checking, .missing, .downloading: nil
        }
        statusIcon.image = symbol.flatMap { NSImage(systemSymbolName: $0.name, accessibilityDescription: $0.description) }
        statusIcon.contentTintColor = symbol?.color
        statusIcon.isHidden = symbol == nil
        progress.isHidden = state != .downloading
        if state == .downloading { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    }

    @objc private func downloadClicked() { models.download(needs) }
}
