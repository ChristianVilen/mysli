import Cocoa

/// The dictation language picker (`Settings.dictationLanguage`): Automatic plus every language
/// Whisper supports, sorted by English display name. Builds the menu lazily on first open so
/// constructing `SettingsWindowController` stays fast.
@MainActor
final class DictationLanguagePopUp: NSPopUpButton {
    private static let choices: [(language: DictationLanguage, title: String)] = {
        let locale = Locale(identifier: "en")
        return WhisperKitTranscriber.supportedLanguageCodes
            .map { code in
                let localeID = code == "jw" ? "jv" : code
                return (DictationLanguage.language(code), locale.localizedString(forLanguageCode: localeID) ?? code)
            }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }()

    private let settings: Settings
    private var populated = false

    init(settings: Settings) {
        self.settings = settings
        super.init(frame: .zero, pullsDown: false)
        target = self
        action = #selector(languageChosen)
        setAccessibilityLabel("Dictation language")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Populates the menu once (building a detached `NSMenu` so AppKit syncs the cell once)
    /// and selects the saved choice without writing preferences.
    func prepareAndSelect() {
        if !populated {
            let menu = NSMenu()
            let auto = NSMenuItem(title: DictationLanguage.automatic.title, action: nil, keyEquivalent: "")
            auto.representedObject = DictationLanguage.automatic
            menu.addItem(auto)
            menu.addItem(.separator())
            for entry in Self.choices {
                let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
                item.representedObject = entry.language
                menu.addItem(item)
            }
            self.menu = menu
            populated = true
        }
        selectCurrent()
    }

    /// Updates the selection if the menu has already been populated.
    func selectCurrent() {
        guard populated else { return }
        let current = settings.dictationLanguage
        select(itemArray.first { $0.representedObject as? DictationLanguage == current })
    }

    @objc private func languageChosen() {
        guard let language = selectedItem?.representedObject as? DictationLanguage else { return }
        settings.dictationLanguage = language
    }
}
