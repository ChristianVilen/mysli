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

    init(defaults: UserDefaults = .standard,
         loginItem: LoginItemManaging = SystemLoginItem()) {
        self.defaults = defaults
        self.loginItem = loginItem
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

    var screenshotShortcutsEnabled: Bool {
        get { defaults.object(forKey: "screenshotShortcutsEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "screenshotShortcutsEnabled") }
    }

    var windowTilingEnabled: Bool {
        get { defaults.object(forKey: "windowTilingEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "windowTilingEnabled") }
    }

    var clipboardHistoryEnabled: Bool {
        get { defaults.object(forKey: "clipboardHistoryEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboardHistoryEnabled") }
    }

    var keepAwakeEnabled: Bool {
        get { defaults.object(forKey: "keepAwakeEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "keepAwakeEnabled") }
    }

    var meetingsEnabled: Bool {
        get { defaults.object(forKey: "meetingsEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "meetingsEnabled") }
    }

    var dictationEnabled: Bool {
        get { defaults.bool(forKey: "dictationEnabled") }
        set { defaults.set(newValue, forKey: "dictationEnabled") }
    }

    var dictationKeyMode: DictationKeyMode {
        get { defaults.string(forKey: "dictationKeyMode").flatMap(DictationKeyMode.init(rawValue:)) ?? .fn }
        set { defaults.set(newValue.rawValue, forKey: "dictationKeyMode") }
    }

    var dictationNearbyText: Bool {
        get { defaults.object(forKey: "dictationNearbyText") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "dictationNearbyText") }
    }

    /// The dictation microphone that the user chose. Nil means the macOS default input. The name is the one
    /// at the time of the choice, and it is empty for a choice saved before Mysli saved names.
    var dictationMicrophone: DictationInputDevice? {
        get {
            defaults.string(forKey: "dictationMicrophoneUID").map {
                DictationInputDevice(uid: $0, name: defaults.string(forKey: "dictationMicrophoneName") ?? "")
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

    /// A stored model that is not one of the provider's summary choices reads as its default.
    func summaryModel(for provider: LLMProvider) -> LLMModel {
        let id = defaults.string(forKey: Self.summaryModelKey(provider))
        return LLMModel.summaryChoices(for: provider).first { $0.id == id } ?? .summaryDefault(for: provider)
    }

    func setSummaryModel(_ model: LLMModel) {
        defaults.set(model.id, forKey: Self.summaryModelKey(model.provider))
    }

    private static func summaryModelKey(_ provider: LLMProvider) -> String {
        switch provider {
        case .anthropic: "summaryModelAnthropic"
        case .google: "summaryModelGoogle"
        }
    }

    /// A stored model that is not one of `AnthropicModel.dictationChoices` reads as Haiku.
    var dictationModel: AnthropicModel {
        get {
            guard let model = defaults.string(forKey: "dictationModel").flatMap(AnthropicModel.init(rawValue:)),
                  AnthropicModel.dictationChoices.contains(model) else { return .haiku }
            return model
        }
        set { defaults.set(newValue.rawValue, forKey: "dictationModel") }
    }

    /// Defaults to ~/Meetings, not ~/Documents or ~/Desktop: with iCloud
    /// "Desktop & Documents" on, those sync to iCloud, and meeting audio must
    /// stay on this Mac.
    var meetingsFolder: URL {
        get {
            guard let path = defaults.string(forKey: "meetingsFolder"), !path.isEmpty else {
                return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Meetings", isDirectory: true)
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

    /// Saved as a BCP 47 tag such as "de-DE". Nothing saved means US English.
    var meetingLocale: Locale {
        get {
            guard let tag = defaults.string(forKey: "meetingLocale"), !tag.isEmpty else {
                return Locale(identifier: "en-US")
            }
            return Locale(identifier: tag)
        }
        set { defaults.set(newValue.identifier(.bcp47), forKey: "meetingLocale") }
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

    var didShowScreenshotShortcutSetup: Bool {
        get { defaults.bool(forKey: "didShowScreenshotShortcutSetup") }
        set { defaults.set(newValue, forKey: "didShowScreenshotShortcutSetup") }
    }

    var launchAtLogin: Bool { loginItem.isEnabled }

    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> String? {
        do {
            try loginItem.setEnabled(enabled)
            guard loginItem.isEnabled == enabled else {
                return "Check Mysli in System Settings, General, Login Items & Extensions. macOS has not applied this change."
            }
            return nil
        } catch {
            Log.app.error("Launch at login toggle failed (code \((error as NSError).code)): \(error.localizedDescription)")
            return error.localizedDescription
        }
    }
}
