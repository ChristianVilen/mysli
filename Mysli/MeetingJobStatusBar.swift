import AppKit

/// A slim card above an open meeting: its job waits, runs, or failed.
@MainActor
final class MeetingJobStatusBar: NSView {
    private(set) var status: MeetingJobStatus?

    private let glass = SettingsGlass(radius: 12)
    private let spinner = NSProgressIndicator()
    private let icon = NSImageView()
    private let label = NSTextField.makeWrappingLabel(size: 12.5)

    override init(frame: NSRect) {
        super.init(frame: frame)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        icon.setAccessibilityElement(false)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        label.isSelectable = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let row = NSStackView(views: [spinner, icon, label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.detachesHiddenViews = true
        row.setHuggingPriority(.required, for: .vertical)
        SettingsLayout.fill(row, in: glass.content, insets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
        SettingsLayout.fill(glass, in: self)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func applyDisplayOptions(_ options: SettingsDisplayOptions) {
        glass.apply(options)
    }

    /// Nil hides the card.
    func show(_ newStatus: MeetingJobStatus?) {
        isHidden = newStatus == nil
        guard newStatus != status else { return }
        status = newStatus
        switch newStatus {
        case .waiting:
            show("Waiting for another meeting to finish…", symbol: "hourglass", color: .secondaryLabelColor)
        case .running(let activity):
            show("\(activity)…", symbol: nil, color: .secondaryLabelColor)
        case .failed(let text):
            show(text, symbol: "exclamationmark.triangle", color: ReadableColor.text(.systemOrange, onFillAlpha: 0))
        case nil:
            spinner.stopAnimation(nil)
        }
    }

    private func show(_ text: String, symbol: String?, color: NSColor) {
        label.stringValue = text
        // With Reduce Motion, a still symbol stands for the running job.
        let symbol = symbol ?? (NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? "ellipsis" : nil)
        icon.isHidden = symbol == nil
        spinner.isHidden = symbol != nil
        if let symbol {
            spinner.stopAnimation(nil)
            icon.image = MeetingControlsPanel.symbol(symbol, size: 12, color: color)
        } else {
            spinner.startAnimation(nil)
        }
    }
}
