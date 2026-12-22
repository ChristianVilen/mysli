import Cocoa

/// The keys that work on the selected result, in words.
struct LauncherFooterHints: Equatable {
    var note: String?
    var returnTitle: String?
    var commandReturnTitle: String?
    var canPreview = false
    var escapeTitle: String

    var spokenText: String {
        let keys = [
            returnTitle.map { "Return: \($0)" },
            commandReturnTitle.map { "Command Return: \($0)" },
            canPreview ? "Command Y: Preview" : nil,
            returnTitle.map { _ in "Command K: Actions" },
            "Escape: \(escapeTitle)",
        ]
        return ([note] + keys).compactMap { $0 }.joined(separator: ", ")
    }
}

/// One keycap with the word for what the key does.
final class LauncherKeyHintView: NSStackView {
    private let titleLabel: NSTextField

    var title: String {
        get { titleLabel.stringValue }
        set { titleLabel.stringValue = newValue }
    }

    init(key: String, title: String = "") {
        titleLabel = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 11)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.setAccessibilityElement(false)
        titleLabel.cell?.setAccessibilityElement(false)
        orientation = .horizontal
        alignment = .centerY
        spacing = 4
        setAccessibilityElement(false)
        addArrangedSubview(LauncherKeycapView(text: key))
        addArrangedSubview(titleLabel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// Bottom strip of the results drawer, laid out as the status strip of the emoji mode.
final class LauncherFooterView: NSView {
    private let divider = NSView()
    private let noteLabel = NSTextField(labelWithString: "")
    private let returnHint = LauncherKeyHintView(key: "↵")
    private let commandReturnHint = LauncherKeyHintView(key: "⌘↵")
    private let previewHint = LauncherKeyHintView(key: "⌘Y", title: "Preview")
    private let actionsHint = LauncherKeyHintView(key: "⌘K", title: "Actions")
    private let escapeHint = LauncherKeyHintView(key: "Esc")

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false

        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.setAccessibilityElement(false)
        noteLabel.cell?.setAccessibilityElement(false)
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noteLabel.translatesAutoresizingMaskIntoConstraints = false

        let hints = NSStackView(views: [returnHint, commandReturnHint, previewHint, actionsHint, escapeHint])
        hints.orientation = .horizontal
        hints.alignment = .centerY
        hints.spacing = 10
        hints.detachesHiddenViews = true
        hints.translatesAutoresizingMaskIntoConstraints = false

        addSubview(divider)
        addSubview(noteLabel)
        addSubview(hints)
        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            noteLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            noteLabel.trailingAnchor.constraint(lessThanOrEqualTo: hints.leadingAnchor, constant: -10),
            noteLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            hints.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            hints.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ hints: LauncherFooterHints) {
        noteLabel.stringValue = hints.note ?? ""
        returnHint.isHidden = hints.returnTitle == nil
        returnHint.title = hints.returnTitle ?? ""
        commandReturnHint.isHidden = hints.commandReturnTitle == nil
        commandReturnHint.title = hints.commandReturnTitle ?? ""
        previewHint.isHidden = !hints.canPreview
        actionsHint.isHidden = hints.returnTitle == nil
        escapeHint.title = hints.escapeTitle
        setAccessibilityLabel(hints.spokenText)
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
}
