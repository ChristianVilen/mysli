import Cocoa

/// A collapsed disclosure card for saved or unreadable API keys belonging to providers not used by
/// the current AI selection, so the user can still inspect and remove them without cluttering the page.
@MainActor
final class OtherSavedAPIKeysView: NSStackView {
    @MainActor
    private final class Row {
        let provider: LLMProvider
        let container = SettingsLayout.stack(spacing: 4)
        let rowView: NSView
        let detail = SettingsLayout.label("", size: 11, secondary: true)
        let remove = NSButton(title: "Remove", target: nil, action: nil)
        let errorNote = SettingsNote()
        var busy = false
        var errorMessage = ""

        init(provider: LLMProvider, target: AnyObject, action: Selector) {
            self.provider = provider
            remove.controlSize = .small
            remove.target = target
            remove.action = action
            remove.setAccessibilityLabel("Remove \(provider.title) key")
            rowView = SettingsLayout.row(provider.title, secondLine: detail, control: remove)
            errorNote.isHidden = true
            SettingsLayout.add(rowView, to: container)
            SettingsLayout.add(errorNote, to: container)
        }
    }

    let disclosure = NSButton(title: "", target: nil, action: nil)
    /// Runs after expanding/collapsing so the parent can update its key-view loop.
    var onChange: (() -> Void)?
    /// Returns a control to focus if removing the last visible key leaves focus on the window.
    var focusFallback: (() -> NSView?)?

    private let apiKeys: APIKeys
    private let body = SettingsLayout.stack(spacing: 8)
    private let interRowSeparator: NSBox = {
        let box = NSBox()
        box.boxType = .separator
        return box
    }()
    private var rows: [LLMProvider: Row] = [:]
    private var visibleProviders: Set<LLMProvider> = []
    private var expanded = false

    var removeButtons: [LLMProvider: NSButton] { rows.mapValues(\.remove) }

    var controls: [NSView] {
        guard !isHidden, !visibleProviders.isEmpty else { return [] }
        var result: [NSView] = [disclosure]
        if expanded {
            for provider in LLMProvider.allCases where visibleProviders.contains(provider) {
                if let button = rows[provider]?.remove { result.append(button) }
            }
        }
        return result
    }

    init(apiKeys: APIKeys) {
        self.apiKeys = apiKeys
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 0

        disclosure.target = self
        disclosure.action = #selector(toggle)
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.bezelStyle = .accessoryBarAction
        disclosure.isBordered = false
        disclosure.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        disclosure.imagePosition = .imageLeading
        disclosure.alignment = .left
        disclosure.lineBreakMode = .byTruncatingTail
        disclosure.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        disclosure.contentTintColor = .labelColor
        disclosure.setAccessibilityRole(.disclosureTriangle)
        disclosure.setAccessibilityExpanded(false)
        disclosure.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true

        let topSeparator = NSBox()
        topSeparator.boxType = .separator
        SettingsLayout.add(topSeparator, to: body)
        for (index, provider) in LLMProvider.allCases.enumerated() {
            if index > 0 { SettingsLayout.add(interRowSeparator, to: body) }
            let row = Row(provider: provider, target: self, action: #selector(removeClicked(_:)))
            rows[provider] = row
            SettingsLayout.add(row.container, to: body)
        }
        body.isHidden = true

        let content = SettingsLayout.stack(spacing: 8)
        SettingsLayout.add(disclosure, to: content)
        SettingsLayout.add(body, to: content)
        SettingsLayout.add(SettingsLayout.group([content]), to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func update(inactiveProviders: Set<LLMProvider>) {
        visibleProviders = inactiveProviders
        isHidden = inactiveProviders.isEmpty
        if inactiveProviders.isEmpty {
            expanded = false
            syncDisclosure()
            return
        }
        let ordered = LLMProvider.allCases.filter { inactiveProviders.contains($0) }
        let title = ordered.count == 1
            ? "Other saved API key (\(ordered[0].title))"
            : "Other saved API keys (\(ordered.count))"
        disclosure.title = title
        disclosure.setAccessibilityLabel(title)
        for provider in LLMProvider.allCases {
            guard let row = rows[provider] else { continue }
            let shown = inactiveProviders.contains(provider)
            row.container.isHidden = !shown
            guard shown else { continue }
            let unreadable = apiKeys.unreadable.contains(provider)
            row.detail.stringValue = unreadable
                ? "⚠️ macOS did not let \(Bundle.main.appName) read this key. Open this window again to try again."
                : "Saved in Keychain — not used by your current selection."
            row.remove.isEnabled = !row.busy
            row.errorNote.show(row.errorMessage.isEmpty ? nil : row.errorMessage)
        }
        interRowSeparator.isHidden = ordered.count < 2
        syncDisclosure()
    }

    func expand() {
        guard !visibleProviders.isEmpty, !expanded else { return }
        expanded = true
        syncDisclosure()
        onChange?()
    }

    func searchTarget(for provider: LLMProvider) -> SettingsSearchTarget? {
        guard let row = rows[provider] else { return nil }
        return SettingsSearchTarget(view: row.rowView, control: row.remove, reveal: { [weak self] in self?.expand() })
    }

    private func syncDisclosure() {
        disclosure.state = expanded ? .on : .off
        disclosure.image = NSImage(
            systemSymbolName: expanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: nil
        )
        disclosure.setAccessibilityExpanded(expanded)
        body.isHidden = !expanded
    }

    @objc private func toggle() {
        expanded = disclosure.state == .on
        syncDisclosure()
        onChange?()
    }

    @objc private func removeClicked(_ sender: NSButton) {
        guard let row = rows.values.first(where: { $0.remove === sender }), !row.busy else { return }
        let hadFocus = window?.firstResponder === row.remove
        if hadFocus { window?.makeFirstResponder(nil) }
        row.busy = true
        row.errorMessage = ""
        update(inactiveProviders: visibleProviders)
        Task { [weak self, apiKeys] in
            var failure: String?
            do { try await apiKeys.remove(for: row.provider) } catch { failure = error.localizedDescription }
            guard let self else { return }
            row.busy = false
            row.errorMessage = failure.map { "⚠️ \(Bundle.main.appName) could not remove the key: \($0)" } ?? ""
            update(inactiveProviders: visibleProviders)
            if hadFocus, let window, window.firstResponder === window {
                let nextRemove = LLMProvider.allCases.compactMap { self.rows[$0]?.remove }
                    .first { !$0.isHiddenOrHasHiddenAncestor }
                let fallback = nextRemove ?? (!disclosure.isHiddenOrHasHiddenAncestor ? disclosure : focusFallback?())
                if let fallback { window.makeFirstResponder(fallback) }
            }
        }
    }
}
