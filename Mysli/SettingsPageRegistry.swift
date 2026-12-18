import Cocoa

/// Builds each page of the Mysli window the first time something needs it, and keeps it, so that the
/// window costs only the pages that the user opens. Search finds the rows of a page before the page
/// exists. A result shows its page first, and then looks up its row.
@MainActor
final class SettingsPageRegistry {
    private var builders: [SettingsPage: () -> NSStackView] = [:]
    private var contents: [SettingsPage: NSStackView] = [:]
    private var guideSets: [SettingsPage: SettingsGuides] = [:]
    private var shortcutRowSets: [SettingsPage: [SettingsLazy<ShortcutRecorderRow>]] = [:]
    /// The pages that exist so far, each in its scroll view.
    private(set) var built: [SettingsPage: NSScrollView] = [:]

    /// The page shows what `build` returns, then its guides.
    func register(_ page: SettingsPage, build: @escaping () -> NSStackView) {
        builders[page] = build
    }

    /// A tool page shows `views`, then its shortcuts (with an optional note), then its guides. Returns the search results of the shortcuts.
    func registerToolPage(_ page: SettingsPage,
                          settings: Settings? = nil,
                          onShortcutChanged: (() -> Void)? = nil,
                          onShortcutRecordingChanged: ((ShortcutRecorderRow, Bool) -> Void)? = nil,
                          shortcutsNote: String? = nil,
                          views: @escaping () -> [NSView]) -> [SettingsSearchDestination] {
        var lazyRecorderRows: [SettingsLazy<ShortcutRecorderRow>] = []
        let shortcuts: [(title: String, keys: [HotkeyShortcut], makeView: () -> NSView, focus: () -> NSView?)] =
            page.shortcuts.map { title, keys in
                if let settings, keys.count == 1, let shortcut = keys.first, shortcut.isCustomizable {
                    let lazyRow = SettingsLazy {
                        let row = ShortcutRecorderRow(title: title, shortcut: shortcut, settings: settings)
                        row.onChange = onShortcutChanged
                        row.onRecordingChanged = onShortcutRecordingChanged
                        return row
                    }
                    lazyRecorderRows.append(lazyRow)
                    return (title, keys, { lazyRow.value.view }, { lazyRow.value.recorder })
                } else {
                    let lazyView = SettingsLazy { SettingsShortcuts.row(title, shortcuts: keys) }
                    return (title, keys, { lazyView.value }, { nil })
                }
            }
        if !lazyRecorderRows.isEmpty { shortcutRowSets[page] = lazyRecorderRows }
        register(page) {
            let content = SettingsLayout.page(title: page.title, subtitle: page.subtitle)
            for view in views() { SettingsLayout.add(view, to: content) }
            if !shortcuts.isEmpty {
                SettingsLayout.add(SettingsLayout.sectionTitle("Shortcuts"), to: content)
                SettingsLayout.add(SettingsLayout.group(shortcuts.map { $0.makeView() }), to: content)
                if let shortcutsNote {
                    SettingsLayout.add(SettingsNote(shortcutsNote), to: content)
                }
            }
            return content
        }
        return shortcuts.map { title, keys, makeView, focus in
            var names = keys.flatMap { key in
                let active = settings?.keyCombination(for: key)
                let fallback = key.defaultCombination
                let combos = [active, fallback].compactMap { $0 }
                return combos.flatMap(\.allKeycaps).map(\.name)
            }
            names.append(contentsOf: ["shortcut", "hotkey"])
            return SettingsSearchDestination(item: .init(page: page, title: title, keywords: names)) {
                .init(view: makeView(), control: focus())
            }
        }
    }

    func shortcutRows(for page: SettingsPage) -> [ShortcutRecorderRow] {
        (shortcutRowSets[page] ?? []).compactMap(\.made)
    }

    func shortcutControls(for page: SettingsPage) -> [NSView] {
        shortcutRows(for: page).flatMap(\.controls)
    }

    func refreshShortcuts() {
        for rows in shortcutRowSets.values {
            for row in rows { row.made?.refresh() }
        }
    }

    func cancelShortcutRecording(except active: ShortcutRecorderRow? = nil) {
        for rows in shortcutRowSets.values {
            for row in rows {
                if let made = row.made, made !== active { made.cancelRecording() }
            }
        }
    }

    /// Builds the page if it does not exist yet. A new page is hidden until it is selected.
    func scrollView(for page: SettingsPage) -> NSScrollView {
        if let scroll = built[page] { return scroll }
        guard let build = builders[page] else { preconditionFailure("No builder for the \(page) page") }
        let content = build()
        if let guides = guides(for: page) {
            SettingsLayout.add(SettingsLayout.sectionTitle("Guide"), to: content)
            SettingsLayout.add(guides.view, to: content)
        }
        let scroll = SettingsLayout.scroll(content, maxWidth: SettingsLayout.pageMaxWidth)
        scroll.isHidden = true
        contents[page] = content
        built[page] = scroll
        return scroll
    }

    func guides(for page: SettingsPage) -> SettingsGuides? {
        if let guides = guideSets[page] { return guides }
        guard !page.guides.isEmpty else { return nil }
        let guides = SettingsGuides(page.guides)
        guideSets[page] = guides
        return guides
    }

    /// The results for each page and for its guides, in page order. A page has no result of its own
    /// when one of `rows` has the page title.
    func pageAndGuideDestinations(besides rows: [SettingsSearchDestination]) -> [SettingsSearchDestination] {
        SettingsPage.allCases.flatMap { page in
            var results: [SettingsSearchDestination] = []
            if !rows.contains(where: { $0.item.page == page && $0.item.title == page.title }) {
                results.append(.init(item: .init(page: page, title: page.title, detail: page.subtitle, kind: .page)) { [unowned self] in
                    _ = scrollView(for: page)
                    return .init(view: contents[page]!)
                })
            }
            for (index, guide) in page.guides.enumerated() {
                results.append(.init(item: .init(page: page, title: guide.title, detail: guide.text, kind: .guide)) { [unowned self] in
                    let (button, body) = guides(for: page)!.guides[index]
                    return .init(view: button, control: button, reveal: { if body.isHidden { button.performClick(nil) } })
                })
            }
            return results
        }
    }
}

/// A value that is made at its first use. `made` stays nil until then.
@MainActor
final class SettingsLazy<Value> {
    private var make: (() -> Value)?
    private(set) var made: Value?

    init(_ make: @escaping () -> Value) { self.make = make }

    var value: Value {
        if let made { return made }
        guard let make else { preconditionFailure("SettingsLazy asked for its value while it made it") }
        self.make = nil
        let value = make()
        made = value
        return value
    }
}
