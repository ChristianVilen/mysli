import Cocoa

protocol MeetingLanguageListing: Sendable {
    /// The languages that Apple speech recognition can transcribe on this Mac. The answer can take a while.
    func supportedLanguages() async -> [Locale]
}

/// For previews, the isolated UI-test app, and tests.
struct FixedMeetingLanguages: MeetingLanguageListing {
    static let sample = FixedMeetingLanguages(languages: ["en-US", "en-GB", "de-DE", "fr-FR", "ja-JP"].map(Locale.init(identifier:)))

    var languages: [Locale] = []
    func supportedLanguages() async -> [Locale] { languages }
}

/// The meeting language, `Settings.meetingLocale`, chosen from the languages that Apple speech
/// recognition supports on this Mac. It shows the language in effect, also one that is not in
/// that list, and only a choice of the user saves one. Settings and onboarding each make one.
@MainActor
final class MeetingLanguagePopUp: NSPopUpButton {
    private let settings: Settings
    private let languages: any MeetingLanguageListing
    private var supported: [String] = []
    private var loading: Task<Void, Never>?
    /// Runs after a choice of the user saved a language.
    var onChoose: (() -> Void)?

    init(settings: Settings, languages: any MeetingLanguageListing) {
        self.settings = settings
        self.languages = languages
        super.init(frame: .zero, pullsDown: false)
        target = self
        action = #selector(languageChosen)
        setAccessibilityLabel("Meeting language")
        showLanguages()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows the saved language. The first call also asks for the list of languages, and the
    /// pop-up shows them when the answer comes.
    func refresh() {
        if loading == nil {
            loading = Task { [weak self, languages] in
                let found = await languages.supportedLanguages()
                guard let self else { return }
                supported = found.map { $0.identifier(.bcp47) }
                showLanguages()
            }
        }
        showLanguages()
    }

    private func showLanguages() {
        let current = settings.meetingLocale.identifier(.bcp47)
        let names = Locale(identifier: "en")
        let choices = Set(supported + [current])
            .map { (tag: $0, title: names.localizedString(forIdentifier: $0) ?? $0) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        removeAllItems()
        for choice in choices {
            // Not `addItem(withTitle:)`, which removes an item that has the same title.
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = choice.tag
            menu?.addItem(item)
        }
        select(itemArray.first { $0.representedObject as? String == current })
    }

    @objc private func languageChosen() {
        guard let tag = selectedItem?.representedObject as? String else { return }
        settings.meetingLocale = Locale(identifier: tag)
        onChoose?()
    }
}
