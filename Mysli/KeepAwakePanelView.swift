import Cocoa

/// The Keep Awake row of the menu: what runs now, and a chip for each duration.
final class KeepAwakePanelView: NSView {
    /// The widest text of a session that a chip starts (measured for every minute on macOS 27.3).
    private static let widestLabel = "Awake · 3h 44m left"

    let durationControl: NSSegmentedControl
    let label = NSTextField(labelWithString: "")
    private let durations: [WakeDuration]

    /// Fired with the duration of the clicked chip.
    var onSelectDuration: ((WakeDuration) -> Void)?

    init(presets: [(chip: String, duration: WakeDuration)]) {
        durations = presets.map(\.duration)
        durationControl = NSSegmentedControl(labels: presets.map(\.chip), trackingMode: .selectOne, target: nil, action: nil)
        super.init(frame: .zero)

        durationControl.target = self
        durationControl.action = #selector(durationClicked(_:))
        durationControl.controlSize = .small
        durationControl.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        durationControl.setContentHuggingPriority(.required, for: .horizontal)

        label.font = .menuFont(ofSize: 0)
        // VoiceOver still reads the whole text of a label that is cut off.
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = Self.widestLabel
        let labelWidth = label.fittingSize.width
        label.stringValue = ""
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for view in [label, durationControl] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            durationControl.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            durationControl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            durationControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: durationControl.leadingAnchor, constant: -12),
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: labelWidth),
            label.centerYAnchor.constraint(equalTo: durationControl.centerYAnchor),
        ])
        frame.size = fittingSize
        // A menu gives its width only to an item view that can stretch.
        autoresizingMask = .width
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows what runs now. A nil `duration` clears the chips.
    func show(_ text: String, duration: WakeDuration?) {
        label.stringValue = text
        durationControl.selectedSegment = durations.firstIndex { $0 == duration } ?? -1
    }

    /// Menu custom views don't auto-close the menu, so a chip click closes it
    /// explicitly — matching how a normal menu item click behaves.
    @objc func durationClicked(_ sender: NSSegmentedControl) {
        onSelectDuration?(durations[sender.selectedSegment])
        enclosingMenuItem?.menu?.cancelTracking()
    }
}

#if DEBUG
import SwiftUI

#Preview("Keep Awake · light", traits: .fixedLayout(width: 340, height: 44)) {
    keepAwakePreview(.aqua, "Keep Awake")
}

#Preview("Keep Awake · dark", traits: .fixedLayout(width: 340, height: 44)) {
    keepAwakePreview(.darkAqua, "Awake · 59 min left", duration: KeepAwakeController.presets[1].duration)
}

@MainActor
private func keepAwakePreview(_ appearance: NSAppearance.Name, _ text: String, duration: WakeDuration? = nil) -> NSViewController {
    let view = KeepAwakePanelView(presets: KeepAwakeController.presets)
    view.show(text, duration: duration)
    let background = SettingsBackground()
    background.appearance = NSAppearance(named: appearance)
    background.apply(.init(reduceTransparency: true, increaseContrast: false))
    SettingsLayout.fill(view, in: background)
    return AppKitPreview.host(background, size: NSSize(width: 340, height: 44))
}
#endif
