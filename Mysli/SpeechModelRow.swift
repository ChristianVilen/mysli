import Cocoa

/// The state of the speech models, which download by themselves. Setup shows it on the AI step. The AI
/// page of Settings also shows what the models take on disk, with Remove.
@MainActor
final class SpeechModelRow: NSStackView {
    enum Place { case setup, settings }

    let tryAgainButton = NSButton(title: "Try Again", target: nil, action: nil)
    let removeButton = NSButton(title: "Remove", target: nil, action: nil)
    /// Runs after a change, when a button can come or go.
    var onChange: (() -> Void)?
    private(set) var searchDestinations: [SettingsSearchDestination] = []
    private let place: Place
    private let detail = SettingsLayout.label("", size: 11, secondary: true)
    private let size = NSTextField(labelWithString: "")
    private let statusIcon = NSImageView()
    private let progress = NSProgressIndicator()
    private let tryAgainLine: NSView
    private let models: any SpeechModelDownloading

    var controls: [NSView] {
        (tryAgainLine.isHidden ? [] : [tryAgainButton]) + (place == .settings && removeButton.isEnabled ? [removeButton] : [])
    }

    init(models: any SpeechModelDownloading, place: Place) {
        self.models = models
        self.place = place
        tryAgainButton.controlSize = .small
        // On its own line, because a hidden button in a row keeps a frame outside a narrow window.
        tryAgainLine = SettingsLayout.trailing(tryAgainButton)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        for (button, action, label) in [(tryAgainButton, #selector(tryAgainClicked), "Try the speech model download again"),
                                        (removeButton, #selector(removeClicked), "Remove the speech models that no tool needs")] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.setAccessibilityLabel(label)
        }
        statusIcon.imageScaling = .scaleProportionallyDown
        statusIcon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        progress.style = .bar
        progress.isIndeterminate = true
        progress.setAccessibilityLabel("Downloading the speech models")
        let status = SettingsLayout.row("Status", secondLine: detail, control: statusIcon)
        let content = SettingsLayout.stack(spacing: 8)
        for view in [status, tryAgainLine, progress] { SettingsLayout.add(view, to: content) }
        var rows: [NSView] = [content]
        if place == .settings {
            size.setAccessibilityLabel("Speech models on this Mac")
            let disk = SettingsLayout.row("On this Mac", value: size, control: removeButton)
            rows.append(disk)
            searchDestinations = [
                .init(item: .init(page: .ai, title: "Speech models", keywords: ["whisper speaker model download transcription dictation"]),
                      view: status),
                .init(item: .init(page: .ai, title: "Remove speech models", keywords: ["delete disk space storage size whisper"]),
                      view: disk, control: removeButton)
            ]
        }
        SettingsLayout.add(SettingsLayout.sectionTitle("Speech models"), to: self)
        SettingsLayout.add(SettingsLayout.group(rows), to: self)
        if place == .settings {
            SettingsLayout.add(SettingsNote("Remove deletes the speech models that no tool that is on needs. When you turn on a tool that needs one, Mysli downloads it again."), to: self)
        }
        models.addObserver { [weak self] in
            self?.render()
            self?.onChange?()
        }
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Looks again at the models. Downloads only what the download rule says.
    func check() {
        models.check()
        render()
    }

    func render() {
        let state = models.state
        var text = switch state {
        case .checking: "Mysli is checking which speech models are on this Mac."
        case .notNeeded: "No tool that is on needs speech models."
        case .missing: "Mysli downloads the speech models after you choose your tools."
        case .downloading(let bytes):
            "Mysli is downloading the speech models\(bytes > 0 ? " (about \(Self.size(bytes)))" : "") in the background."
                + (place == .setup ? " You can continue." : "")
        case .ready: "Speech models are ready."
        case .failed(let message): "The download did not finish. \(message)"
        case .unsupported(let message):
            "\(message) \(place == .setup ? "Go back to choose another meeting language." : "Choose another language on the Meetings page.")"
        }
        if let failure = models.removeFailure { text += " Mysli could not remove a model. \(failure)" }
        detail.stringValue = text
        tryAgainLine.isHidden = if case .failed = state { false } else { true }
        let symbol: (name: String, color: NSColor, description: String)? = switch state {
        case .ready: ("checkmark.circle.fill", .systemGreen, "Ready")
        case .failed: ("exclamationmark.triangle.fill", .systemOrange, "Failed")
        case .unsupported: ("exclamationmark.triangle.fill", .systemOrange, "Not supported")
        case .checking, .notNeeded, .missing, .downloading: nil
        }
        statusIcon.image = symbol.flatMap { NSImage(systemSymbolName: $0.name, accessibilityDescription: $0.description) }
        statusIcon.contentTintColor = symbol?.color
        statusIcon.isHidden = symbol == nil
        let downloading = if case .downloading = state { true } else { false }
        progress.isHidden = !downloading
        if downloading { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        size.stringValue = models.sizeOnDisk.map { $0 > 0 ? Self.size($0) : "None" } ?? "—"
        removeButton.isEnabled = models.canRemove
    }

    /// Two significant digits, in GB from 1 GB and in MB below that.
    static func size(_ bytes: Int64) -> String {
        let unit: UnitInformationStorage = bytes >= 1_000_000_000 ? .gigabytes : .megabytes
        return Measurement(value: Double(bytes), unit: UnitInformationStorage.bytes).converted(to: unit)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                    numberFormatStyle: .number.precision(.significantDigits(1...2))))
    }

    @objc private func tryAgainClicked() { models.retry() }

    @objc private func removeClicked() {
        models.remove()
        render()
    }
}
