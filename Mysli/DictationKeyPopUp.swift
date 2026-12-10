import Cocoa

/// The key that starts dictation. The Dictation page and setup each make one. It saves nothing itself:
/// `onChoose` gets the user's choice, so that its owner applies the change and its effects.
@MainActor
final class DictationKeyPopUp: NSPopUpButton {
    private static let choices: [(mode: DictationKeyMode, title: String)] = [(.fn, "Fn / Globe"), (.carbon, "Control + Option + D")]

    var onChoose: ((DictationKeyMode) -> Void)?

    var mode: DictationKeyMode {
        get { Self.choices[max(0, indexOfSelectedItem)].mode }
        set { selectItem(at: Self.choices.firstIndex { $0.mode == newValue } ?? 0) }
    }

    func setCarbonTitle(_ title: String) {
        guard let index = Self.choices.firstIndex(where: { $0.mode == .carbon }),
              let item = item(at: index) else { return }
        item.title = title
    }

    init() {
        super.init(frame: .zero, pullsDown: false)
        addItems(withTitles: Self.choices.map(\.title))
        target = self
        action = #selector(chosen)
        setAccessibilityLabel("Dictation key")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func chosen() { onChoose?(mode) }
}
