import Cocoa

/// Sheet on the Settings window for reviewing canonical terms extracted from a KB's glossary files
/// and appending checked terms to `known-words.md` (append-only, never editing existing lines).
@MainActor
final class KnowledgeBaseGlossarySheetController: NSWindowController {
    let summaryLabel = NSTextField(wrappingLabelWithString: "")
    let selectAllButton = NSButton(title: "Select All", target: nil, action: nil)
    let deselectAllButton = NSButton(title: "Deselect All", target: nil, action: nil)
    let cancelButton = NSButton(title: "Close", target: nil, action: nil)
    let importButton = NSButton(title: "Import Selected", target: nil, action: nil)
    let errorLabel = NSTextField(wrappingLabelWithString: "")

    private let listStack = SettingsLayout.stack(spacing: 6)
    private var checkboxes: [(candidate: KnowledgeBaseGlossaryCandidate, button: NSButton)] = []

    private let profile: KnowledgeBaseProfile
    private let store: any KnowledgeBaseStore
    private let knownWords: KnownWordsFile
    private let onDismiss: @MainActor (NSWindow) -> Void
    private(set) var loadTask: Task<Void, Never>?

    init(profile: KnowledgeBaseProfile,
         store: any KnowledgeBaseStore,
         knownWords: KnownWordsFile,
         onDismiss: @escaping @MainActor (NSWindow) -> Void) {
        self.profile = profile
        self.store = store
        self.knownWords = knownWords
        self.onDismiss = onDismiss

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
                             styleMask: [.titled, .resizable],
                             backing: .buffered,
                             defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.minSize = NSSize(width: 440, height: 360)
        super.init(window: sheet)
        sheet.title = "Import Terms from \(profile.displayName)"

        buildUI()
        loadCandidates()
    }

    isolated deinit {
        loadTask?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func cancelOperation(_ sender: Any?) {
        cancelClicked()
    }

    private func loadCandidates() {
        summaryLabel.stringValue = "Reading glossary files…"
        importButton.isEnabled = false
        let glossaryFiles = profile.glossaryFiles
        let store = self.store
        let knownWords = self.knownWords

        loadTask = Task { @MainActor [weak self] in
            var loaded: [(relativePath: String, markdown: String)] = []
            for path in glossaryFiles {
                if Task.isCancelled { return }
                if let text = try? await store.readPage(id: KnowledgeBasePageID(path), maxBytes: 256 * 1024) {
                    loaded.append((path, text))
                }
            }
            let existing = await offMainActor { knownWords.read() }
            let result = await offMainActor {
                KnowledgeBaseGlossaryExtractor.extract(from: loaded, excluding: existing)
            }
            guard let self, !Task.isCancelled else { return }
            self.render(candidates: result.candidates, skippedKnown: result.skippedKnownCount)
        }
    }

    private func render(candidates: [KnowledgeBaseGlossaryCandidate], skippedKnown: Int) {
        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        checkboxes = []

        if candidates.isEmpty {
            let skippedText = skippedKnown > 0
                ? " (\(skippedKnown) already in Known Words)."
                : "."
            summaryLabel.stringValue = "No new terms found in configured glossary files\(skippedText)"
            selectAllButton.isEnabled = false
            deselectAllButton.isEnabled = false
            importButton.isEnabled = false
            return
        }

        let skippedNote = skippedKnown > 0 ? " (\(skippedKnown) already in Known Words skipped)" : ""
        summaryLabel.stringValue = "Found \(candidates.count) new \(candidates.count == 1 ? "term" : "terms")\(skippedNote). Selected terms are appended under “Correct as heard” in known-words.md."
        selectAllButton.isEnabled = true
        deselectAllButton.isEnabled = true

        var groups: [(sourcePath: String, items: [KnowledgeBaseGlossaryCandidate])] = []
        for candidate in candidates {
            if let index = groups.firstIndex(where: { $0.sourcePath == candidate.sourcePath }) {
                groups[index].items.append(candidate)
            } else {
                groups.append((candidate.sourcePath, [candidate]))
            }
        }

        for (groupIndex, group) in groups.enumerated() {
            let sectionLabel = NSTextField(labelWithString: "\(group.sourcePath) (\(group.items.count))")
            sectionLabel.font = .systemFont(ofSize: 11, weight: .semibold)
            sectionLabel.textColor = .secondaryLabelColor
            sectionLabel.lineBreakMode = .byTruncatingMiddle
            sectionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            sectionLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            SettingsLayout.add(sectionLabel, to: listStack)
            if groupIndex > 0, let previous = listStack.arrangedSubviews.dropLast().last {
                listStack.setCustomSpacing(14, after: previous)
            }

            for candidate in group.items {
                let title = candidate.detail.map { "\(candidate.term) — \($0)" } ?? candidate.term
                let checkbox = NSButton(checkboxWithTitle: title, target: self, action: #selector(selectionChanged))
                checkbox.state = .on
                checkbox.lineBreakMode = .byTruncatingTail
                (checkbox.cell as? NSButtonCell)?.truncatesLastVisibleLine = true
                checkbox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                checkbox.setContentHuggingPriority(.defaultLow, for: .horizontal)
                checkbox.toolTip = candidate.detail.map { "\(candidate.term) — \($0)\n\(candidate.sourcePath)" }
                    ?? "\(candidate.term) (\(candidate.sourcePath))"
                SettingsLayout.add(checkbox, to: listStack)
                checkboxes.append((candidate, checkbox))
            }
        }
        updateImportButton()
    }

    private func updateImportButton() {
        let count = checkboxes.count { $0.button.state == .on }
        importButton.isEnabled = count > 0
        importButton.title = count > 0 ? "Import \(count) \(count == 1 ? "Term" : "Terms")" : "Import Selected"
    }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let heading = SettingsLayout.label("Import Terms to Known Words", size: 17)
        heading.font = .systemFont(ofSize: 17, weight: .semibold)

        summaryLabel.font = .systemFont(ofSize: 12)
        summaryLabel.textColor = .secondaryLabelColor

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true

        for label in [heading, summaryLabel, errorLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        selectAllButton.bezelStyle = .rounded
        selectAllButton.controlSize = .small
        selectAllButton.keyEquivalent = ""
        selectAllButton.target = self
        selectAllButton.action = #selector(selectAllClicked)

        deselectAllButton.bezelStyle = .rounded
        deselectAllButton.controlSize = .small
        deselectAllButton.keyEquivalent = ""
        deselectAllButton.target = self
        deselectAllButton.action = #selector(deselectAllClicked)

        let topBar = NSStackView(views: [selectAllButton, deselectAllButton])
        topBar.orientation = .horizontal
        topBar.spacing = 6

        let header = SettingsLayout.stack(spacing: 8)
        SettingsLayout.add(heading, to: header)
        SettingsLayout.add(summaryLabel, to: header)
        header.addArrangedSubview(topBar)
        SettingsLayout.add(errorLabel, to: header)

        let scroll = SettingsLayout.scroll(listStack)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = ""
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)

        importButton.bezelStyle = .rounded
        importButton.keyEquivalent = ""
        importButton.target = self
        importButton.action = #selector(importClicked)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [spacer, cancelButton, importButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 14, right: 20)

        let topDivider = NSBox()
        topDivider.boxType = .separator
        let bottomDivider = NSBox()
        bottomDivider.boxType = .separator

        for child in [header, topDivider, scroll, bottomDivider, footer] {
            child.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            header.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            topDivider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            topDivider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),
            bottomDivider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    @objc private func selectionChanged() {
        updateImportButton()
    }

    @objc private func selectAllClicked() {
        for item in checkboxes { item.button.state = .on }
        updateImportButton()
    }

    @objc private func deselectAllClicked() {
        for item in checkboxes { item.button.state = .off }
        updateImportButton()
    }

    @objc private func cancelClicked() {
        loadTask?.cancel()
        if let window { onDismiss(window) }
    }

    @objc private func importClicked() {
        let selected = checkboxes.filter { $0.button.state == .on }.map(\.candidate)
        guard !selected.isEmpty else { return }
        errorLabel.isHidden = true
        do {
            let additions = try selected.map { try KnownWordAddition.correctAsHeard($0.term) }
            try knownWords.add(additions)
            if let window { onDismiss(window) }
        } catch {
            errorLabel.stringValue = error.localizedDescription
            errorLabel.isHidden = false
        }
    }
}
