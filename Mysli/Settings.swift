import Cocoa
import ServiceManagement

protocol LoginItemManaging {
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
}

struct SystemLoginItem: LoginItemManaging {
    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

final class Settings {
    private let defaults: UserDefaults
    private let loginItem: LoginItemManaging
    private let homeDirectory: URL
    private let directoryExists: (URL) -> Bool

    init(defaults: UserDefaults = .standard,
         loginItem: LoginItemManaging = SystemLoginItem(),
         homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
         directoryExists: @escaping (URL) -> Bool = Settings.directoryExistsOnDisk) {
        self.defaults = defaults
        self.loginItem = loginItem
        self.homeDirectory = homeDirectory
        self.directoryExists = directoryExists
    }

    private static func directoryExistsOnDisk(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    var thumbnailDuration: Double {
        get { defaults.object(forKey: "thumbnailDuration") as? Double ?? 5.0 }
        set { defaults.set(newValue, forKey: "thumbnailDuration") }
    }

    var calendarRecordingRemindersEnabled: Bool {
        get { defaults.bool(forKey: "calendarRecordingRemindersEnabled") }
        set { defaults.set(newValue, forKey: "calendarRecordingRemindersEnabled") }
    }

    /// Minutes before an event start at which the start reminder arrives. 0 means at the start.
    var calendarReminderLeadMinutes: Int {
        get { max(0, defaults.integer(forKey: "calendarReminderLeadMinutes")) }
        set { defaults.set(newValue, forKey: "calendarReminderLeadMinutes") }
    }

    var calendarRemindersNeedVideoLink: Bool {
        get { defaults.bool(forKey: "calendarRemindersNeedVideoLink") }
        set { defaults.set(newValue, forKey: "calendarRemindersNeedVideoLink") }
    }

    /// Earlier versions finished setup without writing every tool's default key. Keeping legacy
    /// default-on utilities enabled when `onboardingFinished` is already set preserves upgrades
    /// without writing any preference on launch.
    private var usesLegacyToolDefaults: Bool {
        defaults.bool(forKey: "onboardingFinished")
    }

    /// Version on which first-run setup finished, written once by `Onboarding.finish()`; nil before completion, on legacy installs, or on `0.0.0` builds.
    var onboardingFinishedVersion: SemanticVersion? {
        defaults.string(forKey: Onboarding.finishedVersionKey).flatMap(SemanticVersion.init)
    }

    var screenshotShortcutsEnabled: Bool {
        get { defaults.object(forKey: "screenshotShortcutsEnabled") as? Bool ?? usesLegacyToolDefaults }
        set { defaults.set(newValue, forKey: "screenshotShortcutsEnabled") }
    }

    var windowTilingEnabled: Bool {
        get { defaults.object(forKey: "windowTilingEnabled") as? Bool ?? usesLegacyToolDefaults }
        set { defaults.set(newValue, forKey: "windowTilingEnabled") }
    }

    var clipboardHistoryEnabled: Bool {
        get { defaults.object(forKey: "clipboardHistoryEnabled") as? Bool ?? usesLegacyToolDefaults }
        set { defaults.set(newValue, forKey: "clipboardHistoryEnabled") }
    }

    var keepAwakeEnabled: Bool {
        get { defaults.object(forKey: "keepAwakeEnabled") as? Bool ?? usesLegacyToolDefaults }
        set { defaults.set(newValue, forKey: "keepAwakeEnabled") }
    }

    var meetingsEnabled: Bool {
        get { defaults.object(forKey: "meetingsEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "meetingsEnabled") }
    }

    var dictationEnabled: Bool {
        get { defaults.object(forKey: "dictationEnabled") as? Bool ?? !usesLegacyToolDefaults }
        set { defaults.set(newValue, forKey: "dictationEnabled") }
    }

    var launcherEnabled: Bool {
        get { defaults.bool(forKey: "launcherEnabled") }
        set { defaults.set(newValue, forKey: "launcherEnabled") }
    }

    var launcherEmojiSkinTone: LauncherEmojiSkinTone {
        get { defaults.string(forKey: "launcherEmojiSkinTone").flatMap(LauncherEmojiSkinTone.init(rawValue:)) ?? .default }
        set { defaults.set(newValue.rawValue, forKey: "launcherEmojiSkinTone") }
    }

    var dictationKeyMode: DictationKeyMode {
        get { defaults.string(forKey: "dictationKeyMode").flatMap(DictationKeyMode.init(rawValue:)) ?? .fn }
        set { defaults.set(newValue.rawValue, forKey: "dictationKeyMode") }
    }

    var dictationNearbyText: Bool {
        get { defaults.object(forKey: "dictationNearbyText") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "dictationNearbyText") }
    }

    /// Saved as `"auto"` or a Whisper language code such as `"en"` or `"fi"`. Nothing saved means English.
    var dictationLanguage: DictationLanguage {
        get {
            guard let raw = defaults.string(forKey: "dictationLanguage"), !raw.isEmpty else {
                return .language("en")
            }
            let parsed = DictationLanguage(rawValue: raw)
            switch parsed {
            case .automatic: return .automatic
            case .language(let code):
                return WhisperKitTranscriber.supportedLanguageCodes.contains(code) ? parsed : .language("en")
            }
        }
        set { defaults.set(newValue.rawValue, forKey: "dictationLanguage") }
    }

    /// The polish tool that the user chose, or nil before a choice. `DictationPolishTool.inEffect` gives the
    /// tool that dictation uses.
    var dictationPolishTool: DictationPolishTool? {
        get { defaults.string(forKey: "dictationPolishTool").flatMap(DictationPolishTool.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: "dictationPolishTool") }
    }

    /// The microphone that the user chose for meetings and dictation. Nil means the macOS default input. The
    /// name is the one at the time of the choice, and it is empty for a choice saved before Mysli saved names.
    /// The keys say "dictation" because the choice was only for dictation at first. They keep their name, so
    /// that a saved choice stays.
    var microphone: MicrophoneDevice? {
        get {
            defaults.string(forKey: "dictationMicrophoneUID").map {
                MicrophoneDevice(uid: $0, name: defaults.string(forKey: "dictationMicrophoneName") ?? "")
            }
        }
        set {
            if let newValue {
                defaults.set(newValue.uid, forKey: "dictationMicrophoneUID")
                defaults.set(newValue.name, forKey: "dictationMicrophoneName")
            } else {
                defaults.removeObject(forKey: "dictationMicrophoneUID")
                defaults.removeObject(forKey: "dictationMicrophoneName")
            }
        }
    }

    var enabledTools: Set<MysliTool> {
        var tools: Set<MysliTool> = []
        if screenshotShortcutsEnabled { tools.insert(.screenshots) }
        if clipboardHistoryEnabled { tools.insert(.clipboard) }
        if windowTilingEnabled { tools.insert(.windows) }
        if keepAwakeEnabled { tools.insert(.keepAwake) }
        if meetingsEnabled { tools.insert(.meetings) }
        if dictationEnabled { tools.insert(.dictation) }
        if launcherEnabled { tools.insert(.launcher) }
        return tools
    }

    func setEnabled(_ tool: MysliTool, enabled: Bool) {
        switch tool {
        case .screenshots: screenshotShortcutsEnabled = enabled
        case .clipboard: clipboardHistoryEnabled = enabled
        case .windows: windowTilingEnabled = enabled
        case .keepAwake: keepAwakeEnabled = enabled
        case .meetings: meetingsEnabled = enabled
        case .dictation: dictationEnabled = enabled
        case .launcher: launcherEnabled = enabled
        }
    }

    var requiredPermissions: RequiredPermissions {
        RequiredPermissions(tools: enabledTools, calendarReminders: calendarRecordingRemindersEnabled,
                            dictationKeyMode: dictationKeyMode)
    }

    /// On by default: a dark, locked screen looks like Keep Awake did not work.
    var keepDisplayAwake: Bool {
        get { defaults.object(forKey: "keepDisplayAwake") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "keepDisplayAwake") }
    }

    var summaryTool: SummaryTool {
        get { defaults.string(forKey: "summaryTool").flatMap(SummaryTool.init(rawValue:)) ?? .automatic }
        set { defaults.set(newValue.rawValue, forKey: "summaryTool") }
    }

    var summaryStyle: SummaryStyle {
        get { defaults.string(forKey: "summaryStyle").flatMap(SummaryStyle.init(rawValue:)) ?? .automatic }
        set { defaults.set(newValue.rawValue, forKey: "summaryStyle") }
    }

    var summaryLanguage: SummaryLanguage {
        get { defaults.string(forKey: "summaryLanguage").map(SummaryLanguage.init(rawValue:)) ?? .matchTranscript }
        set {
            if newValue == .matchTranscript {
                defaults.removeObject(forKey: "summaryLanguage")
            } else {
                defaults.set(newValue.rawValue, forKey: "summaryLanguage")
            }
        }
    }

    var compatibleModel: CompatibleModel? {
        get {
            guard let fields = defaults.stringArray(forKey: "compatibleSummary"), fields.count == 2 else { return nil }
            return CompatibleModel(base: fields[0], id: fields[1])
        }
        set {
            defaults.set(newValue.map { [$0.base.absoluteString, $0.id] }, forKey: "compatibleSummary")
        }
    }

    /// A stored model that is not one of the provider's summary choices reads as its default.
    func summaryModel(for provider: LLMProvider) -> LLMModel {
        if provider == .compatible { return .compatible(compatibleModel) }
        let id = defaults.string(forKey: Self.summaryModelKey(provider))
        return LLMModel.summaryChoices(for: provider).first { $0.id == id } ?? .summaryDefault(for: provider)
    }

    func setSummaryModel(_ model: LLMModel) {
        if case .compatible(let selected) = model {
            compatibleModel = selected
            return
        }
        defaults.set(model.id, forKey: Self.summaryModelKey(model.provider))
    }

    private static func summaryModelKey(_ provider: LLMProvider) -> String {
        switch provider {
        case .anthropic: "summaryModelAnthropic"
        case .google: "summaryModelGoogle"
        case .compatible: "compatibleSummary"
        }
    }

    var ollamaPort: Int {
        get {
            let port = defaults.integer(forKey: "ollamaPort")
            return OllamaChoice.isValid(port: port) ? port : OllamaChoice.defaultPort
        }
        set { defaults.set(newValue, forKey: "ollamaPort") }
    }

    var ollamaModel: String? {
        get { defaults.string(forKey: "ollamaModel").flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue, forKey: "ollamaModel") }
    }

    var ollamaChoice: OllamaChoice { OllamaChoice(port: ollamaPort, model: ollamaModel) }

    /// The tool that the user selected, with its model. Not for the background file, which has its own models.
    var summaryEngines: [SummaryEngine] { summaryTool.engines(model: summaryModel(for:), ollama: ollamaChoice) }

    /// Uses the legacy `"dictationModel"` key from before Google dictation models existed.
    var dictationAnthropicModel: AnthropicModel {
        get {
            guard let model = defaults.string(forKey: "dictationModel").flatMap(AnthropicModel.init(rawValue:)),
                  AnthropicModel.dictationChoices.contains(model) else { return .haiku }
            return model
        }
        set { defaults.set(newValue.rawValue, forKey: "dictationModel") }
    }

    var dictationGeminiModel: GeminiModel {
        get {
            guard let model = defaults.string(forKey: "dictationModelGoogle").flatMap(GeminiModel.init(rawValue:)),
                  GeminiModel.dictationChoices.contains(model) else { return .flashLite }
            return model
        }
        set { defaults.set(newValue.rawValue, forKey: "dictationModelGoogle") }
    }

    /// A stored model that is not one of the provider's dictation choices reads as its default.
    func dictationModel(for provider: LLMProvider) -> LLMModel {
        switch provider {
        case .anthropic: .anthropic(dictationAnthropicModel)
        case .google: .google(dictationGeminiModel)
        case .compatible: .compatible(nil)
        }
    }

    func setDictationModel(_ model: LLMModel) {
        switch model {
        case .anthropic(let chosen): dictationAnthropicModel = chosen
        case .google(let chosen): dictationGeminiModel = chosen
        case .compatible: break
        }
    }

    /// Defaults to ~/mysli-meetings (preserving an existing ~/Meetings folder for upgraded installs
    /// when ~/mysli-meetings does not yet exist), not ~/Documents or ~/Desktop: with iCloud
    /// "Desktop & Documents" on, those sync to iCloud, and meeting audio must stay on this Mac.
    var meetingsFolder: URL {
        get {
            guard let path = defaults.string(forKey: "meetingsFolder"), !path.isEmpty else {
                let preferred = homeDirectory.appendingPathComponent("mysli-meetings", isDirectory: true)
                let legacy = homeDirectory.appendingPathComponent("Meetings", isDirectory: true)
                if directoryExists(legacy), !directoryExists(preferred) {
                    return legacy
                }
                return preferred
            }
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        set { defaults.set(newValue.path, forKey: "meetingsFolder") }
    }

    /// The known-words list, set with `defaults write io.github.christianvilen.mysli knownWordsFile <path>`
    /// to use a list the user already keeps. Defaults to known-words.md in the meetings folder.
    var knownWordsFile: URL {
        guard let path = defaults.string(forKey: "knownWordsFile"), !path.isEmpty else {
            return meetingsFolder.appendingPathComponent("known-words.md")
        }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    var meetingContextFile: URL? {
        get {
            guard let path = defaults.string(forKey: "meetingContextFile"), !path.isEmpty else { return nil }
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        set {
            if let newValue { defaults.set(newValue.path, forKey: "meetingContextFile") }
            else { defaults.removeObject(forKey: "meetingContextFile") }
        }
    }

    var teamsSpeakerNamesEnabled: Bool {
        get { defaults.bool(forKey: "teamsSpeakerNamesEnabled") }
        set { defaults.set(newValue, forKey: "teamsSpeakerNamesEnabled") }
    }

    var autoHidePillWhenSharing: Bool {
        get { defaults.object(forKey: "autoHidePillWhenSharing") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoHidePillWhenSharing") }
    }

    var actionItemsViewEnabled: Bool {
        get { defaults.bool(forKey: "actionItemsViewEnabled") }
        set { defaults.set(newValue, forKey: "actionItemsViewEnabled") }
    }

    /// Saved under the legacy `"meetingLocale"` key as `"auto"` or a BCP 47 tag such as `"en"` or `"de-DE"`.
    /// Nothing saved means US English.
    var meetingLanguage: MeetingLanguage {
        get {
            guard let raw = defaults.string(forKey: "meetingLocale"), !raw.isEmpty else {
                return .default
            }
            return MeetingLanguage(rawValue: raw)
        }
        set { defaults.set(newValue.rawValue, forKey: "meetingLocale") }
    }

    /// The meeting pill's top-right corner in global NS coordinates, stored as [x, y]. Nil
    /// means the default corner.
    var meetingControlsTopRight: CGPoint? {
        get {
            guard let xy = defaults.array(forKey: "meetingControlsTopRight") as? [Double], xy.count == 2 else { return nil }
            return CGPoint(x: xy[0], y: xy[1])
        }
        set {
            if let newValue {
                defaults.set([Double(newValue.x), Double(newValue.y)], forKey: "meetingControlsTopRight")
            } else {
                defaults.removeObject(forKey: "meetingControlsTopRight")
            }
        }
    }

    /// The live transcript drawer's height in points.
    var meetingTranscriptHeight: Double {
        get { defaults.object(forKey: "meetingTranscriptHeight") as? Double ?? Double(MeetingPanelPlacement.defaultDrawerHeight) }
        set { defaults.set(newValue, forKey: "meetingTranscriptHeight") }
    }

    /// Target language for on-device live translation in the live transcript drawer, saved as a
    /// minimal BCP 47 tag such as "en". Nil means live translation is off.
    var liveTranslationTarget: Locale.Language? {
        get {
            guard let tag = defaults.string(forKey: "liveTranslationTarget"), !tag.isEmpty else {
                return nil
            }
            return Locale.Language(identifier: tag)
        }
        set {
            if let newValue {
                defaults.set(newValue.minimalIdentifier, forKey: "liveTranslationTarget")
            } else {
                defaults.removeObject(forKey: "liveTranslationTarget")
            }
        }
    }

    var didShowScreenshotShortcutSetup: Bool {
        get { defaults.bool(forKey: "didShowScreenshotShortcutSetup") }
        set { defaults.set(newValue, forKey: "didShowScreenshotShortcutSetup") }
    }

    /// True after the user clicks Allow for Launcher access to Desktop, Documents, and Downloads.
    /// While false, Mysli never opens those folders, avoiding unprompted macOS TCC alerts.
    var launcherProtectedFoldersRequested: Bool {
        get { defaults.bool(forKey: "launcherProtectedFoldersRequested") }
        set { defaults.set(newValue, forKey: "launcherProtectedFoldersRequested") }
    }

    /// Stored overrides for customizable shortcuts: either `["unbound": true]` or `["keyCode": Int, "modifiers": Int]`.
    /// Reads never write defaults; malformed entries fall back to the default combination (or unbound when none exists).
    private static let customShortcutsKey = "customShortcuts"

    private enum StoredShortcutOverride: Equatable {
        case custom(KeyCombination)
        case unbound
    }

    private func storedShortcutOverrides() -> [HotkeyShortcut: StoredShortcutOverride] {
        guard let raw = defaults.dictionary(forKey: Self.customShortcutsKey) else { return [:] }
        var overrides: [HotkeyShortcut: StoredShortcutOverride] = [:]
        var usedCustomCombinations: Set<KeyCombination> = []
        for shortcut in HotkeyShortcut.allCases where shortcut.isCustomizable {
            guard let entry = raw[shortcut.rawValue] as? [String: Any] else { continue }
            if (entry["unbound"] as? Bool) == true {
                if shortcut.defaultCombination != nil {
                    overrides[shortcut] = .unbound
                }
            } else if let rawKey = (entry["keyCode"] as? NSNumber)?.int64Value,
                      let rawModifiers = (entry["modifiers"] as? NSNumber)?.int64Value,
                      let keyCode = UInt32(exactly: rawKey),
                      let modifiers = UInt32(exactly: rawModifiers),
                      modifiers > 0 {
                let combination = KeyCombination(keyCode: keyCode, modifiers: modifiers)
                if combination.hasModifier,
                   combination != shortcut.defaultCombination,
                   usedCustomCombinations.insert(combination).inserted {
                    overrides[shortcut] = .custom(combination)
                }
            }
        }
        return overrides
    }

    private func writeShortcutOverrides(_ overrides: [HotkeyShortcut: StoredShortcutOverride]) {
        if overrides.isEmpty {
            defaults.removeObject(forKey: Self.customShortcutsKey)
            return
        }
        var raw: [String: [String: Any]] = [:]
        for (shortcut, override) in overrides where shortcut.isCustomizable {
            switch override {
            case .unbound:
                raw[shortcut.rawValue] = ["unbound": true]
            case .custom(let combination):
                raw[shortcut.rawValue] = ["keyCode": Int(combination.keyCode), "modifiers": Int(combination.modifiers)]
            }
        }
        defaults.set(raw, forKey: Self.customShortcutsKey)
    }

    /// The effective key combination and whether it differs from default, read in a single defaults lookup.
    func shortcutState(for shortcut: HotkeyShortcut) -> (combination: KeyCombination?, isCustomized: Bool) {
        guard shortcut.isCustomizable else { return (shortcut.defaultCombination, false) }
        switch storedShortcutOverrides()[shortcut] {
        case .custom(let combination): return (combination, true)
        case .unbound: return (nil, true)
        case nil: return (shortcut.defaultCombination, false)
        }
    }

    /// The effective key combination for `shortcut`, or `nil` when unbound.
    func keyCombination(for shortcut: HotkeyShortcut) -> KeyCombination? {
        shortcutState(for: shortcut).combination
    }

    /// True when the user customized or unbound `shortcut` away from its default.
    func isCustomized(_ shortcut: HotkeyShortcut) -> Bool {
        shortcutState(for: shortcut).isCustomized
    }

    /// All currently bound shortcuts (default or custom). Unbound shortcuts are omitted.
    var shortcutCombinations: [HotkeyShortcut: KeyCombination] {
        let overrides = storedShortcutOverrides()
        var result: [HotkeyShortcut: KeyCombination] = [:]
        for shortcut in HotkeyShortcut.allCases {
            switch overrides[shortcut] {
            case .custom(let combination): result[shortcut] = combination
            case .unbound: break
            case nil:
                if let combination = shortcut.defaultCombination {
                    result[shortcut] = combination
                }
            }
        }
        return result
    }

    /// Validates `combination` for `shortcut` without writing defaults. Only a new recording goes through these
    /// rules: a combination that is already saved keeps working.
    func validateKeyCombination(_ combination: KeyCombination, for shortcut: HotkeyShortcut) -> ShortcutValidationError? {
        guard shortcut.isCustomizable else { return .notCustomizable }
        guard combination.hasModifier else { return .missingModifier }
        if combination.typesText { return .typesText }
        if combination.isEditingCommand { return .editingCommand }
        let current = shortcutCombinations
        if let conflict = HotkeyShortcut.allCases.first(where: { $0 != shortcut && current[$0] == combination }) {
            return .duplicate(conflict)
        }
        return nil
    }

    /// Validates and saves a custom binding for `shortcut`. Setting the default clears any stored override.
    @discardableResult
    func setKeyCombination(_ combination: KeyCombination, for shortcut: HotkeyShortcut) -> ShortcutValidationError? {
        if let error = validateKeyCombination(combination, for: shortcut) { return error }
        var overrides = storedShortcutOverrides()
        if combination == shortcut.defaultCombination {
            overrides.removeValue(forKey: shortcut)
        } else {
            overrides[shortcut] = .custom(combination)
        }
        writeShortcutOverrides(overrides)
        return nil
    }

    /// Unbinds `shortcut` so it is no longer registered, without disabling its tool.
    func unbindShortcut(_ shortcut: HotkeyShortcut) {
        guard shortcut.isCustomizable else { return }
        var overrides = storedShortcutOverrides()
        if shortcut.defaultCombination == nil {
            overrides.removeValue(forKey: shortcut)
        } else {
            overrides[shortcut] = .unbound
        }
        writeShortcutOverrides(overrides)
    }

    /// Resets `shortcut` to its default binding unless another shortcut currently uses that combination.
    @discardableResult
    func resetShortcut(_ shortcut: HotkeyShortcut) -> ShortcutValidationError? {
        guard shortcut.isCustomizable else { return .notCustomizable }
        if let defaultCombination = shortcut.defaultCombination,
           let error = validateKeyCombination(defaultCombination, for: shortcut) {
            return error
        }
        var overrides = storedShortcutOverrides()
        overrides.removeValue(forKey: shortcut)
        writeShortcutOverrides(overrides)
        return nil
    }

    var dictationCarbonTitle: String {
        keyCombination(for: .dictation)?.spokenName ?? "Alternative shortcut (unbound)"
    }

    static let knowledgeBasesKey = "knowledgeBases"

    /// Saved knowledge base profiles. Malformed stored data reads as empty without writing.
    var knowledgeBases: [KnowledgeBaseProfile] {
        get {
            guard let data = defaults.data(forKey: Self.knowledgeBasesKey),
                  let decoded = try? JSONDecoder().decode([KnowledgeBaseProfile].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            let normalized = Self.normalizedKnowledgeBases(newValue)
            if normalized.isEmpty {
                defaults.removeObject(forKey: Self.knowledgeBasesKey)
            } else if let data = try? JSONEncoder().encode(normalized) {
                defaults.set(data, forKey: Self.knowledgeBasesKey)
            }
        }
    }

    var enabledKnowledgeBases: [KnowledgeBaseProfile] {
        knowledgeBases.filter(\.isEnabled)
    }

    var summaryContextKnowledgeBases: [KnowledgeBaseProfile] {
        knowledgeBases.filter { $0.isEnabled && $0.useForSummaryContext }
    }

    var askKnowledgeBases: [KnowledgeBaseProfile] {
        knowledgeBases.filter { $0.isEnabled && $0.useForAsk }
    }

    var defaultKnowledgeBase: KnowledgeBaseProfile? {
        let enabled = enabledKnowledgeBases
        return enabled.first(where: \.isDefault) ?? enabled.first
    }

    /// Ensures at most one profile is marked default (picking the first enabled one when none is marked).
    static func normalizedKnowledgeBases(_ profiles: [KnowledgeBaseProfile]) -> [KnowledgeBaseProfile] {
        var result = profiles
        var foundDefault = false
        for index in result.indices {
            if result[index].isDefault && result[index].isEnabled && !foundDefault {
                foundDefault = true
            } else if result[index].isDefault {
                result[index].isDefault = false
            }
        }
        if !foundDefault, let firstEnabled = result.firstIndex(where: \.isEnabled) {
            result[firstEnabled].isDefault = true
        }
        return result
    }

    var launchAtLogin: Bool { loginItem.isEnabled }

    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> String? {
        do {
            try loginItem.setEnabled(enabled)
            guard loginItem.isEnabled == enabled else {
                return "Check \(Bundle.main.appName) in System Settings, General, Login Items & Extensions. macOS has not applied this change."
            }
            return nil
        } catch {
            Log.app.error("Launch at login toggle failed: \(ErrorTag(error), privacy: .public)")
            return error.localizedDescription
        }
    }
}
