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

/// The meeting language picker (`Settings.meetingLanguage`): Automatic plus every language
/// Whisper supports, sorted by English display name. Shows the saved language (including a
/// non-Whisper tag from `defaults write`) without writing preferences on open or refresh.
/// Also reports an inline note when the chosen language does not have an Apple live transcript.
@MainActor
final class MeetingLanguagePopUp: NSPopUpButton {
    private static let choices: [(language: MeetingLanguage, title: String)] =
        WhisperLanguages.choices.map { (MeetingLanguage.locale(Locale(identifier: $0.code)), $0.title) }

    private let settings: Settings
    private let languages: any MeetingLanguageListing
    private var appleSupported: [Locale]?
    private var loading: Task<Void, Never>?
    private var populated = false
    private var customTag: String?
    /// Runs after a choice of the user saved a language.
    var onChoose: (() -> Void)?
    /// Inline note shown below the picker when Apple live transcript is unavailable.
    let noteLabel = SettingsLayout.label("", size: 11, secondary: true)

    var liveTranscriptNote: String? {
        Self.liveTranscriptNote(for: settings.meetingLanguage, appleSupported: appleSupported)
    }

    init(settings: Settings, languages: any MeetingLanguageListing) {
        self.settings = settings
        self.languages = languages
        super.init(frame: .zero, pullsDown: false)
        target = self
        action = #selector(languageChosen)
        setAccessibilityLabel("Meeting language")
        noteLabel.isHidden = true
    }

    isolated deinit {
        loading?.cancel()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Populates the menu once, selects the saved language, and asks for Apple's supported
    /// locales so the inline live-transcript note can update. Never writes preferences.
    func refresh() {
        if loading == nil {
            loading = Task { [weak self, languages] in
                let found = await languages.supportedLanguages()
                guard let self else { return }
                applySupportedAppleLocales(found)
            }
        }
        populateIfNeeded()
        selectCurrent()
    }

    func applySupportedAppleLocales(_ locales: [Locale]) {
        appleSupported = locales
        notifyNote()
    }

    /// Updates the selection and note if the menu has already been populated. Never writes preferences.
    func selectCurrent() {
        guard populated else { return }
        let current = settings.meetingLanguage
        let custom = customLanguage(for: current)
        if custom?.rawValue != customTag {
            rebuildMenu(custom: custom)
        }
        let target = menuSelection(for: current)
        select(itemArray.first { $0.representedObject as? MeetingLanguage == target })
        notifyNote()
    }

    static func liveTranscriptNote(for language: MeetingLanguage, appleSupported: [Locale]?) -> String? {
        switch language {
        case .automatic:
            return "Automatic live transcript uses Whisper in rolling drafts (updates every ~2 s, finalizes on pauses) when the Whisper model is downloaded."
        case .locale(let locale):
            guard language.whisperCode != nil, let appleSupported else { return nil }
            guard SpeechTranscriberAdapter.resolvedLocale(for: locale, supported: appleSupported) == nil else {
                return nil
            }
            return "Live transcript is not available for \(language.displayName) on this Mac. The full transcript still uses Whisper."
        }
    }

    private func populateIfNeeded() {
        guard !populated else { return }
        rebuildMenu(custom: customLanguage(for: settings.meetingLanguage))
        populated = true
    }

    private func rebuildMenu(custom: MeetingLanguage?) {
        let menu = NSMenu()
        let auto = NSMenuItem(title: MeetingLanguage.automatic.displayName, action: nil, keyEquivalent: "")
        auto.representedObject = MeetingLanguage.automatic
        menu.addItem(auto)
        menu.addItem(.separator())
        for entry in Self.choices {
            // Not `addItem(withTitle:)`, which removes an item that has the same title.
            let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
            item.representedObject = entry.language
            menu.addItem(item)
        }
        if let custom {
            menu.addItem(.separator())
            let item = NSMenuItem(title: custom.displayName, action: nil, keyEquivalent: "")
            item.representedObject = custom
            menu.addItem(item)
        }
        customTag = custom?.rawValue
        self.menu = menu
    }

    private func customLanguage(for language: MeetingLanguage) -> MeetingLanguage? {
        switch language {
        case .automatic: return nil
        case .locale:
            guard let code = language.whisperCode, WhisperLanguages.pickerCodes.contains(code) else {
                return language
            }
            return nil
        }
    }

    private func menuSelection(for language: MeetingLanguage) -> MeetingLanguage {
        switch language {
        case .automatic:
            return .automatic
        case .locale:
            if let code = language.whisperCode {
                return .locale(Locale(identifier: code))
            }
            return language
        }
    }

    private func notifyNote() {
        let note = liveTranscriptNote
        noteLabel.stringValue = note ?? ""
        noteLabel.isHidden = note == nil
    }

    @objc private func languageChosen() {
        guard let language = selectedItem?.representedObject as? MeetingLanguage else { return }
        settings.meetingLanguage = language
        notifyNote()
        onChoose?()
    }
}
