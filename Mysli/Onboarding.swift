import Foundation

final class Onboarding {
    enum Step: String, CaseIterable { case tools, meetings, knowledgeBase, ai, screenshots, permissions }
    enum LaunchDestination { case onboarding, permissions, none }

    static let finishedVersionKey = "onboardingFinishedVersion"

    private(set) var step: Step
    private(set) var selectedTools: Set<MysliTool>
    private(set) var isFinished: Bool
    /// False in a first-run setup until Continue from Choose tools or Skip setup: before that, the tool switches
    /// hold defaults that the user did not choose. It never turns false again.
    private(set) var toolsAreChosen: Bool
    let wasResumed: Bool
    var onApplyChoices: ((ToolSelection) -> Void)?
    private let settings: Settings
    private let defaults: UserDefaults
    private let currentVersion: () -> String
    /// The Mysli screenshot shortcuts that macOS uses now. The screenshot step and its guide both ask here.
    let screenshotConflicts: () -> Set<HotkeyShortcut>
    /// Asked again only on Choose tools, so the steps after it, and their dots, stay as they are.
    private var screenshotStepInRun: Bool
    private var isRestarted = false

    init(settings: Settings, defaults: UserDefaults,
         screenshotConflicts: @escaping () -> Set<HotkeyShortcut>,
         currentVersion: @escaping () -> String = { Bundle.main.shortVersion }) {
        self.settings = settings
        self.defaults = defaults
        self.screenshotConflicts = screenshotConflicts
        self.currentVersion = currentVersion
        let tools = defaults.stringArray(forKey: "onboardingTools").map { Set($0.compactMap(MysliTool.init(rawValue:))) }
            ?? MysliTool.defaultSelection
        selectedTools = tools
        let finished = defaults.bool(forKey: "onboardingFinished")
        isFinished = finished
        let screenshotStep = !finished && tools.contains(.screenshots) && !screenshotConflicts().isEmpty
        screenshotStepInRun = screenshotStep
        if let saved = defaults.string(forKey: "onboardingStep") {
            let applicable = Self.steps(for: tools, screenshotStep: screenshotStep)
            step = Step(rawValue: saved).flatMap { applicable.contains($0) ? $0 : nil } ?? .tools
        } else {
            step = .tools
        }
        wasResumed = step == .permissions && !finished
        toolsAreChosen = finished || step != .tools
    }

    /// The steps that apply to the chosen tools, in order.
    var steps: [Step] { Self.steps(for: selectedTools, screenshotStep: screenshotStepInRun) }

    var canContinue: Bool { step != .tools || !selectedTools.isEmpty }

    var requiredPermissions: RequiredPermissions {
        RequiredPermissions(tools: selectedTools, calendarReminders: settings.calendarRecordingRemindersEnabled,
                            dictationKeyMode: settings.dictationKeyMode)
    }

    func advance() {
        guard !isFinished, canContinue else { return }
        guard step != .permissions else { return finish() }
        let applying = step == .tools
        if applying { askForScreenshotStep() }
        move(by: 1, orTo: .permissions)
        if applying {
            toolsAreChosen = true
            onApplyChoices?(currentSelection)
        }
    }

    func back() {
        guard !isFinished, step != .tools else { return }
        move(by: -1, orTo: .tools)
    }

    func setTool(_ tool: MysliTool, enabled: Bool) {
        guard step == .tools, !isFinished else { return }
        if enabled { selectedTools.insert(tool) } else { selectedTools.remove(tool) }
        saveChoices()
        askForScreenshotStep()
    }

    func restart() {
        guard isFinished else { return }
        isFinished = false
        isRestarted = true
        saveStep(.tools)
        seedChoicesFromSettings()
        askForScreenshotStep()
    }

    func skip() {
        guard !isFinished else { return }
        if isRestarted {
            seedChoicesFromSettings()
            finish()
            return
        }
        selectedTools = MysliTool.defaultSelection
        saveChoices()
        finish()
        onApplyChoices?(currentSelection)
    }

    func launchDestination(for snapshot: PermissionSnapshot) -> LaunchDestination {
        if !isFinished { return .onboarding }
        return settings.requiredPermissions.allGranted(in: snapshot) ? .none : .permissions
    }

    /// The setup choices until setup finishes, then the tools that are on in Settings.
    var currentRequiredPermissions: RequiredPermissions {
        isFinished ? settings.requiredPermissions : requiredPermissions
    }

    /// In the setup steps before the permissions, the user has not reached the permissions yet.
    var guideMayResumeAtLaunch: Bool { isFinished || step == .permissions }

    /// The reminder choice belongs to the Meetings step, which saves it at once, so Continue keeps it.
    private var currentSelection: ToolSelection {
        ToolSelection(tools: selectedTools, calendarReminders: settings.calendarRecordingRemindersEnabled)
    }

    private static func steps(for tools: Set<MysliTool>, screenshotStep: Bool) -> [Step] {
        Step.allCases.filter { candidate in
            switch candidate {
            case .tools, .permissions: true
            case .meetings, .knowledgeBase: tools.contains(.meetings)
            case .ai: !tools.isDisjoint(with: [.meetings, .dictation])
            case .screenshots: tools.contains(.screenshots) && screenshotStep
            }
        }
    }

    private func askForScreenshotStep() {
        screenshotStepInRun = selectedTools.contains(.screenshots) && !screenshotConflicts().isEmpty
    }

    private func move(by offset: Int, orTo fallback: Step) {
        let steps = steps
        let target = steps.firstIndex(of: step).map { $0 + offset }.flatMap { steps.indices.contains($0) ? steps[$0] : nil }
        saveStep(target ?? fallback)
    }

    private func saveChoices() {
        defaults.set(selectedTools.map(\.rawValue).sorted(), forKey: "onboardingTools")
    }

    private func saveStep(_ step: Step) {
        self.step = step
        defaults.set(step.rawValue, forKey: "onboardingStep")
    }

    private func seedChoicesFromSettings() {
        selectedTools = settings.enabledTools
        saveChoices()
    }

    private func finish() {
        let shouldRecordVersion = !isRestarted && defaults.string(forKey: Self.finishedVersionKey) == nil
        isFinished = true
        toolsAreChosen = true
        isRestarted = false
        defaults.set(true, forKey: "onboardingFinished")
        if shouldRecordVersion,
           let version = SemanticVersion(currentVersion()),
           version > SemanticVersion(0, 0, 0) {
            defaults.set(version.description, forKey: Self.finishedVersionKey)
        }
    }
}
